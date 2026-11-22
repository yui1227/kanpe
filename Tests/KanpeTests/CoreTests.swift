import AppKit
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
