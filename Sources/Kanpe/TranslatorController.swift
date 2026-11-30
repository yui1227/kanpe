import AppKit
import QuartzCore

/// 整條流程：框選 → 擷取 → OCR → 翻譯 → 顯示
@MainActor
final class TranslatorController {
    let vm = TranslationViewModel()
    private(set) lazy var apple = AppleTranslator(bridge: vm)
    private(set) lazy var panel: ResultPanel = {
        let p = ResultPanel(rootView: ResultView(vm: vm,
                                                 onClose: { [weak self] in self?.closePanel() },
                                                 onToggleLive: { [weak self] in self?.toggleLive() },
                                                 onDownload: { [weak self] in self?.downloadOffered() }))
        p.onHide = { [weak self] in self?.stopLive() }
        p.onWidthChange = { [weak self] width, final in
            self?.vm.panelWidth = width
            if final { AppSettings.shared.panelWidth = width }
        }
        p.onWidthReset = { [weak self] in
            guard let self else { return }
            AppSettings.shared.panelWidth = nil
            if let t = self.liveTarget ?? self.lastTarget { self.vm.panelWidth = self.panelWidth(for: t.rect) }
        }
        return p
    }()
    private let overlay = SelectionOverlay()
    private let cache = TranslationCache()
    private var lastTarget: CaptureTarget?
    private var task: Task<Void, Never>?

    // 即時翻譯
    private var live: LiveCapture?
    private var liveTarget: CaptureTarget?
    private var liveOCRBusy = false
    private var livePending: CGImage?
    private var liveLastText = ""
    private var liveTranslateTask: Task<Void, Never>?
    /// 即時模式實際送去翻譯的次數（自我測試用）
    private(set) var liveTranslationCount = 0

    var hasLastRegion: Bool { lastTarget != nil }
    var isLive: Bool { live != nil }

    // MARK: - 入口

    /// 框選。live 為 nil 時依設定決定框選後要不要持續即時翻譯。
    func startSelection(live forceLive: Bool? = nil) {
        guard !overlay.isActive else { return }
        guard ensureScreenPermission() else { return }
        overlay.begin { [weak self] rect in
            guard let self, let rect else { return }
            // 鎖定框選範圍底下的視窗：之後被其他視窗蓋住也能擷取
            let target = AppSettings.shared.captureWindow ? WindowLocator.target(for: rect) : .screen(rect)
            self.lastTarget = target
            if forceLive ?? AppSettings.shared.liveAfterSelect {
                self.startLive(target)
            } else {
                self.run(target)
            }
        }
    }

    /// ⌥⇧R：即時模式中是強制重新辨識；否則翻譯上次區域一次
    func translateLastRegion() {
        if let live {
            liveLastText = ""
            live.refresh()
        } else if let t = lastTarget {
            run(t)
        } else {
            startSelection()
        }
    }

    /// ⌥⇧L：開關上次區域的即時翻譯
    func toggleLive() {
        if isLive {
            stopLive()
            vm.isLive = false
            vm.finish("已停止即時翻譯")
        } else if let t = lastTarget {
            guard ensureScreenPermission() else { return }
            startLive(t)
        } else {
            startSelection(live: true)
        }
    }

    func closePanel() {
        task?.cancel()
        stopLive()
        panel.orderOut(nil)
    }

    func prewarm() {
        Task.detached(priority: .utility) { OCR.prewarm() }
        Task { await prewarmApple() }
        if CGPreflightScreenCaptureAccess() {
            Task { await ScreenCapture.prewarm() }
        }
        prewarmLLMIfNeeded()
    }

    /// 第一次翻譯要載入模型（約 0.4 秒），語言已下載的話啟動時先翻一句
    private func prewarmApple() async {
        let target = await TranslationLanguages.target()
        guard AppSettings.shared.engine != .llm else { return }
        let source = AppSettings.shared.source.localeLanguage ?? Locale.Language(identifier: "ja")
        guard let src = await TranslationLanguages.normalize(source),
              (try? await TranslationLanguages.checkPair(src, target)) == true else { return }
        _ = try? await apple.translate("こんにちは", source: src, target: target)
    }

    func prewarmLLMIfNeeded() {
        guard AppSettings.shared.engine != .apple else { return }
        let cfg = AppSettings.shared.llmConfig
        Task.detached(priority: .utility) { try? await LLMTranslator.prewarm(cfg) }
    }

    // MARK: - 流程

    private func run(_ target: CaptureTarget) {
        task?.cancel()
        stopLive()
        let width = panelWidth(for: target.rect)
        task = Task { [weak self] in
            await self?.pipeline(target, width: width)
        }
    }

    /// 使用者調整過就用調整過的寬度，否則依框選範圍自動決定
    private func panelWidth(for rect: NSRect) -> CGFloat {
        AppSettings.shared.panelWidth ?? max(340, min(rect.width + 32, 640))
    }

    private func pipeline(_ target: CaptureTarget, width: CGFloat) async {
        var timing: [String] = []
        // 視窗移動過的話，結果視窗跟著框選範圍目前的位置
        let rect = target.currentRect
        do {
            // 1. 擷取（先擷取再顯示面板，避免把面板拍進去）
            var t = CACurrentMediaTime()
            let image = try await ScreenCapture.capture(target)
            timing.append("擷取 \(ms(t))ms")
            try Task.checkCancellation()

            vm.begin(width: width)
            vm.lockedApp = target.window?.appName
            vm.status = "辨識中…"
            panel.show(near: rect, width: width)

            // 2. OCR
            t = CACurrentMediaTime()
            let text = try await OCR.recognize(image, source: AppSettings.shared.source)
            timing.append("OCR \(ms(t))ms")
            try Task.checkCancellation()

            guard !text.isEmpty else {
                vm.finish("沒有辨識到文字 · " + timing.joined(separator: " · "))
                return
            }
            // 3. 翻譯
            await translateAndShow(text, timing: timing)
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            vm.fail(error.localizedDescription)
            if !panel.isVisible { panel.show(near: rect, width: width) }
        }
    }

    /// 翻譯並更新結果視窗（單次與即時模式共用）。錯誤直接顯示在視窗上，取消時安靜結束。
    private func translateAndShow(_ text: String, timing: [String]) async {
        var timing = timing
        func summary() -> String { timing.joined(separator: " · ") }
        let settings = AppSettings.shared
        vm.original = text
        vm.downloadOffer = nil

        let source = settings.source.localeLanguage ?? LanguageDetect.detect(text)
        if LanguageDetect.isTraditionalChinese(source) {
            vm.translated = text
            vm.finish("原文已是繁體中文 · " + summary())
            return
        }

        do {
            var t = CACurrentMediaTime()
            switch settings.engine {
            case .apple:
                if !vm.isLive { vm.status = "翻譯中…" }
                vm.translated = try await appleTranslate(text, source: source)
                timing.append("Apple \(ms(t))ms")

            case .llm:
                vm.status = "LLM 翻譯中…"
                vm.translated = try await llmTranslate(text, streamToUI: true)
                timing.append("LLM \(ms(t))ms")

            case .hybrid:
                do {
                    vm.translated = try await appleTranslate(text, source: source)
                    timing.append("Apple \(ms(t))ms")
                } catch TranslatorError.needsDownload {
                    timing.append("Apple 未下載語言")
                } catch {
                    if Task.isCancelled { return }
                    timing.append("Apple 失敗")
                }
                vm.status = "LLM 精修中… · " + summary()
                t = CACurrentMediaTime()
                do {
                    // Apple 有結果時先不要串流蓋掉，LLM 完成後一次替換
                    let refined = try await llmTranslate(text, streamToUI: vm.translated.isEmpty)
                    vm.translated = refined
                    timing.append("LLM \(ms(t))ms")
                } catch {
                    if Task.isCancelled || error is CancellationError { return }
                    if vm.translated.isEmpty { throw error }
                    vm.fail("LLM 失敗：\(error.localizedDescription) · " + summary())
                    return
                }
            }
            try Task.checkCancellation()
            vm.finish(summary())
        } catch TranslatorError.needsDownload(let src, let target) {
            // 不自動跳窗：顯示原文，讓使用者自己決定要不要下載
            vm.translated = ""
            vm.downloadOffer = .init(source: src, target: target, text: text)
            vm.finish(summary())
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            vm.fail(error.localizedDescription)
        }
    }

    /// 結果視窗上按了「下載」
    func downloadOffered() {
        guard let offer = vm.downloadOffer else { return }
        vm.downloadOffer = nil
        vm.status = "請在跳出的視窗確認下載 \(offer.title)…"
        Task {
            guard await apple.download(source: offer.source, target: offer.target) else {
                vm.fail("沒有完成下載（也可以到 系統設定 › 一般 › 語言與地區 › 翻譯語言 下載）")
                return
            }
            _ = try? await TranslationLanguages.checkPair(offer.source, offer.target)
            // 畫面還是同一句才補翻（即時模式下可能已經換句）
            guard vm.original == offer.text else { return }
            await translateAndShow(offer.text, timing: vm.isLive ? ["即時"] : [])
        }
    }

    // MARK: - 即時翻譯

    /// - Parameter excludingSelf: 自我測試時設為 false（測試圖案是本 App 的視窗）
    func startLive(_ target: CaptureTarget, excludingSelf: Bool = true) {
        task?.cancel()
        stopLive()
        lastTarget = target
        liveTarget = target
        liveLastText = ""

        let rect = target.currentRect
        let width = panelWidth(for: target.rect)
        vm.begin(width: width)
        vm.lockedApp = target.window?.appName
        vm.isLive = true
        vm.isWorking = false
        vm.status = "即時翻譯：等待文字…"
        panel.show(near: rect, width: width)

        let capture = LiveCapture(
            onFrame: { [weak self] image in
                Task { @MainActor in self?.handleLiveFrame(image) }
            },
            onError: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.isLive else { return }
                    self.stopLive()
                    self.vm.fail("即時擷取中斷：\(error.localizedDescription)")
                }
            })
        live = capture
        Task {
            do {
                try await capture.start(target: target, excludingSelf: excludingSelf)
            } catch {
                guard live === capture else { return }
                stopLive()
                vm.fail("無法開始即時擷取：\(error.localizedDescription)")
            }
        }
    }

    func stopLive() {
        guard let capture = live else { return }
        live = nil
        liveTarget = nil
        capture.stop()
        liveTranslateTask?.cancel()
        liveTranslateTask = nil
        livePending = nil
        vm.isLive = false
    }

    /// OCR 一次只跑一個；跑的時候進來的新畫面只保留最新一張
    private func handleLiveFrame(_ image: CGImage) {
        guard isLive else { return }
        if liveOCRBusy {
            livePending = image
            return
        }
        liveOCRBusy = true
        Task {
            await processLiveFrame(image)
            liveOCRBusy = false
            if let next = livePending {
                livePending = nil
                handleLiveFrame(next)
            }
        }
    }

    private func processLiveFrame(_ image: CGImage) async {
        let t = CACurrentMediaTime()
        guard let text = try? await OCR.recognize(image, source: AppSettings.shared.source), isLive else { return }
        let ocrMs = ms(t)

        if text.isEmpty {
            // 對話框消失：保留上一句譯文，等下一句
            liveLastText = ""
            if !vm.translated.isEmpty { vm.status = "即時翻譯：等待新文字…" }
            return
        }
        guard !LiveText.isSame(text, liveLastText) else { return }
        liveLastText = text
        liveTranslationCount += 1

        // 新的一句：取消還沒翻完的上一句（LLM 可能比較慢）
        liveTranslateTask?.cancel()
        liveTranslateTask = Task { [weak self] in
            await self?.translateAndShow(text, timing: ["即時", "OCR \(ocrMs)ms"])
        }
    }

    /// - Parameter useCache: 暫定譯文（邊講邊翻）不寫進快取，免得一直變動的半句話把快取洗掉
    func appleTranslate(_ text: String, source: Locale.Language, useCache: Bool = true) async throws -> String {
        let key = "apple|" + text
        if let hit = cache.get(key) { return hit }

        guard let src = await TranslationLanguages.normalize(source) else {
            throw TranslatorError.unsupportedLanguage(LanguageDetect.displayName(source))
        }
        let target = await TranslationLanguages.target()
        if try await !TranslationLanguages.checkPair(src, target) {
            throw TranslatorError.needsDownload(src, target)
        }

        let result: String
        do {
            result = try await apple.translate(text, source: src, target: target)
        } catch where AppleTranslator.isNotInstalled(error) {
            // 語言被刪除了
            throw TranslatorError.needsDownload(src, target)
        }
        if useCache { cache.set(key, result) }
        return result
    }

    /// 字幕（聽譯模式）用：依目前的引擎翻譯一句。
    /// 兩段式時先回報 Apple 譯文，LLM 完成後再回報一次。原文已是繁中時直接回傳原文。
    func translateLine(_ text: String, source: Locale.Language,
                       update: @MainActor (String) -> Void) async throws {
        if LanguageDetect.isTraditionalChinese(source) {
            update(text)
            return
        }
        switch AppSettings.shared.engine {
        case .apple:
            update(try await appleTranslate(text, source: source))
        case .llm:
            update(try await llmTranslate(text, streamToUI: false, fromSpeech: true))
        case .hybrid:
            var gotApple = false
            if let a = try? await appleTranslate(text, source: source) {
                update(a)
                gotApple = true
            }
            do {
                update(try await llmTranslate(text, streamToUI: false, fromSpeech: true))
            } catch {
                if !gotApple { throw error }
            }
        }
    }

    /// 語音辨識結果送給 LLM 時加在系統提示詞後面
    static let speechPromptNote = """

    補充：這次的文字不是 OCR，而是廣播劇或動畫對白的語音辨識結果，常有同音字、聽錯的字、漏字或斷句錯誤。\
    請先依上下文推斷原本的台詞，再翻譯成自然的台灣繁體中文；只輸出譯文。
    """

    /// - Parameter fromSpeech: 文字來自語音辨識（聽譯模式），提示模型修正同音字等錯誤
    func llmTranslate(_ text: String, streamToUI: Bool, fromSpeech: Bool = false) async throws -> String {
        var cfg = AppSettings.shared.llmConfig
        if fromSpeech { cfg.systemPrompt += Self.speechPromptNote }
        let key = "llm|" + cfg.cacheKey + "|" + text
        if let hit = cache.get(key) { return hit }

        let vm = self.vm
        let result = try await LLMTranslator.translate(text: text, config: cfg) { partial in
            if streamToUI { vm.translated = partial }
        }
        cache.set(key, result)
        return result
    }

    private func ms(_ start: CFTimeInterval) -> Int {
        Int(((CACurrentMediaTime() - start) * 1000).rounded())
    }

    // MARK: - 權限

    private func ensureScreenPermission() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        CGRequestScreenCaptureAccess()

        let alert = NSAlert()
        alert.messageText = "需要「螢幕錄製」權限"
        alert.informativeText = "請到 系統設定 › 隱私權與安全性 › 螢幕與系統錄音，允許 Kanpe，然後重新開啟 App。"
        alert.addButton(withTitle: "打開系統設定")
        alert.addButton(withTitle: "取消")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        return false
    }
}
