import AppKit
@preconcurrency import AVFAudio
import CoreMedia
@preconcurrency import ScreenCaptureKit

/// 要聽的聲音來源
enum AudioSource: Equatable, Sendable {
    /// 所有 App 的聲音（不含 Kanpe 自己）
    case allApps
    /// 只聽某個 App（例如「音樂」播放的廣播劇 CD）
    case app(bundleID: String, name: String)

    var title: String {
        switch self {
        case .allApps: return "所有 App 的聲音"
        case .app(_, let name): return name
        }
    }

    /// 存進 UserDefaults 的字串
    var storageValue: String {
        switch self {
        case .allApps: return "*"
        case .app(let id, let name): return id + "|" + name
        }
    }

    init?(storageValue s: String) {
        if s == "*" { self = .allApps; return }
        let parts = s.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty else { return nil }
        self = .app(bundleID: parts[0], name: parts[1])
    }
}

enum AudioCaptureError: LocalizedError {
    case appNotRunning(String)
    case noDisplay

    var errorDescription: String? {
        switch self {
        case .appNotRunning(let n): return "\(n) 沒有在執行，請先開啟它再開始聽譯"
        case .noDisplay: return "找不到螢幕"
        }
    }
}

/// 用 ScreenCaptureKit 擷取 App 的聲音（不需要麥克風權限，只要螢幕錄製權限）
final class AudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let sampleRate = 16_000

    private let queue = DispatchQueue(label: "Kanpe.AudioCapture", qos: .userInitiated)
    private var stream: SCStream?
    private let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    private let onError: @Sendable (Error) -> Void

    /// 最近的音量（0–1，給字幕條顯示「有在收音」）；只在 queue 上寫入
    private(set) var level: Float = 0

    init(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onError: @escaping @Sendable (Error) -> Void) {
        self.onBuffer = onBuffer
        self.onError = onError
    }

    /// - Parameter includeSelf: 自我測試用：連 Kanpe 自己播放的聲音也擷取
    @MainActor
    func start(source: AudioSource, includeSelf: Bool = false) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else { throw AudioCaptureError.noDisplay }

        let filter: SCContentFilter
        switch source {
        case .allApps:
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        case .app(let bundleID, let name):
            guard let app = content.applications.first(where: { $0.bundleIdentifier == bundleID }) else {
                throw AudioCaptureError.appNotRunning(name)
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        }

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = Self.sampleRate
        config.channelCount = 1
        config.excludesCurrentProcessAudio = !includeSelf
        // 只要聲音：畫面縮到最小、最低更新率
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false

        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        // 不加畫面輸出的話 SCK 會一直在 log 抱怨丟掉畫面
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        stream = s
        try await s.startCapture()
    }

    @MainActor
    func stop() {
        let s = stream
        stream = nil
        Task { try? await s?.stopCapture() }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }
        level = Self.rms(pcm)
        onBuffer(pcm)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError(error)
    }

    // MARK: - 轉換

    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let desc = sampleBuffer.formatDescription,
              var asbd = desc.audioStreamBasicDescription,
              let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                                  into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }

    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
        return min(1, (sum / Float(buffer.frameLength)).squareRoot() * 4)
    }
}
