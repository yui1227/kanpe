@preconcurrency import AVFAudio
import Foundation
import QuartzCore

/// 聽譯的辨識流程（不含畫面）：
///
/// 1. 串流辨識：講話中即時顯示「辨識中」的文字（邊講邊翻用），並提供每個字的時間。
/// 2. 切句：`VoiceSegmenter` 依停頓把聲音切成一句一句；串流辨識看到句尾標點時也會要求切。
/// 3. 逐句重新辨識：每一句交給一個新的辨識（準確模式）重新辨識，結果才是正式字幕。
///    串流辨識在長時間、多人對話時會漏句或被前後文帶偏；單獨辨識一句準很多，每句只要約 50ms。
///    重新辨識沒結果時，退回用串流辨識在那段時間認出的字。
@available(macOS 26.0, *)
@MainActor
final class ListeningPipeline {
    let language: Locale.Language
    let streamingModel: SpeechModel
    let recognizeModel: SpeechModel

    /// 正式的一句（重新辨識後的文字、這句在聲音裡的起訖秒數）
    var onLine: ((String, Double, Double) -> Void)?
    /// 「辨識中」的文字（還沒切出去的部分）
    var onPending: ((String) -> Void)?
    var onError: ((Error) -> Void)?
    /// 除錯用：每切出一句、每句重新辨識完成都會呼叫（說明文字）
    var onDebug: ((String) -> Void)?

    /// 開始後就不再改變，feed 可以在任何執行緒讀
    nonisolated(unsafe) private var stream: SpeechSession?
    private let vad = Locked(VoiceSegmenter())
    /// 已經切出去的聲音到幾秒為止；之後才開始的字才算「辨識中」
    private var cutTime = 0.0
    private var latest = TimedText(pieces: [])
    /// 最近一次 pending 改變的時間與內容（停住判斷用）
    private var pendingText = ""
    private var pendingSince = 0.0
    /// 逐句重新辨識依序執行
    private var chain: Task<Void, Never>?

    /// 停在句尾標點多久就要求切句（秒）
    var settleWithPunctuation = 0.5

    init(language: Locale.Language, streamingModel: SpeechModel = .fast, recognizeModel: SpeechModel = .accurate) {
        self.language = language
        self.streamingModel = streamingModel
        self.recognizeModel = recognizeModel
    }

    func start() async throws {
        let s = try await SpeechSession.make(language: language, model: streamingModel)
        s.onVolatile = { [weak self] t in self?.handleStream(t) }
        s.onFinal = { [weak self] t in self?.handleStream(t) }
        s.onError = { [weak self] e in self?.onError?(e) }
        try await s.start()
        stream = s
    }

    /// 餵音訊（任何執行緒）
    nonisolated func feed(_ buffer: AVAudioPCMBuffer) {
        stream?.feed(buffer)
        guard let samples = Self.monoSamples(buffer) else { return }
        let cut = vad.withLock { $0.append(samples) }
        if !cut.isEmpty {
            Task { @MainActor [weak self] in for u in cut { self?.enqueue(u) } }
        }
    }

    /// 定時呼叫（約 0.1 秒）：辨識中的文字停在句尾標點夠久，就在那裡切句
    func tick(now: Double) {
        guard !pendingText.isEmpty, let last = pendingText.last, SubtitlePunctuation.terminators.contains(last),
              now - pendingSince >= settleWithPunctuation,
              let end = latest.pieces.last(where: { $0.start >= cutTime - 0.05 })?.end else { return }
        requestCut(at: end)
    }

    /// 結束：最後一句也辨識完才回來
    func finish() async {
        await stream?.finish()
        if let u = vad.withLock({ $0.flush() }) { enqueue(u) }
        await chain?.value
    }

    func cancel() {
        let s = stream
        Task { await s?.cancel() }
        chain?.cancel()
    }

    // MARK: - 內部

    private func handleStream(_ t: TimedText) {
        latest = t
        // 串流辨識認出字的地方一定有人講話（背景音樂大時音量分不出來）
        if let first = t.pieces.first(where: { $0.start >= cutTime - 0.05 && $0.end > $0.start }),
           let last = t.pieces.last(where: { $0.end > $0.start }) {
            vad.withLock { $0.hint(speechFrom: first.start, to: last.end) }
        }
        // 句尾標點後面已經接著下一句：在標點那裡切
        let after = t.pieces.filter { $0.start >= cutTime - 0.05 }
        if let i = after.lastIndex(where: { $0.text.last.map(SubtitlePunctuation.terminators.contains) ?? false }),
           i < after.count - 1 {
            requestCut(at: after[i].end)
        }
        updatePending()
    }

    private func requestCut(at time: Double) {
        guard time > cutTime else { return }
        if let u = vad.withLock({ $0.cut(at: time) }) { enqueue(u) }
    }

    private func updatePending() {
        let text = latest.after(cutTime).trimmingCharacters(in: .whitespaces)
        if text != pendingText {
            pendingText = text
            pendingSince = CACurrentMediaTime()
            onPending?(text)
        }
    }

    private func enqueue(_ u: Utterance) {
        cutTime = max(cutTime, u.end - VoiceSegmenter().postRoll)
        updatePending()
        // 串流辨識在這段時間認出的字（重新辨識失敗時的備案）
        let fallback = latest.pieces.filter { $0.start >= u.start - 0.05 && $0.start < u.end }.map(\.text).joined()
        let previous = chain
        let language = language, model = recognizeModel
        onDebug?(String(format: "切句 %.2f～%.2f（%.1f 秒）", u.start, u.end, u.duration))
        chain = Task { [weak self] in
            await previous?.value
            let t = CACurrentMediaTime()
            var text = (try? await SpeechSession.recognize(Self.buffer(u.samples), language: language, model: model)) ?? ""
            self?.onDebug?(String(format: "  重新辨識 %.0fms：%@（串流：%@）", (CACurrentMediaTime() - t) * 1000, text, fallback))
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !SubtitlePunctuation.hasContent(text) { text = fallback.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let self, SubtitlePunctuation.hasContent(text) else { return }
            self.onLine?(text, u.start, u.end)
        }
    }

    // MARK: - 音訊格式

    nonisolated static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoiceSegmenter.sampleRate,
                                      channels: 1, interleaved: false)!

    nonisolated static func buffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(samples.count, 1)))!
        b.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return b
    }

    /// 取出 16kHz 單聲道的樣本（ScreenCaptureKit 已設定成這個格式；其他格式就轉換）
    nonisolated static func monoSamples(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let n = Int(buffer.frameLength)
        guard n > 0 else { return [] }
        if buffer.format.sampleRate == VoiceSegmenter.sampleRate, let data = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: data[0], count: n))
        }
        guard let conv = AVAudioConverter(from: buffer.format, to: format) else { return nil }
        let cap = AVAudioFrameCount(Double(n) * VoiceSegmenter.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return nil }
        nonisolated(unsafe) var done = false
        nonisolated(unsafe) let input = buffer
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if done { status.pointee = .noDataNow; return nil }
            done = true
            status.pointee = .haveData
            return input
        }
        guard err == nil, let data = out.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }
}

enum SubtitlePunctuation {
    static let terminators: Set<Character> = ["。", "！", "？", "!", "?", "…", "♪"]

    /// 有實際文字（不是只有標點或空白）
    static func hasContent(_ s: String) -> Bool {
        s.contains { !terminators.contains($0) && !$0.isPunctuation && !$0.isWhitespace }
    }
}

/// 簡單的鎖
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
