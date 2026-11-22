import AppKit
import CoreMedia
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// 即時擷取：用 SCStream 只錄框選區域，偵測畫面變化，等畫面穩定後交出最新一張。
///
/// - 每張畫面切成小格子算平均亮度當作「指紋」，和上一張比對；沒變化就什麼都不做。
/// - 遊戲文字常常是一個字一個字跑出來，所以變化停止 `settle` 秒後才交出畫面；
///   若一直在變（例如背景動畫），最多等 `maxWait` 秒也會交出一張。
/// - 畫面沒變時 SCStream 本身也不會送新畫面（status = idle），幾乎不耗資源。
///
/// 可變狀態只在 `queue` 上存取。
final class LiveCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let framesPerSecond: Int32 = 10
    let settle: CFTimeInterval = 0.2
    let maxWait: CFTimeInterval = 0.8

    private let queue = DispatchQueue(label: "Kanpe.LiveCapture", qos: .userInitiated)
    private var stream: SCStream?

    // ↓ 只在 queue 上存取
    private var lastSignature: [UInt8] = []
    private var latest: CVPixelBuffer?
    private var dirtySince: CFTimeInterval?
    private var lastChange: CFTimeInterval = 0
    private var timer: DispatchSourceTimer?
    private var forceNext = false

    /// 畫面穩定後交出的影像（在背景佇列呼叫）
    private let onFrame: @Sendable (CGImage) -> Void
    /// 串流中斷（在背景佇列呼叫）
    private let onError: @Sendable (Error) -> Void

    init(onFrame: @escaping @Sendable (CGImage) -> Void, onError: @escaping @Sendable (Error) -> Void) {
        self.onFrame = onFrame
        self.onError = onError
    }

    @MainActor
    func start(target: CaptureTarget, excludingSelf: Bool = true) async throws {
        let (filter, config) = try await ScreenCapture.makeTarget(target, excludingSelf: excludingSelf)
        config.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
        config.queueDepth = 5
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB

        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        stream = s
        queue.sync { startTimer() }
        try await s.startCapture()
    }

    @MainActor
    func stop() {
        let s = stream
        stream = nil
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            latest = nil
        }
        Task { try? await s?.stopCapture() }
    }

    /// 不管有沒有變化，下一個檢查點就交出目前畫面（⌥⇧R 強制更新用）
    func refresh() {
        queue.async { [self] in
            forceNext = true
            if dirtySince == nil { dirtySince = 0 }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }

        latest = pixelBuffer
        let sig = Self.signature(pixelBuffer)
        guard Self.differs(sig, lastSignature) else { return }
        lastSignature = sig
        let now = CACurrentMediaTime()
        lastChange = now
        if dirtySince == nil { dirtySince = now }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError(error)
    }

    // MARK: - 去彈跳

    private func startTimer() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.05, repeating: 0.05)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard let since = dirtySince, let pb = latest else { return }
        let now = CACurrentMediaTime()
        guard forceNext || now - lastChange >= settle || now - since >= maxWait else { return }
        dirtySince = nil
        forceNext = false
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &image)
        if let image { onFrame(image) }
    }

    // MARK: - 畫面指紋

    static let gridColumns = 48
    static let gridRows = 16

    /// 每格的平均亮度（0–255）
    static func signature(_ pb: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        return signature(width: w, height: h) { x, y in
            let i = y * rowBytes + x * 4          // BGRA
            return (Int(p[i + 2]) * 3 + Int(p[i + 1]) * 6 + Int(p[i])) / 10
        }
    }

    static func signature(width w: Int, height h: Int, luma: (Int, Int) -> Int) -> [UInt8] {
        let cols = min(gridColumns, w), rows = min(gridRows, h)
        guard cols > 0, rows > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: cols * rows)
        for r in 0..<rows {
            let y0 = r * h / rows, y1 = max(y0 + 1, (r + 1) * h / rows)
            let sy = max(1, (y1 - y0) / 8)
            for c in 0..<cols {
                let x0 = c * w / cols, x1 = max(x0 + 1, (c + 1) * w / cols)
                let sx = max(1, (x1 - x0) / 8)
                var sum = 0, n = 0
                var y = y0
                while y < y1 {
                    var x = x0
                    while x < x1 { sum += luma(x, y); n += 1; x += sx }
                    y += sy
                }
                out[r * cols + c] = UInt8(clamping: sum / max(1, n))
            }
        }
        return out
    }

    /// 任一格亮度差超過門檻就算有變化（文字換行／換句一定會讓某些格子明顯改變）
    static func differs(_ a: [UInt8], _ b: [UInt8], threshold: Int = 6) -> Bool {
        guard a.count == b.count else { return true }
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > threshold { return true }
        return false
    }
}

/// OCR 結果比對：判斷是不是「同一段文字」（容許少量辨識誤差），避免重複翻譯
enum LiveText {
    static func normalize(_ s: String) -> [Character] {
        Array(s.filter { !$0.isWhitespace })
    }

    static func isSame(_ a: String, _ b: String) -> Bool {
        let x = normalize(a), y = normalize(b)
        if x == y { return true }
        let longest = max(x.count, y.count)
        guard min(x.count, y.count) >= 8 else { return false }
        let allowed = max(1, longest / 25)
        guard abs(x.count - y.count) <= allowed else { return false }
        return editDistance(x, y, limit: allowed) <= allowed
    }

    /// Levenshtein 距離，超過 limit 就提早結束
    static func editDistance(_ a: [Character], _ b: [Character], limit: Int) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            var rowMin = cur[0]
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > limit { return rowMin }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}
