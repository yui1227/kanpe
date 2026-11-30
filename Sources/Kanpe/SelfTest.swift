import AppKit
import AVFAudio
import QuartzCore

/// 自我測試：`open build/Kanpe.app --args --selftest`
/// 必須以 App 身分啟動（不能直接從終端機執行執行檔），螢幕錄製權限才會算在本 App 上。
/// 結果寫到 ~/Library/Logs/Kanpe/selftest.log，跑完自動結束。
@MainActor
enum SelfTest {
    static let sampleText = "こんにちは、プロデューサーさん！"

    private static var lines: [String] = []
    private static var failures = 0

    private static func log(_ s: String) {
        lines.append(s)
        print(s)
    }

    private static func check(_ ok: Bool, _ s: String) {
        if !ok { failures += 1 }
        log((ok ? "  ✅ " : "  ❌ ") + s)
    }

    static func run(controller: TranslatorController, listening: ListeningController) async {
        log("Kanpe 自我測試 \(Date())")
        log("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        for (i, s) in NSScreen.screens.enumerated() {
            log("螢幕 \(i)：frame=\(s.frame) visible=\(s.visibleFrame) scale=\(s.backingScaleFactor)")
        }
        let permitted = CGPreflightScreenCaptureAccess()
        check(permitted, "螢幕錄製權限")

        if permitted {
            for screen in NSScreen.screens { await testCapture(on: screen) }
        }
        await testTranslation(controller)
        if permitted { await testLive(controller) }
        if permitted { await testWindowCapture() }
        if permitted { await testListening(listening) }
        await testAnchor(controller)
        await testResize(controller)
        await testFocus()

        log(failures == 0 ? "\n全部通過" : "\n失敗 \(failures) 項")
        write()
    }

    // MARK: - 擷取座標 / OCR / 排除自己

    private static func testCapture(on screen: NSScreen) async {
        let vf = screen.visibleFrame
        // 刻意用非整數座標，看看半點位置會不會造成偏移
        let rect = NSRect(x: (vf.midX - 220).rounded() + 0.5, y: (vf.midY - 50).rounded(), width: 440, height: 100)
        log("\n[擷取] 螢幕 \(screen.localizedName) 測試區域（AppKit）\(rect)")

        let window = PatternWindow(rect: rect)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))

        let margin: CGFloat = 20
        let scale = screen.backingScaleFactor
        do {
            let outer = rect.insetBy(dx: -margin, dy: -margin)
            let t = CACurrentMediaTime()
            let img = try await ScreenCapture.capture(rect: outer, excludingSelf: false)
            log("  擷取 \(Int((CACurrentMediaTime() - t) * 1000))ms，影像 \(img.width)×\(img.height)，重新查詢 content=\(ScreenCapture.lastCaptureRefreshed)")
            let expW = Int((outer.width * scale).rounded()), expH = Int((outer.height * scale).rounded())
            check(abs(img.width - expW) <= 1 && abs(img.height - expH) <= 1,
                  "影像尺寸符合 Retina 倍率（預期 \(expW)×\(expH)）")

            if let box = redBoundingBox(img) {
                // 影像左上原點；紅框應該在四邊各 margin*scale 的位置
                let left = CGFloat(box.minX) / scale - margin
                let top = CGFloat(box.minY) / scale - margin
                let right = CGFloat(img.width - 1 - box.maxX) / scale - margin
                let bottom = CGFloat(img.height - 1 - box.maxY) / scale - margin
                log(String(format: "  紅框偏移（pt）：左 %.2f 上 %.2f 右 %.2f 下 %.2f", left, top, right, bottom))
                check([left, top, right, bottom].allSatisfy { abs($0) <= 1.01 }, "擷取座標無偏移（容許 1pt）")
            } else {
                check(false, "影像中找不到測試圖案的紅框")
            }

            let inner = try await ScreenCapture.capture(rect: rect, excludingSelf: false)
            let t2 = CACurrentMediaTime()
            let text = try await OCR.recognize(inner, source: .auto)
            log("  OCR \(Int((CACurrentMediaTime() - t2) * 1000))ms：\(text.replacingOccurrences(of: "\n", with: "⏎"))")
            let norm = { (s: String) in s.filter { !$0.isWhitespace } }
            check(norm(text).contains(norm(sampleText)), "OCR 辨識出測試文字")

            let excluded = try await ScreenCapture.capture(rect: outer, excludingSelf: true)
            saveImage(img, name: "capture-\(screen.localizedName.isEmpty ? "screen" : screen.localizedName).png")
            saveImage(excluded, name: "excluded-\(screen.localizedName.isEmpty ? "screen" : screen.localizedName).png")
            check(redBoundingBox(excluded) == nil, "排除本 App 視窗後拍不到測試圖案")
        } catch {
            check(false, "擷取失敗：\(error.localizedDescription)")
        }
    }

    /// 找出測試圖案紅框的位置（像素座標，左上原點）。
    /// 只認「整列／整欄超過 60% 是紅色」的線，背景裡零星的紅色內容不會干擾。
    private static func redBoundingBox(_ image: CGImage) -> (minX: Int, minY: Int, maxX: Int, maxY: Int)? {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rowRed = [Int](repeating: 0, count: h), colRed = [Int](repeating: 0, count: w)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                if data[i] > 180, data[i + 1] < 110, data[i + 2] < 110 {
                    rowRed[y] += 1
                    colRed[x] += 1
                }
            }
        }
        // 紅框的上下邊是「很紅的列」，左右邊是「很紅的欄」；框本身約佔外擴區域的 90%/70%
        let rows = rowRed.indices.filter { Double(rowRed[$0]) > Double(w) * 0.6 }
        let cols = colRed.indices.filter { Double(colRed[$0]) > Double(h) * 0.5 }
        guard let minY = rows.first, let maxY = rows.last, let minX = cols.first, let maxX = cols.last,
              maxY > minY, maxX > minX else { return nil }
        // CGContext 的記憶體第一列就是影像最上面一列
        return (minX, minY, maxX, maxY)
    }

    // MARK: - Apple 翻譯

    private static func testTranslation(_ c: TranslatorController) async {
        log("\n[Apple 翻譯]")
        let ja = Locale.Language(identifier: "ja")
        guard let src = await TranslationLanguages.normalize(ja) else {
            check(false, "支援清單裡找不到日文"); return
        }
        let target = await TranslationLanguages.target()
        log("  語言對應：ja → \(src.minimalIdentifier)（\(src.maximalIdentifier)），目標 → \(target.minimalIdentifier)（\(target.maximalIdentifier)）")
        check(target.maximalIdentifier == "zh-Hant-TW", "目標語言對應到台灣繁體中文")
        let status = await TranslationLanguages.status(src, target)
        log("  日文 → 繁中 語言狀態：\(status)")
        guard status == .installed else {
            log("  ⚠️ 語言尚未下載，略過翻譯測試（實際框選翻譯一次，在下載視窗按下載即可）")
            return
        }

        let texts = [sampleText, "今日もよろしくお願いします。"]
        for bridge in [false, true] {
            c.apple.forceBridge = bridge
            let name = bridge ? "SwiftUI 橋接（.translationTask，macOS 15 路徑）" : "直接 session（macOS 26 路徑）"
            if bridge {
                // 橋接需要 ResultView 在畫面上
                let vf = NSScreen.main?.visibleFrame ?? .zero
                c.vm.begin(width: 420)
                c.panel.show(near: NSRect(x: vf.midX - 200, y: vf.midY, width: 400, height: 100), width: 420)
                try? await Task.sleep(for: .milliseconds(300))
            }
            for (i, text) in texts.enumerated() {
                let t = CACurrentMediaTime()
                do {
                    let r = try await withTimeout(10) {
                        try await c.apple.translate(text, source: src, target: target)
                    }
                    log("  \(name) 第 \(i + 1) 次 \(Int((CACurrentMediaTime() - t) * 1000))ms：\(r)")
                    check(!r.isEmpty && r != text, "\(name) 第 \(i + 1) 次有結果" + (i > 0 && bridge ? "（同語言 invalidate 有效）" : ""))
                } catch {
                    check(false, "\(name) 第 \(i + 1) 次失敗：\(error)")
                }
            }
        }
        c.apple.forceBridge = false
        c.closePanel()
    }

    private static func withTimeout<T: Sendable>(_ seconds: Double,
                                                 _ op: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        let task = Task { @MainActor in try await op() }
        let timer = Task {
            try? await Task.sleep(for: .seconds(seconds))
            task.cancel()
        }
        defer { timer.cancel() }
        return try await task.value
    }

    // MARK: - 即時翻譯

    private static func testLive(_ c: TranslatorController) async {
        log("\n[即時翻譯]")
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let rect = NSRect(x: (vf.midX - 220).rounded(), y: (vf.midY - 50).rounded(), width: 440, height: 100)
        let window = PatternWindow(rect: rect)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(300))

        c.startLive(.screen(rect), excludingSelf: false)
        defer { c.closePanel() }

        // 1. 開始後第一句
        let t0 = CACurrentMediaTime()
        let first = await waitFor(seconds: 5) { !c.vm.translated.isEmpty && c.vm.original.contains("プロデューサー") }
        log("  第一句：\(Int((CACurrentMediaTime() - t0) * 1000))ms → \(c.vm.translated)（\(c.vm.status)）")
        check(first, "開始即時翻譯後顯示第一句譯文")

        // 2. 畫面不變：不應重複翻譯
        let countBefore = c.liveTranslationCount
        try? await Task.sleep(for: .seconds(1.5))
        check(c.liveTranslationCount == countBefore, "畫面不變時不會重複翻譯（1.5 秒內 \(c.liveTranslationCount - countBefore) 次）")

        // 3. 換字：量從換字到譯文更新的延遲
        for (i, next) in ["今日もよろしくお願いします。", "冒険の準備はできましたか？"].enumerated() {
            let before = c.vm.translated
            let t = CACurrentMediaTime()
            window.setText(next)
            let changed = await waitFor(seconds: 5) {
                c.vm.translated != before && LiveText.isSame(c.vm.original, next)
            }
            let latency = Int((CACurrentMediaTime() - t) * 1000)
            log("  換字 \(i + 1)：\(latency)ms → \(c.vm.original) ⇒ \(c.vm.translated)（\(c.vm.status)）")
            check(changed, "換字 \(i + 1) 後自動更新譯文")
            check(latency < 1500, "換字 \(i + 1) 端對端延遲 < 1.5 秒")
        }

        // 4. 沒下載的語言：不能自動跳窗，要出現下載按鈕
        let fr = Locale.Language(identifier: "fr")
        let target = await TranslationLanguages.target()
        if let frSrc = await TranslationLanguages.normalize(fr),
           await TranslationLanguages.status(frSrc, target) != .installed {
            window.setText("Bonjour, voulez-vous continuer la partie ?")
            let offered = await waitFor(seconds: 5) { c.vm.downloadOffer != nil }
            try? await Task.sleep(for: .milliseconds(500))
            let popups = NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) }
            log("  法文（未下載）：offer=\(c.vm.downloadOffer?.title ?? "nil")，狀態：\(c.vm.status)")
            check(offered, "未下載的語言顯示「下載」按鈕")
            check(popups.isEmpty, "未下載的語言不會自動跳出視窗（目前可見的一般視窗 \(popups.count) 個）")
        } else {
            log("  法文 → 繁中 已下載，略過「未下載語言」測試")
        }

        // 5. 停止
        c.toggleLive()
        check(!c.isLive && !c.vm.isLive, "⌥⇧L 可以停止即時翻譯")
    }

    private static func waitFor(seconds: Double, _ cond: () -> Bool) async -> Bool {
        let deadline = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < deadline {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return cond()
    }

    // MARK: - 鎖定視窗擷取

    private static func testWindowCapture() async {
        log("\n[鎖定視窗擷取]")
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let rect = NSRect(x: (vf.midX - 220).rounded(), y: (vf.midY - 50).rounded(), width: 440, height: 100)
        let window = PatternWindow(rect: rect)
        window.level = .normal          // 一般視窗（layer 0）才會被鎖定
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))

        // 1. 找出框選範圍底下的視窗
        let target = WindowLocator.target(for: rect, includeOwnWindows: true)
        let locked = target.window
        log("  鎖定：\(locked.map { "id=\($0.id) \($0.appName) relative=\($0.relative)" } ?? "nil")")
        check(locked?.id == CGWindowID(window.windowNumber), "找到框選範圍底下的視窗")
        guard locked != nil else { return }

        // 2. 用不透明的藍色視窗蓋住中間的文字
        let cover = NSPanel(contentRect: rect.insetBy(dx: 40, dy: 15), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        cover.level = .statusBar
        cover.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
        cover.isOpaque = true
        cover.ignoresMouseEvents = true
        cover.orderFrontRegardless()
        defer { cover.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))

        do {
            let screenShot = try await ScreenCapture.capture(rect: rect, excludingSelf: false)
            check(bluePixelRatio(screenShot) > 0.3, "拍螢幕時文字確實被藍色視窗蓋住（藍色 \(Int(bluePixelRatio(screenShot) * 100))%）")

            let t = CACurrentMediaTime()
            let img = try await ScreenCapture.capture(target)
            log("  鎖定視窗擷取 \(Int((CACurrentMediaTime() - t) * 1000))ms，影像 \(img.width)×\(img.height)")
            saveImage(img, name: "window-capture.png")
            let blue = bluePixelRatio(img)
            check(blue < 0.01, "鎖定視窗擷取不受上面的視窗影響（藍色 \(Int(blue * 100))%）")
            let text = try await OCR.recognize(img, source: .auto)
            log("  OCR：\(text)")
            check(text.filter { !$0.isWhitespace }.contains(sampleText), "被蓋住時仍能辨識出文字")
            if let box = redBoundingBox(img) {
                let scale = screen.backingScaleFactor
                let off = [CGFloat(box.minX), CGFloat(box.minY),
                           CGFloat(img.width - 1 - box.maxX), CGFloat(img.height - 1 - box.maxY)].map { $0 / scale }
                log(String(format: "  紅框距離邊緣（pt）：左 %.1f 上 %.1f 右 %.1f 下 %.1f", off[0], off[1], off[2], off[3]))
                check(off.allSatisfy { $0 <= 1.01 }, "鎖定視窗的座標無偏移（紅框貼齊影像邊緣）")
            } else {
                check(false, "鎖定視窗擷取找不到紅框")
            }

            // 3. 視窗移動：框選範圍跟著走
            window.setFrameOrigin(NSPoint(x: rect.minX + 60, y: rect.minY - 40))
            try? await Task.sleep(for: .milliseconds(300))
            let moved = target.currentRect
            log("  視窗移動後框選範圍：\(rect) → \(moved)")
            check(abs(moved.minX - (rect.minX + 60)) < 1 && abs(moved.minY - (rect.minY - 40)) < 1,
                  "視窗移動後框選範圍跟著移動")
            let img2 = try await ScreenCapture.capture(target)
            let text2 = try await OCR.recognize(img2, source: .auto)
            check(text2.filter { !$0.isWhitespace }.contains(sampleText), "視窗移動後仍擷取到同一塊內容")
        } catch {
            check(false, "鎖定視窗擷取失敗：\(error.localizedDescription)")
        }

        // 4. 視窗關閉
        window.orderOut(nil)
        try? await Task.sleep(for: .milliseconds(300))
        do {
            _ = try await ScreenCapture.capture(target)
            check(false, "視窗關閉後應該回報錯誤")
        } catch {
            check(error is CaptureError, "視窗關閉後回報：\(error.localizedDescription)")
        }
    }

    private static func bluePixelRatio(_ image: CGImage) -> Double {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var n = 0
        for i in stride(from: 0, to: data.count, by: 4) where data[i] < 80 && data[i + 1] < 80 && data[i + 2] > 180 {
            n += 1
        }
        return Double(n) / Double(w * h)
    }

    // MARK: - 聽譯模式

    private static var player: AVAudioPlayer?

    private static func testListening(_ l: ListeningController) async {
        log("\n[聽譯模式]")
        guard #available(macOS 26.0, *) else { log("  需要 macOS 26，略過"); return }

        // 用系統日文語音合成一段有停頓的對話（模擬廣播劇）
        let dir = FileManager.default.temporaryDirectory.appending(path: "kanpe-selftest")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "drama.aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Kyoko", "-o", url.path,
                         "プロデューサーさん、おはようございます。[[slnc 1500]] 今日のレッスンは何時からですか？ [[slnc 1500]] 私、ちょっと緊張しています。"]
        do { try say.run() } catch { check(false, "無法執行 say：\(error)"); return }
        say.waitUntilExit()
        guard say.terminationStatus == 0, let p = try? AVAudioPlayer(contentsOf: url) else {
            check(false, "合成測試語音失敗"); return
        }
        player = p
        log(String(format: "  測試語音 %.1f 秒（Kyoko，三句，中間停頓 1.5 秒）", p.duration))

        // 只聽 Kanpe 自己的聲音（測試「指定 App」的音訊過濾器）
        let me = AudioSource.app(bundleID: Bundle.main.bundleIdentifier ?? "com.yui1227.Kanpe", name: "Kanpe（測試）")
        l.start(source: me, includeSelf: true)
        let ready = await waitFor(seconds: 8) { l.vm.status.hasPrefix("聆聽中") || l.vm.isError || l.vm.modelOffer != nil }
        log("  狀態：\(l.vm.status)\(l.vm.modelOffer.map { "（需要下載 \($0) 語音模型）" } ?? "")")
        guard ready, l.isListening else {
            check(false, "聽譯沒有開始：\(l.vm.status)")
            l.close(); return
        }
        check(true, "開始擷取 App 聲音並啟動語音辨識")

        p.play()
        let playStart = CACurrentMediaTime()
        // 播放中每 50ms 記下暫定譯文（邊講邊翻）的變化
        var previews: [(at: Double, text: String)] = []
        while CACurrentMediaTime() - playStart < p.duration {
            let t = l.vm.pendingTranslation
            if !t.isEmpty, t != previews.last?.text { previews.append((CACurrentMediaTime() - playStart, t)) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let playEnd = CACurrentMediaTime()
        for pv in previews.prefix(12) { log(String(format: "  暫定 +%.1fs  %@", pv.at, pv.text)) }

        // 播完後等最後一句翻好
        let expected = ["おはようございます", "レッスン", "緊張"]
        let done = await waitFor(seconds: 8) {
            let originals = l.vm.lines.map(\.original).joined()
            return expected.allSatisfy { originals.contains($0) } && l.vm.lines.allSatisfy { $0.translated != nil }
        }
        let tail = Int((CACurrentMediaTime() - playEnd) * 1000)
        for line in l.vm.lines {
            log(String(format: "  +%.1fs  %@ ⇒ %@", line.createdAt - playStart, line.original, line.translated ?? "（未翻譯）"))
        }
        let lat = l.translationLatencies
        if !lat.isEmpty {
            log("  成句 → 譯文：平均 \(Int(lat.reduce(0, +) / Double(lat.count)))ms，最慢 \(Int(lat.max() ?? 0))ms")
        }
        log("  播放結束 → 最後一句譯文：\(tail)ms")
        check(done, "三句台詞都辨識並翻譯出來")
        check(l.vm.lines.count >= 3, "依停頓與句尾標點斷成至少三句（實際 \(l.vm.lines.count) 句）")
        check(!l.vm.lines.contains { $0.failed }, "沒有翻譯失敗的句子")
        check(tail < 3000, "最後一句在播放結束後 3 秒內翻好")
        if AppSettings.shared.livePreview {
            check(!previews.isEmpty, "邊講邊翻：播放中就顯示暫定譯文（\(previews.count) 次）")
            // 每一句的暫定譯文比正式成句早多少
            let lines = l.vm.lines
            for (i, line) in lines.enumerated() {
                let lineAt = line.createdAt - playStart
                let prevAt = i > 0 ? lines[i - 1].createdAt - playStart : 0
                if let first = previews.first(where: { $0.at > prevAt && $0.at <= lineAt }) {
                    log(String(format: "  「%@…」暫定譯文比成句早 %.1f 秒", String(line.original.prefix(6)), lineAt - first.at))
                }
            }
        }

        try? await Task.sleep(for: .milliseconds(300))
        await savePanelImage(l.panel, name: "subtitle.png")
        l.close()
        check(!l.isListening, "可以停止聽譯")
        player = nil
    }

    // MARK: - 結果視窗錨點

    private static func testAnchor(_ c: TranslatorController) async {
        log("\n[結果視窗錨點]")
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let long = Array(repeating: "這是一段很長的譯文，用來測試視窗依內容長高時錨點是否維持。", count: 8).joined()

        // 框選範圍在上半部 → 面板放下方，固定頂端
        let upper = NSRect(x: vf.minX + 100, y: vf.maxY - 250, width: 400, height: 100)
        // 框選範圍貼近底部 → 面板放上方，固定底端
        let lower = NSRect(x: vf.minX + 100, y: vf.minY + 20, width: 400, height: 100)

        for (name, rect, top) in [("下方（固定頂端）", upper, true), ("上方（固定底端）", lower, false)] {
            c.vm.begin(width: 420)
            c.vm.status = "辨識中…"
            c.panel.show(near: rect, width: 420)
            try? await Task.sleep(for: .milliseconds(300))
            let h1 = c.panel.frame.height
            c.vm.original = SelfTest.sampleText
            c.vm.translated = long
            c.vm.finish("測試")
            try? await Task.sleep(for: .milliseconds(500))
            let f = c.panel.frame
            log("  \(name)：anchor=\(c.panel.anchorDescription) 高度 \(h1) → \(f.height)，frame=\(f)")
            check(f.height > h1, "\(name) 內容變多時視窗有長高")
            if top {
                check(abs(f.maxY - (rect.minY - 8)) < 0.5, "\(name) 頂端維持在框選範圍下方 8pt")
            } else {
                check(abs(f.minY - (rect.maxY + 8)) < 0.5, "\(name) 底端維持在框選範圍上方 8pt")
            }
            check(vf.contains(f.insetBy(dx: 1, dy: 1)), "\(name) 沒有超出螢幕可視範圍")
        }
        c.closePanel()
    }

    // MARK: - 拖曳調寬度

    private static func testResize(_ c: TranslatorController) async {
        log("\n[拖曳調整寬度]")
        guard let screen = NSScreen.main else { return }
        let saved = AppSettings.shared.panelWidth
        defer { AppSettings.shared.panelWidth = saved }
        AppSettings.shared.panelWidth = nil

        let vf = screen.visibleFrame
        let rect = NSRect(x: vf.minX + 300, y: vf.maxY - 250, width: 400, height: 100)
        let p = c.panel
        c.vm.begin(width: 420)
        c.vm.original = sampleText
        c.vm.translated = "你好，製作人！今天也請多多關照。這是一段用來測試拖曳調整寬度的譯文。"
        c.vm.finish("測試")
        p.show(near: rect, width: 420)
        try? await Task.sleep(for: .milliseconds(400))
        let f0 = p.frame
        await savePanelImage(p, name: "panel.png")

        func drag(atWindowX wx: CGFloat, by dx: CGFloat, clicks: Int = 1) async {
            let y = p.frame.height / 2
            let startScreen = p.frame.minX + wx
            func send(_ type: NSEvent.EventType, screenX: CGFloat) {
                guard let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: screenX - p.frame.minX, y: y),
                                                 modifierFlags: [], timestamp: 0, windowNumber: p.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)
                else { return }
                p.sendEvent(e)
            }
            send(.leftMouseDown, screenX: startScreen)
            if dx != 0 {
                for step in 1...5 {
                    send(.leftMouseDragged, screenX: startScreen + dx * CGFloat(step) / 5)
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }
            send(.leftMouseUp, screenX: startScreen + dx)
            try? await Task.sleep(for: .milliseconds(400))
        }

        // 拖右邊 +100
        await drag(atWindowX: f0.width - 2, by: 100)
        let f1 = p.frame
        log("  拖右邊 +100：\(f0) → \(f1)")
        check(abs(f1.width - (f0.width + 100)) <= 1, "拖右邊：寬度 +100")
        check(abs(f1.minX - f0.minX) <= 0.5, "拖右邊：左邊不動")
        check(abs(f1.maxY - f0.maxY) <= 0.5, "拖右邊：頂端錨點維持")
        check(f1.height < f0.height || f0.height == f1.height, "變寬後高度不增加（文字換行變少）")

        // 拖左邊 -60（往左拉，變寬）
        await drag(atWindowX: 2, by: -60)
        let f2 = p.frame
        log("  拖左邊 -60：\(f1) → \(f2)")
        check(abs(f2.width - (f1.width + 60)) <= 1, "拖左邊：寬度 +60")
        check(abs(f2.maxX - f1.maxX) <= 0.5, "拖左邊：右邊不動")
        check(AppSettings.shared.panelWidth == f2.width, "調整後的寬度有記住（\(AppSettings.shared.panelWidth.map { "\($0)" } ?? "nil")）")

        // 拖中間：應該是移動視窗，不是調寬度
        await drag(atWindowX: f2.width / 2, by: 0)
        check(abs(p.frame.width - f2.width) <= 0.5, "點視窗中間不會改變寬度")

        // 雙擊邊緣：恢復自動寬度
        c.vm.panelWidth = f2.width
        await drag(atWindowX: p.frame.width - 2, by: 0, clicks: 2)
        log("  雙擊後寬度：\(p.frame.width)，記住的寬度：\(AppSettings.shared.panelWidth.map { "\($0)" } ?? "nil")")
        check(AppSettings.shared.panelWidth == nil, "雙擊邊緣清除記住的寬度")
        c.closePanel()
    }

    private static func logURL(_ name: String) -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Kanpe")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: name)
    }

    private static func saveImage(_ img: CGImage, name: String) {
        let url = logURL(name)
        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url)
    }

    /// 把結果視窗擷取成 PNG（~/Library/Logs/Kanpe/），方便檢查版面
    private static func savePanelImage(_ p: NSWindow, name: String) async {
        guard CGPreflightScreenCaptureAccess(),
              let img = try? await ScreenCapture.capture(rect: p.frame.insetBy(dx: -12, dy: -12), excludingSelf: false)
        else { return }
        let url = logURL(name)
        let rep = NSBitmapImageRep(cgImage: img)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        log("  已存結果視窗截圖：\(url.path)")
    }

    // MARK: - 框選焦點

    private static func testFocus() async {
        log("\n[框選焦點]")
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        else { log("  找不到 Finder，略過"); return }
        NSApp.yieldActivation(to: finder)
        finder.activate()
        try? await Task.sleep(for: .milliseconds(800))
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        log("  框選前前景 App：\(front)，NSApp.isActive=\(NSApp.isActive)")
        guard front == "com.apple.finder" else {
            log("  ⚠️ 無法把 Finder 切到前景，略過"); return
        }

        let overlay = SelectionOverlay()
        var result: NSRect?
        var done = false
        overlay.begin { r in result = r; done = true }
        try? await Task.sleep(for: .milliseconds(300))
        let key = overlay.windowsForTesting.first { $0.isKeyWindow }
        check(key != nil, "遮罩視窗成為 key window（可以接收 Esc）")
        log("  框選中 NSApp.isActive=\(NSApp.isActive)，key window 所屬 App 是否為前景：\(NSRunningApplication.current.isActive)")
        check(!NSRunningApplication.current.isActive, "框選時本 App 沒有被啟用（遊戲不會失焦）")
        check(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder", "框選時前景 App 仍是 Finder")

        if let w = key ?? overlay.windowsForTesting.first {
            let p1 = NSPoint(x: 100, y: 100), p2 = NSPoint(x: 300, y: 180)
            for (type, p) in [(NSEvent.EventType.leftMouseDown, p1), (.leftMouseDragged, p2), (.leftMouseUp, p2)] {
                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                                              windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                              clickCount: 1, pressure: 1) {
                    w.sendEvent(e)
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
            let expected = w.convertToScreen(NSRect(x: 100, y: 100, width: 200, height: 80))
            check(done && result == expected, "模擬拖曳得到正確的全域座標 \(result.map { "\($0)" } ?? "nil")")
        }
        check(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder", "框選結束後前景 App 仍是 Finder")

        // Esc 取消
        done = false
        overlay.begin { r in result = r; done = true }
        try? await Task.sleep(for: .milliseconds(200))
        if let w = overlay.windowsForTesting.first(where: { $0.isKeyWindow }),
           let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: w.windowNumber, context: nil, characters: "\u{1b}",
                                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
            w.sendEvent(e)
        }
        try? await Task.sleep(for: .milliseconds(200))
        check(done && result == nil && !overlay.isActive, "Esc 可以取消框選")
    }

    // MARK: - 輸出

    private static func write() {
        let url = logURL("selftest.log")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

/// 測試圖案：4pt 紅框 + 白底 + 黑色日文
private final class PatternWindow: NSPanel {
    init(rect: NSRect) {
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = true
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = PatternView(frame: NSRect(origin: .zero, size: rect.size))
        setFrame(rect, display: true)
    }

    func setText(_ text: String) {
        (contentView as? PatternView)?.text = text
    }
}

private final class PatternView: NSView {
    var text = SelfTest.sampleText { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill()
        bounds.fill()
        NSColor.white.setFill()
        bounds.insetBy(dx: 4, dy: 4).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28, weight: .medium),
            .foregroundColor: NSColor.black,
        ]
        let s = text as NSString
        let size = s.size(withAttributes: attrs)
        s.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
               withAttributes: attrs)
    }
}
