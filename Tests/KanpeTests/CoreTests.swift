import AppKit
import AVFAudio
import Testing
@testable import Kanpe

// 不需要螢幕錄製權限的測試。需要權限的（擷取座標、焦點）在 App 的 --selftest 模式裡。

/// 把幾行文字畫成 2x 的 CGImage（模擬 Retina 截圖）
private func render(_ lines: [(String, CGFloat)], fontSize: CGFloat = 28,
                    size: CGSize = CGSize(width: 640, height: 260)) -> CGImage {
    let scale: CGFloat = 2
    let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                        bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: scale, y: scale)
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(origin: .zero, size: size))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize),
                                                .foregroundColor: NSColor.black]
    // y 是從頂端往下的距離
    for (text, y) in lines {
        (text as NSString).draw(at: NSPoint(x: 20, y: size.height - y - fontSize * 1.2), withAttributes: attrs)
    }
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

private func squash(_ s: String) -> String { s.filter { !$0.isWhitespace } }

@Suite struct OCRTests {
    @Test func recognizesJapanese() async throws {
        let img = render([("こんにちは、プロデューサーさん！", 20)])
        let text = try await OCR.recognize(img, source: .ja)
        #expect(squash(text).contains("こんにちは、プロデューサーさん"))
    }

    @Test func joinsWrappedLinesAndKeepsParagraphs() async throws {
        let img = render([
            ("今日はとてもいい天気ですね、みんなで公園へ", 20),
            ("散歩に行きましょう。", 58),          // 自動換行：應接回同一段
            ("明日は雨が降るそうです。", 160),     // 大間距：新段落
        ])
        let text = try await OCR.recognize(img, source: .ja)
        let paragraphs = text.components(separatedBy: "\n\n")
        #expect(paragraphs.count == 2, "實際結果：\(text)")
        #expect(!paragraphs[0].contains("\n"), "第一段應接成一行：\(text)")
        #expect(squash(paragraphs[0]).hasSuffix("散歩に行きましょう。"))
    }

    @Test func autoModeHandlesEnglish() async throws {
        let img = render([("Press START to continue", 20)])
        let text = try await OCR.recognize(img, source: .auto)
        #expect(text.lowercased().contains("press start to continue"))
    }
}

@Suite struct LanguageTests {
    @Test func detect() {
        #expect(LanguageDetect.detect("勇者よ、目覚めなさい").languageCode == .japanese)
        #expect(LanguageDetect.detect("안녕하세요").languageCode == .korean)
        #expect(LanguageDetect.detect("The quick brown fox jumps over the lazy dog").languageCode == .english)
        #expect(LanguageDetect.detect("这是一个用来测试简体中文的句子，我们现在开始吧").maximalIdentifier.hasPrefix("zh-Hans"))
        #expect(LanguageDetect.isTraditionalChinese(LanguageDetect.detect("這是一個用來測試繁體中文的句子，我們現在開始吧")))
    }

    @MainActor
    @Test func appleTranslationMapping() async {
        let target = await TranslationLanguages.target()
        #expect(target.maximalIdentifier == "zh-Hant-TW")
        let ja = await TranslationLanguages.normalize(Locale.Language(identifier: "ja"))
        #expect(ja?.maximalIdentifier == "ja-Jpan-JP")
        let hans = await TranslationLanguages.normalize(Locale.Language(identifier: "zh-Hans"))
        #expect(hans?.maximalIdentifier == "zh-Hans-CN")
        // en-GB 這類變體可以退回同語言
        let en = await TranslationLanguages.normalize(Locale.Language(identifier: "en"))
        #expect(en?.languageCode == .english)
    }
}

@Suite struct LLMTests {
    @Test func stripThinking() {
        #expect(LLMTranslator.stripThinking("<think>想一下</think>\n你好") == "你好")
        #expect(LLMTranslator.stripThinking("你好<think>還沒想完") == "你好")
        #expect(LLMTranslator.stripThinking("  你好  ") == "你好")
    }

    @Test func cacheEviction() {
        let c = TranslationCache()
        for i in 0..<450 { c.set("k\(i)", "v\(i)") }
        #expect(c.get("k0") == nil)
        #expect(c.get("k449") == "v449")
    }
}

@Suite struct LiveTests {
    @Test func sameTextToleratesOCRNoise() {
        #expect(LiveText.isSame("今日もよろしく お願いします。", "今日もよろしくお願いします。"))
        // 長句裡錯一個字：視為同一句，不重翻
        #expect(LiveText.isSame("冒険の準備はできましたか？それでは出発しましょう",
                                "冒険の準備はできましたか？それでは出発しましよう"))
        // 短句錯字或不同句：要重翻
        #expect(!LiveText.isSame("はい", "いいえ"))
        #expect(!LiveText.isSame("今日もよろしくお願いします。", "明日もよろしくお願いします。今日は"))
        #expect(!LiveText.isSame("", "こんにちは"))
    }

    @Test func signatureDetectsTextChange() {
        let w = 400, h = 100
        func sig(glyphAt gx: Int?) -> [UInt8] {
            LiveCapture.signature(width: w, height: h) { x, y in
                if let gx, (gx..<gx + 12).contains(x), (40..<60).contains(y) { return 0 }  // 一個黑色「字」
                return 255
            }
        }
        let blank = sig(glyphAt: nil)
        #expect(!LiveCapture.differs(blank, sig(glyphAt: nil)))
        #expect(LiveCapture.differs(blank, sig(glyphAt: 100)))
        #expect(LiveCapture.differs(sig(glyphAt: 100), sig(glyphAt: 200)))
    }
}


// MARK: - 聽譯

/// 產生測試聲音：一段一段的「人聲」（多個頻率疊加、有音節起伏）中間夾著停頓，可加背景噪音
private func syntheticSpeech(_ parts: [(speech: Double, pause: Double)], noise: Float = 0) -> [Float] {
    var out: [Float] = []
    var rng = SystemRandomNumberGenerator()
    for part in parts {
        let n = Int(part.speech * 16_000)
        for i in 0..<n {
            let t = Double(i) / 16_000
            let syllable = 0.5 + 0.5 * sin(2 * .pi * 4 * t)        // 每秒 4 個音節
            let v = sin(2 * .pi * 220 * t) + 0.5 * sin(2 * .pi * 440 * t) + 0.3 * sin(2 * .pi * 880 * t)
            out.append(Float(v * syllable * 0.2))
        }
        out += [Float](repeating: 0, count: Int(part.pause * 16_000))
    }
    if noise > 0 { for i in out.indices { out[i] += Float.random(in: -1...1, using: &rng) * noise } }
    return out
}

/// 分成 0.1 秒一塊餵進去（模擬 ScreenCaptureKit 送來的音訊）
private func feedAll(_ samples: [Float], into seg: inout VoiceSegmenter) -> [Utterance] {
    var out: [Utterance] = []
    var i = 0
    while i < samples.count {
        let j = min(i + 1600, samples.count)
        out += seg.append(Array(samples[i..<j]))
        i = j
    }
    if let u = seg.flush() { out.append(u) }
    return out
}

@Suite struct VoiceSegmenterTests {
    @Test func splitsOnPauses() {
        var seg = VoiceSegmenter()
        let audio = syntheticSpeech([(0.3, 0), (1.5, 1.0), (2.0, 0.8), (1.0, 1.0)])
        let u = feedAll(audio, into: &seg)
        #expect(u.count == 3, "\(u.map { ($0.start, $0.end) })")
        // 第一句從 0.3 秒開始講，往前多留 preRoll
        if let first = u.first {
            #expect(abs(first.start - (0.3 - seg.preRoll)) < 0.1)
            #expect(abs(first.end - (1.8 + seg.postRoll)) < 0.1)
        }
    }

    @Test func worksOverBackgroundNoise() {
        var seg = VoiceSegmenter()
        let audio = syntheticSpeech([(0.0, 3.0), (1.5, 1.0), (1.5, 1.0)], noise: 0.01)
        let u = feedAll(audio, into: &seg)
        // 剛開始 1 秒還不知道背景多大聲，噪音可能被切成一段（交給辨識器會是空的，會被丟掉）；
        // 之後兩句人聲要正確切開
        let speech = u.filter { $0.end > 2.0 }
        #expect(speech.count == 2, "\(u.map { ($0.start, $0.end) })")
        #expect(u.filter { $0.end <= 2.0 }.allSatisfy { $0.end < 1.6 }, "噪音只會在開頭被誤判")
    }

    @Test func shortPausesInsideASentenceDoNotSplit() {
        var seg = VoiceSegmenter()
        let audio = syntheticSpeech([(0.5, 0.0), (0.8, 0.25), (0.8, 0.25), (0.8, 1.0)])
        #expect(feedAll(audio, into: &seg).count == 1)
    }

    @Test func ignoresClicks() {
        var seg = VoiceSegmenter()
        let audio = syntheticSpeech([(0.5, 0.5), (0.08, 1.0), (0.1, 1.0)])
        // 0.5 秒那段算一句，0.08 / 0.1 秒的雜音不算
        #expect(feedAll(audio, into: &seg).count == 1)
    }

    @Test func forcesCutWhenNoPause() {
        var seg = VoiceSegmenter()
        seg.maxLength = 4
        let u = feedAll(syntheticSpeech([(9.0, 0.5)]), into: &seg)
        #expect(u.count >= 2, "沒有停頓也要在 maxLength 內切開：\(u.map { ($0.start, $0.end) })")
        #expect(u.allSatisfy { $0.duration <= 4.5 })
    }

    @Test func externalCutAndHint() {
        var seg = VoiceSegmenter()
        var out = seg.append(syntheticSpeech([(0.0, 0.5), (3.0, 0.0)]))
        #expect(out.isEmpty)
        // 串流辨識說 2.0 秒有句尾標點
        let cut = seg.cut(at: 2.0)
        #expect(cut != nil)
        #expect(abs((cut?.end ?? 0) - (2.0 + seg.postRoll)) < 0.05)
        out = seg.append(syntheticSpeech([(0.0, 1.0)]))
        // 後半段（2.15～3.5 秒）在停頓後交出去，不會和前半段重疊
        #expect(out.count == 1)
        if let rest = out.first, let cut { #expect(rest.start >= cut.end - 0.001) }

        // 聲音小到分不出來，但辨識器認出了字：照樣切出一句
        var quiet = VoiceSegmenter()
        let silence = [Float](repeating: 0.0005, count: 16_000 * 3)
        _ = quiet.append(Array(silence[0..<16_000 * 2]))
        quiet.hint(speechFrom: 0.8, to: 1.6)
        let u = quiet.append(Array(silence[(16_000 * 2)...]))
        #expect(u.count == 1, "hint 標出來的那段要交出去")
    }
}

@Suite struct SpeechTests {
    /// 用系統的日文語音（Kyoko）合成一段有停頓的對話，實際跑一次串流語音辨識
    @Test func recognizesSynthesizedJapanese() async throws {
        guard #available(macOS 26.0, *) else { return }
        let url = try synthesize("おはようございます。[[slnc 1200]] 今日もよろしくお願いします。")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let session: SpeechSession
        do {
            session = try await SpeechSession.make(language: Locale.Language(identifier: "ja"))
        } catch SpeechError.modelNotInstalled {
            return   // 這台沒有日文語音模型：略過
        }
        final class Box: @unchecked Sendable { var finals: [TimedText] = []; var volatiles = 0 }
        let box = Box()
        await MainActor.run {
            session.onFinal = { box.finals.append($0) }
            session.onVolatile = { _ in box.volatiles += 1 }
        }
        try await session.start()
        let file = try AVAudioFile(forReading: url)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buf)
        session.feed(buf)
        await session.finish()
        let all = box.finals.map(\.string).joined()
        #expect(all.contains("おはようございます"), "辨識結果：\(all)")
        #expect(all.contains("よろしくお願いします"), "辨識結果：\(all)")
        #expect(box.volatiles > 0, "應該有暫定結果")
        // 每個字都有時間，而且第二句在 1.2 秒停頓之後
        let pieces = box.finals.flatMap(\.pieces)
        if let p = pieces.first(where: { $0.text.contains("今日") || $0.text.contains("よろしく") }) {
            #expect(p.start > 1.5, "第二句的時間：\(p)")
        }
    }

    /// 單獨辨識一句（逐句重新辨識用）
    @Test func recognizesOneUtterance() async throws {
        guard #available(macOS 26.0, *) else { return }
        let url = try synthesize("今日のレッスンは何時からですか？")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let file = try AVAudioFile(forReading: url)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buf)
        let text: String
        do { text = try await SpeechSession.recognize(buf, language: Locale.Language(identifier: "ja")) }
        catch SpeechError.modelNotInstalled { return }
        #expect(text.contains("レッスン"), "\(text)")
    }
}

/// 用 Kyoko 合成語音，存成 16kHz 單聲道 WAV
func synthesize(_ text: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "kanpe-say-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appending(path: "say.wav")
    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-v", "Kyoko", "-o", url.path, "--file-format=WAVE", "--data-format=LEF32@16000", text]
    try say.run()
    say.waitUntilExit()
    return url
}

@Suite struct StreamingPipelineTests {
    /// 照真實播放速度餵音訊（模擬播放廣播劇），走「串流辨識 + 切句 → 逐句重新辨識 → Apple 翻譯」，
    /// 檢查句子是在播放過程中陸續出現，而不是播完才一次出現。
    @MainActor
    @Test func sentencesAppearWhileAudioIsPlaying() async throws {
        guard #available(macOS 26.0, *) else { return }
        let url = try synthesize("プロデューサーさん、おはようございます。[[slnc 1500]] 今日のレッスンは何時からですか？ [[slnc 1500]] 私、ちょっと緊張しています。")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let pipeline = ListeningPipeline(language: Locale.Language(identifier: "ja"))
        do { try await pipeline.start() } catch SpeechError.modelNotInstalled { return }
        var lines: [(text: String, at: Double, end: Double)] = []
        var pendings = 0
        let t0 = CFAbsoluteTimeGetCurrent()
        pipeline.onLine = { text, _, end in lines.append((text, CFAbsoluteTimeGetCurrent() - t0, end)) }
        pipeline.onPending = { if !$0.isEmpty { pendings += 1 } }

        // 每 100ms 餵 100ms 的音訊
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        while file.framePosition < file.length {
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk)!
            try file.read(into: buf, frameCount: chunk)
            pipeline.feed(buf)
            try await Task.sleep(for: .milliseconds(100))
            pipeline.tick(now: CACurrentMediaTime())
        }
        let audioEnd = CFAbsoluteTimeGetCurrent() - t0
        let beforeEnd = lines.filter { $0.at < audioEnd }.count
        await pipeline.finish()

        let controller = TranslatorController()
        var translated: [String] = []
        for line in lines {
            try? await controller.translateLine(line.text, source: Locale.Language(identifier: "ja")) {
                translated.append($0)
            }
        }
        // 每句講完（含 postRoll）到出現的時間
        let report = lines.map { String(format: "+%.1fs（講完後 %.2fs）%@", $0.at, $0.at - $0.end, $0.text) }.joined(separator: "\n")
        print("音檔 \(String(format: "%.1f", duration)) 秒，餵完 \(String(format: "%.1f", audioEnd)) 秒\n\(report)\n譯文：\(translated)")

        let all = lines.map(\.text).joined()
        #expect(all.contains("おはようございます"), "\(report)")
        #expect(all.contains("緊張"), "\(report)")
        #expect(lines.count == 3, "應斷成三句：\n\(report)")
        #expect(beforeEnd >= 2, "至少兩句應在播放過程中就出現（實際 \(beforeEnd) 句）：\n\(report)")
        #expect(pendings > 0, "講話中應該有「辨識中」的文字")
        if !translated.isEmpty { #expect(translated.count == lines.count) }
    }
}
