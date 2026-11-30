@preconcurrency import AVFAudio
import CoreMedia
import Foundation
@preconcurrency import Speech

enum SpeechError: LocalizedError {
    case unsupportedLocale(String)
    case modelNotInstalled(String)
    case needsMacOS26

    var errorDescription: String? {
        switch self {
        case .unsupportedLocale(let l): return "語音辨識不支援 \(l)"
        case .modelNotInstalled(let l): return "尚未下載 \(l) 的語音辨識模型"
        case .needsMacOS26: return "聽譯模式需要 macOS 26 以上"
        }
    }
}

/// 帶時間的辨識結果：每一小段文字在音訊裡的起訖秒數（從開始餵音訊算起）
struct TimedText: Sendable, Equatable {
    struct Piece: Sendable, Equatable {
        var text: String
        var start: Double
        var end: Double
    }
    var pieces: [Piece]
    var string: String { pieces.map(\.text).joined() }

    /// 只留下在 `time` 之後才開始講的部分（已經切出去重新辨識的就不要再顯示）
    func after(_ time: Double) -> String {
        pieces.filter { $0.start >= time - 0.05 }.map(\.text).joined()
    }
}

/// 串流語音辨識：餵進 PCM 音訊，回報暫定／定案文字（macOS 26 SpeechAnalyzer，完全在本機執行）
/// 語音辨識模式：串流（辨識中的暫定文字）用快速，逐句重新辨識用準確。
///
/// 實測（`SpeechExperiment`）也比較過 DictationTranscriber（Siri 聽寫模型）：它的專有名詞提示
///（`AnalysisContext.contextualStrings`）能讓人名寫對，但多人對話時會整句漏掉，錯字率約 75%，
/// 不適合廣播劇；SpeechTranscriber 則不理會專有名詞提示。所以兩者都沒有採用。
enum SpeechModel: String, CaseIterable, Sendable {
    /// 快速模式（`.fastResults`）：暫定結果較快、正確率稍低
    case fast
    /// 不開快速模式：比較準
    case accurate

    var title: String {
        switch self {
        case .fast: return "快速"
        case .accurate: return "準確"
        }
    }
}

@available(macOS 26.0, *)
final class SpeechSession: @unchecked Sendable {
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private let lock = NSLock()

    /// 暫定結果（在主執行緒呼叫）
    var onVolatile: (@MainActor (TimedText) -> Void)?
    /// 定案結果（在主執行緒呼叫）
    var onFinal: (@MainActor (TimedText) -> Void)?
    var onError: (@MainActor (Error) -> Void)?

    let locale: Locale
    let model: SpeechModel

    private init(locale: Locale, model: SpeechModel) {
        self.locale = locale
        self.model = model
        transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                        reportingOptions: model == .fast ? [.volatileResults, .fastResults] : [.volatileResults],
                                        attributeOptions: [.audioTimeRange])
        analyzer = SpeechAnalyzer(modules: [transcriber],
                                  options: .init(priority: .userInitiated, modelRetention: .processLifetime))
    }

    /// 建立辨識 session；模型沒安裝時丟出 `SpeechError.modelNotInstalled`
    static func make(language: Locale.Language, model: SpeechModel = .fast) async throws -> SpeechSession {
        let wanted = Locale(identifier: language.maximalIdentifier)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw SpeechError.unsupportedLocale(LanguageDetect.displayName(language))
        }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            throw SpeechError.modelNotInstalled(LanguageDetect.displayName(language))
        }
        return SpeechSession(locale: locale, model: model)
    }

    /// 下載語音辨識模型（使用者按了「下載」才呼叫）
    static func downloadModel(language: Locale.Language) async throws {
        let wanted = Locale(identifier: language.maximalIdentifier)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw SpeechError.unsupportedLocale(LanguageDetect.displayName(language))
        }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        try await AssetInventory.assetInstallationRequest(supporting: [module])?.downloadAndInstall()
    }

    func start() async throws {
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        lock.withLock { analyzerFormat = format }
        try await analyzer.prepareToAnalyze(in: format)

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
        lock.withLock { inputContinuation = continuation }

        let transcriber = self.transcriber
        // 辨識結束（finish/cancel）時迴圈就會結束，所以這裡直接持有 self
        resultsTask = Task { [self] in
            do {
                for try await r in transcriber.results {
                    let text = Self.timed(r.text)
                    let final = r.isFinal
                    await MainActor.run {
                        if final { self.onFinal?(text) } else { self.onVolatile?(text) }
                    }
                }
            } catch {
                await MainActor.run { self.onError?(error) }
            }
        }
        try await analyzer.start(inputSequence: stream)
    }

    static func timed(_ s: AttributedString) -> TimedText {
        var pieces: [TimedText.Piece] = []
        var lastEnd = 0.0
        for run in s.runs {
            let text = String(s[run.range].characters)
            if let r = run.audioTimeRange {
                let start = r.start.seconds, end = r.end.seconds
                pieces.append(.init(text: text, start: start, end: end))
                lastEnd = end
            } else {
                // 標點之類沒有時間的字：接在前一段後面
                pieces.append(.init(text: text, start: lastEnd, end: lastEnd))
            }
        }
        return TimedText(pieces: pieces)
    }

    /// 辨識一段完整的音訊（逐句重新辨識用）：開一個新的辨識、餵完、等定案。
    /// 串流辨識在長時間、多人對話時會漏句或被前後文帶偏，一句一句單獨辨識準很多。
    static func recognize(_ buffer: AVAudioPCMBuffer, language: Locale.Language,
                          model: SpeechModel = .accurate) async throws -> String {
        let session = try await make(language: language, model: model)
        let box = FinalBox()
        await MainActor.run { session.onFinal = { box.parts.append($0.string) } }
        try await session.start()
        session.feed(buffer)
        await session.finish()
        return await MainActor.run { box.parts.joined() }
    }

    private final class FinalBox: @unchecked Sendable { var parts: [String] = [] }

    /// 餵音訊（任何執行緒都可以呼叫；格式不同會自動轉換）
    func feed(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let continuation = inputContinuation, let target = analyzerFormat else { return }
        if buffer.format == target {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        // convert 的回呼是同步執行的，不會跨執行緒
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = buffer
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        if error == nil, out.frameLength > 0 {
            continuation.yield(AnalyzerInput(buffer: out))
        }
    }

    /// 停止：把還沒定案的部分定案後結束
    func finish() async {
        let c = lock.withLock { () -> AsyncStream<AnalyzerInput>.Continuation? in
            defer { inputContinuation = nil }
            return inputContinuation
        }
        c?.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
    }

    /// 立刻停止，不等定案
    func cancel() async {
        let c = lock.withLock { () -> AsyncStream<AnalyzerInput>.Continuation? in
            defer { inputContinuation = nil }
            return inputContinuation
        }
        c?.finish()
        await analyzer.cancelAndFinishNow()
        resultsTask?.cancel()
    }
}
