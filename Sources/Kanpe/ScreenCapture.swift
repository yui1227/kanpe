import AppKit
import QuartzCore
import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case noDisplay
    case windowGone(String)
    var errorDescription: String? {
        switch self {
        case .noDisplay: return "找不到框選範圍所在的螢幕"
        case .windowGone(let app): return "找不到鎖定的視窗（\(app)）：可能已關閉、最小化或在其他桌面。請重新框選。"
        }
    }
}

/// 要擷取的目標：框選範圍，以及（可選）鎖定的視窗。
/// 鎖定視窗時只擷取那個視窗的內容，被其他視窗蓋住也拍得到；視窗移動時框選範圍跟著走。
struct CaptureTarget: Sendable {
    /// 框選當下的 AppKit 全域座標（左下原點）
    var rect: NSRect
    var window: LockedWindow?

    struct LockedWindow: Sendable, Equatable {
        let id: CGWindowID
        let appName: String
        /// 框選範圍相對於視窗左上角的位置（點，左上原點）
        let relative: CGRect
    }

    static func screen(_ rect: NSRect) -> CaptureTarget { CaptureTarget(rect: rect, window: nil) }

    /// 目前在螢幕上的位置（AppKit 座標）；視窗找不到時回傳框選當下的位置
    @MainActor
    var currentRect: NSRect {
        guard let w = window, let bounds = WindowLocator.bounds(of: w.id) else { return rect }
        let cg = w.relative.offsetBy(dx: bounds.minX, dy: bounds.minY)
        return ScreenCapture.appKitRect(fromCG: cg)
    }
}

/// 用 CGWindowList 找視窗（清單是由前到後排序，可以判斷最上層）
@MainActor
enum WindowLocator {
    /// 找出框選範圍中心點底下最上層的一般視窗（layer 0），排除本 App。
    /// - Parameter includeOwnWindows: 自我測試用，允許鎖定本 App 的視窗
    static func target(for rect: NSRect, includeOwnWindows: Bool = false) -> CaptureTarget {
        let cg = ScreenCapture.cgGlobalRect(fromAppKit: rect)
        let center = CGPoint(x: cg.midX, y: cg.midY)
        let me = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return .screen(rect) }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, includeOwnWindows || pid != me,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let bdict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: bdict),
                  bounds.width > 40, bounds.height > 40, bounds.contains(center) else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
            let rel = cg.intersection(bounds).offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            guard rel.width >= 6, rel.height >= 6 else { continue }
            let name = info[kCGWindowOwnerName as String] as? String ?? "視窗"
            return CaptureTarget(rect: rect, window: .init(id: id, appName: name, relative: rel))
        }
        return .screen(rect)
    }

    static func isOnScreen(_ id: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let info = list.first else { return false }
        return info[kCGWindowIsOnscreen as String] as? Bool ?? false
    }

    /// 視窗目前的位置（CG 全域座標，左上原點）
    static func bounds(of id: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let bdict = list.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bdict)
    }
}

/// 用 ScreenCaptureKit 擷取指定範圍（排除本 App 自己的視窗）
@MainActor
enum ScreenCapture {
    private static var cached: SCShareableContent?
    private static var cachedAt: CFTimeInterval = 0

    static func invalidate() { cached = nil }

    /// SCShareableContent 查詢要幾十 ms，快取起來；螢幕配置改變時清掉
    private static func content(forceRefresh: Bool = false) async throws -> SCShareableContent {
        if !forceRefresh, let c = cached, CACurrentMediaTime() - cachedAt < 120 { return c }
        let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cached = c
        cachedAt = CACurrentMediaTime()
        return c
    }

    static func prewarm() async {
        _ = try? await content()
    }

    /// 上一次擷取是否重新查詢了 SCShareableContent（測試／效能觀察用）
    private(set) static var lastCaptureRefreshed = false

    /// - Parameters:
    ///   - rect: AppKit 全域座標（主螢幕左下角為原點）
    ///   - excludingSelf: 排除本 App 的視窗（遮罩、結果面板）。自我測試時設為 false。
    static func capture(rect: NSRect, excludingSelf: Bool = true) async throws -> CGImage {
        try await capture(.screen(rect), excludingSelf: excludingSelf)
    }

    static func capture(_ target: CaptureTarget, excludingSelf: Bool = true) async throws -> CGImage {
        let (filter, config) = try await makeTarget(target, excludingSelf: excludingSelf)
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// 算出擷取目標需要的 filter 與設定（單次擷取與即時串流共用）
    static func makeTarget(_ target: CaptureTarget, excludingSelf: Bool = true) async throws
        -> (SCContentFilter, SCStreamConfiguration) {
        guard let locked = target.window else {
            return try await makeTarget(rect: target.rect, excludingSelf: excludingSelf)
        }
        // 最小化、隱藏或在其他桌面的視窗拍出來是空白，直接回報（被其他視窗蓋住仍算在畫面上）
        guard WindowLocator.isOnScreen(locked.id) else { throw CaptureError.windowGone(locked.appName) }
        var shareable = try await content()
        var window = shareable.windows.first { $0.windowID == locked.id }
        lastCaptureRefreshed = window == nil
        if window == nil {
            shareable = try await content(forceRefresh: true)
            window = shareable.windows.first { $0.windowID == locked.id }
        }
        guard let window else { throw CaptureError.windowGone(locked.appName) }

        // 只拍這個視窗：被其他視窗蓋住也拍得到，sourceRect 是相對視窗左上角的座標
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = true
        config.sourceRect = locked.relative
        config.width = max(1, Int((locked.relative.width * scale).rounded()))
        config.height = max(1, Int((locked.relative.height * scale).rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        return (filter, config)
    }

    /// 擷取螢幕上的範圍（排除本 App 視窗）
    static func makeTarget(rect: NSRect, excludingSelf: Bool = true) async throws
        -> (SCContentFilter, SCStreamConfiguration) {
        let cgRect = cgGlobalRect(fromAppKit: rect)
        let pid = ProcessInfo.processInfo.processIdentifier

        var shareable = try await content()
        var display = bestDisplay(for: cgRect, in: shareable)
        var mine = shareable.applications.filter { $0.processID == pid }
        lastCaptureRefreshed = display == nil || (excludingSelf && mine.isEmpty)
        if lastCaptureRefreshed {
            shareable = try await content(forceRefresh: true)
            display = bestDisplay(for: cgRect, in: shareable)
            mine = shareable.applications.filter { $0.processID == pid }
        }
        guard let target = display else { throw CaptureError.noDisplay }

        let filter = SCContentFilter(display: target, excludingApplications: excludingSelf ? mine : [],
                                     exceptingWindows: [])
        let local = cgRect.intersection(target.frame)
            .offsetBy(dx: -target.frame.minX, dy: -target.frame.minY)
        let scale = CGFloat(filter.pointPixelScale)

        let config = SCStreamConfiguration()
        config.sourceRect = local
        config.width = max(1, Int((local.width * scale).rounded()))
        config.height = max(1, Int((local.height * scale).rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        return (filter, config)
    }

    /// AppKit（左下原點）→ CoreGraphics 全域座標（主螢幕左上原點）
    static func cgGlobalRect(fromAppKit r: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// CoreGraphics 全域座標 → AppKit（兩個方向的換算公式相同）
    static func appKitRect(fromCG r: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    private static func bestDisplay(for r: CGRect, in content: SCShareableContent) -> SCDisplay? {
        var best: SCDisplay?
        var bestArea: CGFloat = 0
        for d in content.displays {
            let i = d.frame.intersection(r)
            guard !i.isNull else { continue }
            let area = i.width * i.height
            if area > bestArea { best = d; bestArea = area }
        }
        return best
    }
}
