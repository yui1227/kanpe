import AppKit
import SwiftUI
@preconcurrency import Translation

// MARK: - ViewModel

@MainActor
final class TranslationViewModel: ObservableObject {
    @Published var original = ""
    @Published var translated = ""
    @Published var status = ""
    @Published var isError = false
    @Published var isWorking = false
    @Published var panelWidth: CGFloat = 420
    @Published var isLive = false
    /// 鎖定擷取的視窗所屬 App（nil 表示擷取螢幕範圍）
    @Published var lockedApp: String?
    /// 偵測到還沒下載的語言時，結果視窗顯示「下載」按鈕
    @Published var downloadOffer: DownloadOffer?

    struct DownloadOffer: Equatable {
        let source: Locale.Language
        let target: Locale.Language
        let text: String
        var title: String { "\(LanguageDetect.displayName(source)) → \(LanguageDetect.displayName(target))" }
    }

    func begin(width: CGFloat) {
        panelWidth = width
        original = ""
        translated = ""
        status = "擷取中…"
        isError = false
        isWorking = true
        downloadOffer = nil
        lockedApp = nil
    }

    func finish(_ message: String) {
        status = message
        isWorking = false
        isError = false
    }

    func fail(_ message: String) {
        status = message
        isWorking = false
        isError = true
    }

    /// Apple Translation 在 macOS 15 只能透過 SwiftUI 的 .translationTask 取得 session，
    /// 這裡用 continuation 把它包成一般的 async 函式。
    @Published var appleConfig: TranslationSession.Configuration?
    private var appleRequest: (id: Int, text: String, continuation: CheckedContinuation<String, Error>)?
    private var nextRequestID = 0

    func appleTranslate(_ text: String, source: Locale.Language, target: Locale.Language) async throws -> String {
        cancelAppleRequest()
        nextRequestID += 1
        let id = nextRequestID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                appleRequest = (id, text, cont)
                if var cfg = appleConfig, cfg.source == source, cfg.target == target {
                    cfg.invalidate()          // 同一組語言：讓 translationTask 再跑一次
                    appleConfig = cfg
                } else {
                    appleConfig = TranslationSession.Configuration(source: source, target: target)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelAppleRequest(id: id) }
        }
    }

    private func cancelAppleRequest(id: Int? = nil) {
        guard let old = appleRequest, id == nil || old.id == id else { return }
        appleRequest = nil
        old.continuation.resume(throwing: CancellationError())
    }

    /// 由 ResultView 的 .translationTask 呼叫
    func performAppleTranslation(_ session: TranslationSession) async {
        guard let req = appleRequest else { return }
        appleRequest = nil
        do {
            let response = try await session.translate(req.text)
            req.continuation.resume(returning: response.targetText)
        } catch {
            req.continuation.resume(throwing: error)
        }
    }
}

// MARK: - SwiftUI 內容

struct ResultView: View {
    @ObservedObject var vm: TranslationViewModel
    var onClose: () -> Void
    var onToggleLive: () -> Void
    var onDownload: () -> Void

    @AppStorage(Keys.fontSize) private var fontSize = Defaults.fontSize
    @AppStorage(Keys.showOriginal) private var showOriginal = true
    @AppStorage(Keys.centerTranslation) private var centerTranslation = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showOriginal && !vm.original.isEmpty {
                Text(vm.original)
                    .font(.system(size: fontSize * 0.8))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(centerTranslation ? .center : .leading)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: centerTranslation ? .center : .leading)
                Divider()
            }

            if !vm.translated.isEmpty {
                Text(vm.translated)
                    .font(.system(size: fontSize))
                    .multilineTextAlignment(centerTranslation ? .center : .leading)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: centerTranslation ? .center : .leading)
            }

            if let offer = vm.downloadOffer {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                    Text("偵測到\(LanguageDetect.displayName(offer.source))，尚未下載這個翻譯語言")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("下載", action: onDownload)
                        .controlSize(.small)
                        .help("下載 \(offer.title) 翻譯語言（數百 MB），完成後自動翻譯這一句")
                }
            }

            HStack(spacing: 8) {
                if vm.isLive {
                    HStack(spacing: 4) {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                        Text("即時").font(.caption.weight(.semibold))
                    }
                    .help("畫面文字改變時自動重新翻譯")
                }
                if let app = vm.lockedApp {
                    Label(app, systemImage: "macwindow")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("只擷取 \(app) 的視窗：被其他視窗蓋住也能翻譯")
                }
                if vm.isWorking {
                    ProgressView().controlSize(.small)
                }
                Text(vm.status)
                    .font(.caption)
                    .foregroundStyle(vm.isError ? Color.red : Color.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: onToggleLive) {
                    Image(systemName: vm.isLive ? "pause.circle" : "play.circle")
                }
                .help(vm.isLive ? "停止即時翻譯（⌥⇧L）" : "對這個區域開始即時翻譯（⌥⇧L）")
                Button {
                    showOriginal.toggle()
                } label: {
                    Image(systemName: showOriginal ? "text.badge.minus" : "text.badge.plus")
                }
                .help(showOriginal ? "隱藏原文" : "顯示原文")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(vm.translated, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("複製譯文")
                .disabled(vm.translated.isEmpty)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                }
                .help("關閉（Esc）")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: vm.panelWidth, alignment: .leading)
        .background(VisualEffectBackground(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12))
        )
        .translationTask(vm.appleConfig) { [vm] session in
            await vm.performAppleTranslation(session)
        }
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        v.maskImage = Self.roundedMask(radius: cornerRadius)
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

// MARK: - 浮動視窗

/// 不搶焦點的浮動面板（遊戲保持在前景），顯示在框選範圍旁邊
final class ResultPanel: NSPanel {
    private enum Anchor {
        case top(NSPoint)      // 固定左上角，往下長
        case bottom(NSPoint)   // 固定左下角，往上長
    }
    private var anchor: Anchor?
    private var applyingAnchor = false
    /// 使用者用 Esc 關閉時呼叫（停止即時翻譯）
    var onHide: (() -> Void)?
    /// 使用者拖曳左右邊緣改寬度：(新寬度, 是否放開滑鼠)
    var onWidthChange: ((CGFloat, Bool) -> Void)?
    /// 雙擊邊緣：恢復自動寬度
    var onWidthReset: (() -> Void)?

    static let minWidth: CGFloat = 260
    static let maxWidth: CGFloat = 1400
    private var resizeStart: (minX: CGFloat, maxX: CGFloat, width: CGFloat)?

    convenience init<Content: View>(rootView: Content) {
        self.init(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
                  styleMask: [.borderless, .nonactivatingPanel],
                  backing: .buffered,
                  defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false

        let host = NSHostingController(rootView: rootView)
        host.sizingOptions = [.preferredContentSize]
        contentViewController = host
        installResizeEdges(in: host.view)

        NotificationCenter.default.addObserver(self, selector: #selector(didMove(_:)),
                                               name: NSWindow.didMoveNotification, object: self)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { hideByUser() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { hideByUser() } else { super.keyDown(with: event) }
    }

    private func hideByUser() {
        orderOut(nil)
        onHide?()
    }

    func show(near rect: NSRect, width: CGFloat) {
        let screen = NSScreen.screens.max { a, b in
            area(a.frame.intersection(rect)) < area(b.frame.intersection(rect))
        } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? rect
        let gap: CGFloat = 8
        let room: CGFloat = 160
        let x = min(max(rect.minX, vf.minX + 4), vf.maxX - width - 4)

        if rect.minY - gap - room >= vf.minY {
            anchor = .top(NSPoint(x: x, y: rect.minY - gap))         // 放在下方
        } else if rect.maxY + gap + room <= vf.maxY {
            anchor = .bottom(NSPoint(x: x, y: rect.maxY + gap))      // 放在上方
        } else {
            anchor = .top(NSPoint(x: x, y: vf.maxY - 4))             // 都沒空間：貼螢幕頂端
        }
        anchorScreenFrame = vf
        applyingAnchor = true
        setFrame(anchoredFrame(for: frame.size), display: true)
        applyingAnchor = false
        orderFrontRegardless()
    }

    /// 測試用
    var anchorDescription: String {
        switch anchor {
        case .top(let p)?:    return "top(\(p.x), \(p.y))"
        case .bottom(let p)?: return "bottom(\(p.x), \(p.y))"
        case nil:             return "nil"
        }
    }

    private var anchorScreenFrame: NSRect?

    /// NSHostingController（sizingOptions = .preferredContentSize）改變視窗大小時會走這裡；
    /// 在同一次 setFrame 裡就依錨點算好位置，避免先以左下角為準長大、再跳回錨點的閃動。
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        let sizeChanged = frameRect.size != frame.size
        guard anchor != nil, sizeChanged, !applyingAnchor else {
            super.setFrame(frameRect, display: flag)
            if sizeChanged { invalidateShadow() }
            return
        }
        applyingAnchor = true
        super.setFrame(anchoredFrame(for: frameRect.size), display: flag)
        applyingAnchor = false
        invalidateShadow()
    }

    /// 使用者手動拖曳後，改成以新位置為準
    @objc private func didMove(_ note: Notification) {
        guard !applyingAnchor else { return }
        anchor = .top(NSPoint(x: frame.minX, y: frame.maxY))
        anchorScreenFrame = nil
    }

    // MARK: - 拖曳左右邊緣調寬度

    fileprivate enum Side { case left, right }

    private func installResizeEdges(in view: NSView) {
        let w = ResizeEdge.thickness
        for side in [Side.left, .right] {
            let edge = ResizeEdge()
            let b = view.bounds
            edge.frame = side == .left ? NSRect(x: 0, y: 0, width: w, height: b.height)
                                       : NSRect(x: b.width - w, y: 0, width: w, height: b.height)
            edge.autoresizingMask = side == .left ? [.height, .maxXMargin] : [.height, .minXMargin]
            view.addSubview(edge)
        }
    }

    private var resizingSide: Side?
    private var resizeStartX: CGFloat = 0

    /// 在視窗層級攔截邊緣的滑鼠事件：NSHostingView 自己做 hit test，加進去的子視圖收不到點擊
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let x = event.locationInWindow.x
            let t = ResizeEdge.thickness
            if let side: Side = x <= t ? .left : (x >= frame.width - t ? .right : nil) {
                if event.clickCount >= 2 {
                    resizingSide = nil
                    resetWidth()
                } else {
                    resizingSide = side
                    resizeStartX = convertPoint(toScreen: event.locationInWindow).x
                    beginResize()
                }
                return
            }
        case .leftMouseDragged:
            if let side = resizingSide {
                resize(side, dx: convertPoint(toScreen: event.locationInWindow).x - resizeStartX, final: false)
                return
            }
        case .leftMouseUp:
            if let side = resizingSide {
                resize(side, dx: convertPoint(toScreen: event.locationInWindow).x - resizeStartX, final: true)
                resizingSide = nil
                return
            }
        default:
            break
        }
        super.sendEvent(event)
    }

    fileprivate func beginResize() {
        resizeStart = (frame.minX, frame.maxX, frame.width)
    }

    fileprivate func resize(_ side: Side, dx: CGFloat, final: Bool) {
        guard let start = resizeStart else { return }
        let raw = side == .right ? start.width + dx : start.width - dx
        let width = min(max(raw, Self.minWidth), Self.maxWidth).rounded()
        // 拖左邊：右邊固定，錨點 x 跟著移動；拖右邊：左邊固定
        setAnchorX(side == .left ? start.maxX - width : start.minX)
        onWidthChange?(width, final)
        if final { resizeStart = nil }
    }

    fileprivate func resetWidth() {
        resizeStart = nil
        onWidthReset?()
    }

    private func setAnchorX(_ x: CGFloat) {
        switch anchor {
        case .top(let p)?:    anchor = .top(NSPoint(x: x, y: p.y))
        case .bottom(let p)?: anchor = .bottom(NSPoint(x: x, y: p.y))
        case nil:             anchor = .top(NSPoint(x: x, y: frame.maxY))
        }
    }

    private func anchoredFrame(for size: NSSize) -> NSRect {
        var r = NSRect(origin: frame.origin, size: size)
        switch anchor {
        case .top(let p)?:    r.origin = NSPoint(x: p.x, y: p.y - size.height)
        case .bottom(let p)?: r.origin = p
        case nil:             break
        }
        // 內容太長超出螢幕時往內推（寧可蓋住一點框選範圍，也不要跑出畫面）
        if let vf = anchorScreenFrame {
            if r.minY < vf.minY { r.origin.y = vf.minY }
            if r.maxY > vf.maxY { r.origin.y = max(vf.minY, vf.maxY - r.height) }
        }
        return r
    }

    private func area(_ r: NSRect) -> CGFloat {
        r.isNull ? 0 : r.width * r.height
    }
}

/// 結果視窗左右邊緣：只負責把游標換成左右箭頭（拖曳由 ResultPanel.sendEvent 處理）
private final class ResizeEdge: NSView {
    static let thickness: CGFloat = 6
    private var tracking: NSTrackingArea?
    private var cursorPushed = false

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    // 本 App 不在前景時 cursor rect 不會生效，改用 tracking area 自己換游標
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) {
        guard !cursorPushed else { return }
        NSCursor.resizeLeftRight.push()
        cursorPushed = true
    }

    override func mouseExited(with event: NSEvent) {
        guard cursorPushed else { return }
        NSCursor.pop()
        cursorPushed = false
    }
}
