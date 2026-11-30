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

// MARK: - 聽譯模式

@Suite struct SegmenterTests {
    @Test func commitsSentenceOnceSpeakerMovesOn() {
        var s = SubtitleSegmenter()
        // 逐字長出來：句尾標點後面還沒有新字時先不交出
        #expect(s.volatile("プロデューサーさん、おはようございます").isEmpty)
        #expect(s.volatile("プロデューサーさん、おはようございます。").isEmpty)
        #expect(s.pending == "プロデューサーさん、おはようございます。")
        // 後面出現新的字：前一句確定
        #expect(s.volatile("プロデューサーさん、おはようございます。今") == ["プロデューサーさん、おはようございます。"])
        #expect(s.pending == "今")
        // 同一句不會重複交出
        #expect(s.volatile("プロデューサーさん、おはようございます。今日のレッスンは").isEmpty)
        #expect(s.pending == "今日のレッスンは")
    }

    @Test func finalReturnsOnlyTheRest() {
        var s = SubtitleSegmenter()
        _ = s.volatile("おはようございます。今日は")
        #expect(s.final("おはようございます。今日はいい天気ですね。") == ["今日はいい天気ですね。"])
        // 新的一段
        #expect(s.final("次の一段です。") == ["次の一段です。"])
    }

    @Test func finalWithDroppedPunctuationDoesNotDuplicate() {
        var s = SubtitleSegmenter()
        _ = s.volatile("今日のレッスンは何時からですか？私")
        // 定案時「？」不見了（實測 SpeechTranscriber 會這樣）
        #expect(s.final("今日のレッスンは何時からですか私ちょっと緊張しています。") == ["私ちょっと緊張しています。"])
    }

    @Test func commitsWhenSpeakerPauses() {
        var s = SubtitleSegmenter()
        _ = s.volatile("おはようございます。", at: 0)
        #expect(s.tick(at: 0.3).isEmpty)                         // 還沒停夠久
        #expect(s.tick(at: 0.6) == ["おはようございます。"])        // 句尾標點 + 停 0.5 秒
        #expect(s.pending.isEmpty)
        // 接著講的下一句不會把上一句重複交出
        #expect(s.volatile("おはようございます。今日は", at: 1.5).isEmpty)
        #expect(s.pending == "今日は")
        // 沒有標點：要停 2 秒
        #expect(s.tick(at: 2.5).isEmpty)
        #expect(s.tick(at: 3.6) == ["今日は"])
        // 定案時只回傳剩下的
        #expect(s.final("おはようございます。今日はいい天気ですね。") == ["いい天気ですね。"])
    }

    @Test func keepsConsecutivePunctuationTogether() {
        var s = SubtitleSegmenter()
        #expect(s.volatile("えっ！？本当") == ["えっ！？"])
    }
}

@Suite struct SpeechTests {
    /// 用系統的日文語音（Kyoko）合成一段有停頓的對話，實際跑一次串流語音辨識
    @Test func recognizesSynthesizedJapanese() async throws {
        guard #available(macOS 26.0, *) else { return }
        let dir = FileManager.default.temporaryDirectory.appending(path: "kanpe-speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "drama.aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Kyoko", "-o", url.path,
                         "おはようございます。[[slnc 1200]] 今日もよろしくお願いします。"]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)

        let session: SpeechSession
        do {
            session = try await SpeechSession.make(language: Locale.Language(identifier: "ja"))
        } catch SpeechError.modelNotInstalled {
            return   // 這台沒有日文語音模型：略過
        }
        final class Box: @unchecked Sendable { var finals: [String] = []; var volatiles = 0 }
        let box = Box()
        await MainActor.run {
            session.onFinal = { box.finals.append($0) }
            session.onVolatile = { _ in box.volatiles += 1 }
        }
        try await session.start()

        let file = try AVAudioFile(forReading: url)
        let chunk: AVAudioFrameCount = 1600
        while file.framePosition < file.length {
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk)!
            try file.read(into: buf, frameCount: chunk)
            session.feed(buf)
        }
        await session.finish()
        let all = box.finals.joined()
        #expect(all.contains("おはようございます"), "辨識結果：\(box.finals)")
        #expect(all.contains("よろしくお願いします"), "辨識結果：\(box.finals)")
        #expect(box.volatiles > 0, "應該有暫定結果")
    }
}

@Suite struct StreamingPipelineTests {
    /// 照真實播放速度餵音訊（模擬播放廣播劇），走「語音辨識 → 斷句 → Apple 翻譯」，
    /// 檢查句子是在播放過程中陸續出現，而不是播完才一次出現。
    @MainActor
    @Test func sentencesAppearWhileAudioIsPlaying() async throws {
        guard #available(macOS 26.0, *) else { return }
        let dir = FileManager.default.temporaryDirectory.appending(path: "kanpe-stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "drama.aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Kyoko", "-o", url.path,
                         "プロデューサーさん、おはようございます。[[slnc 1500]] 今日のレッスンは何時からですか？ [[slnc 1500]] 私、ちょっと緊張しています。"]
        try say.run()
        say.waitUntilExit()

        let session: SpeechSession
        do { session = try await SpeechSession.make(language: Locale.Language(identifier: "ja")) }
        catch SpeechError.modelNotInstalled { return }

        var segmenter = SubtitleSegmenter()
        var lines: [(text: String, at: Double)] = []
        let t0 = CFAbsoluteTimeGetCurrent()
        session.onVolatile = { text in
            for s in segmenter.volatile(text, at: CFAbsoluteTimeGetCurrent()) { lines.append((s, CFAbsoluteTimeGetCurrent() - t0)) }
        }
        session.onFinal = { text in
            for s in segmenter.final(text) { lines.append((s, CFAbsoluteTimeGetCurrent() - t0)) }
        }
        try await session.start()

        // 每 100ms 餵 100ms 的音訊
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        while file.framePosition < file.length {
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk)!
            try file.read(into: buf, frameCount: chunk)
            session.feed(buf)
            try await Task.sleep(for: .milliseconds(100))
            for s in segmenter.tick(at: CFAbsoluteTimeGetCurrent()) { lines.append((s, CFAbsoluteTimeGetCurrent() - t0)) }
        }
        let audioEnd = CFAbsoluteTimeGetCurrent() - t0
        let beforeEnd = lines.filter { $0.at < audioEnd }.count
        await session.finish()

        // 翻譯（Apple，沒下載語言就略過翻譯檢查）
        let controller = TranslatorController()
        var translated: [String] = []
        for line in lines {
            try? await controller.translateLine(line.text, source: Locale.Language(identifier: "ja")) {
                translated.append($0)
            }
        }
        let report = lines.map { String(format: "+%.1fs %@", $0.at, $0.text) }.joined(separator: "\n")
        print("音檔 \(String(format: "%.1f", duration)) 秒，餵完 \(String(format: "%.1f", audioEnd)) 秒\n\(report)\n譯文：\(translated)")

        let all = lines.map(\.text).joined()
        #expect(all.contains("おはようございます"), "\(report)")
        #expect(all.contains("緊張"), "\(report)")
        #expect(lines.count >= 3, "應斷成至少三句：\n\(report)")
        #expect(beforeEnd >= 2, "至少兩句應在播放過程中就出現（實際 \(beforeEnd) 句）：\n\(report)")
        if !translated.isEmpty { #expect(translated.count == lines.count) }
    }
}
