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

/// 把語音辨識的「暫定／定案」結果切成要翻譯的句子。
///
/// - 暫定文字裡出現句尾標點，而且標點後面已經辨識出新的字（代表講者已經往下說，前面不太會再變），
///   就先把那一句交出去翻譯，不必等整段講完。
/// - 暫定文字停住不動（講者在停頓）：結尾是句尾標點時停 `settleWithPunctuation` 秒、
///   沒有標點時停 `settleWithoutPunctuation` 秒就交出去。辨識器在講話中大約每秒更新一次，
///   停頓時完全不更新，所以「停住」幾乎就代表一句講完了。不必等下一句開口或整段定案。
/// - 定案時把這一段還沒交出去的部分交出去，然後開始下一段。
/// - 定案文字有時會跟暫定時不同（例如少了標點），用比對找出已交出的部分，避免重複翻譯。
struct SubtitleSegmenter {
    static let terminators: Set<Character> = ["。", "！", "？", "!", "?", "…", "♪"]

    /// 這一段（utterance）已經交出去翻譯的句子
    private(set) var committed: [String] = []

    /// 目前還沒交出去的暫定文字（給字幕條顯示「辨識中」）
    private(set) var pending = ""
    /// pending 最後一次改變的時間
    private var pendingSince: Double = 0

    var settleWithPunctuation: Double = 0.5
    var settleWithoutPunctuation: Double = 2.0

    /// 定時呼叫：暫定文字停住夠久就交出去
    mutating func tick(at now: Double) -> [String] {
        guard !pending.isEmpty else { return [] }
        let endsSentence = pending.last.map { Self.terminators.contains($0) } ?? false
        let wait = endsSentence ? settleWithPunctuation : settleWithoutPunctuation
        guard now - pendingSince >= wait else { return [] }
        let sentence = pending
        committed.append(sentence)
        pending = ""
        return [sentence]
    }

    /// 收到暫定結果，回傳可以先翻譯的完整句子
    mutating func volatile(_ text: String, at now: Double = 0) -> [String] {
        let rest = remainder(of: text)
        var out: [String] = []
        var current = ""
        var lastCut = rest.startIndex
        var i = rest.startIndex
        while i < rest.endIndex {
            let c = rest[i]
            current.append(c)
            let next = rest.index(after: i)
            // 連續標點（例如「！？」「……」）一起算進同一句
            if Self.terminators.contains(c), next < rest.endIndex, !Self.terminators.contains(rest[next]) {
                let sentence = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !sentence.isEmpty { out.append(sentence) }
                current = ""
                lastCut = next
            }
            i = next
        }
        committed += out
        let newPending = String(rest[lastCut...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if newPending != pending { pendingSince = now }
        pending = newPending
        return out
    }

    /// 收到定案結果，回傳這一段剩下要翻譯的部分，並開始新的一段
    mutating func final(_ text: String) -> [String] {
        let rest = remainder(of: text).trimmingCharacters(in: .whitespacesAndNewlines)
        committed = []
        pending = ""
        return rest.isEmpty ? [] : [rest]
    }

    /// 去掉已經交出去的部分
    private func remainder(of text: String) -> Substring {
        guard !committed.isEmpty else { return Substring(text) }
        let done = committed.joined()
        if text.hasPrefix(done) { return text.dropFirst(done.count) }
        // 文字被改過（例如標點不同）：忽略標點與空白再比對一次
        let strip: (Character) -> Bool = { Self.terminators.contains($0) || $0.isWhitespace || "、，,".contains($0) }
        let doneCore = done.filter { !strip($0) }
        var matched = 0
        var idx = text.startIndex
        while idx < text.endIndex, matched < doneCore.count {
            if !strip(text[idx]) {
                guard text[idx] == doneCore[doneCore.index(doneCore.startIndex, offsetBy: matched)] else { break }
                matched += 1
            }
            idx = text.index(after: idx)
        }
        if matched == doneCore.count {
            // 已交出的句子後面緊接的標點也一併略過
            while idx < text.endIndex, strip(text[idx]) { idx = text.index(after: idx) }
            return text[idx...]
        }
        // 對不上：用最後一句定位
        if let last = committed.last, let r = text.range(of: last, options: .backwards) {
            return text[r.upperBound...]
        }
        return Substring(text)
    }
}

/// 串流語音辨識：餵進 PCM 音訊，回報暫定／定案文字（macOS 26 SpeechAnalyzer，完全在本機執行）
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
    var onVolatile: (@MainActor (String) -> Void)?
    /// 定案結果（在主執行緒呼叫）
    var onFinal: (@MainActor (String) -> Void)?
    var onError: (@MainActor (Error) -> Void)?

    let locale: Locale

    private init(locale: Locale) {
        self.locale = locale
        transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                        reportingOptions: [.volatileResults, .fastResults],
                                        attributeOptions: [.audioTimeRange])
        analyzer = SpeechAnalyzer(modules: [transcriber],
                                  options: .init(priority: .userInitiated, modelRetention: .processLifetime))
    }

    /// 建立辨識 session；模型沒安裝時丟出 `SpeechError.modelNotInstalled`
    static func make(language: Locale.Language) async throws -> SpeechSession {
        let wanted = Locale(identifier: language.maximalIdentifier)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw SpeechError.unsupportedLocale(LanguageDetect.displayName(language))
        }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            throw SpeechError.modelNotInstalled(LanguageDetect.displayName(language))
        }
        return SpeechSession(locale: locale)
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
                    let text = String(r.text.characters)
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
