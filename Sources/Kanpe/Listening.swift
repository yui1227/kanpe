import AppKit
import QuartzCore
import SwiftUI

// MARK: - 字幕資料

struct SubtitleLine: Identifiable, Equatable {
    let id = UUID()
    let original: String
    var translated: String?
    var failed = false
    let createdAt = CACurrentMediaTime()
}

@MainActor
final class SubtitleViewModel: ObservableObject {
    @Published var lines: [SubtitleLine] = []
    /// 正在辨識、還沒成句的文字
    @Published var pending = ""
    /// pending 的暫定譯文（邊講邊翻）
    @Published var pendingTranslation = ""
    @Published var status = ""
    @Published var isError = false
    @Published var isListening = false
    @Published var sourceTitle = ""
    @Published var width: CGFloat = 720
    @Published var level: Float = 0
    /// 語音辨識模型還沒下載時顯示「下載」按鈕
    @Published var modelOffer: String?

    static let historyLimit = 50

    func reset() {
        lines = []
        pending = ""
        pendingTranslation = ""
        status = ""
        isError = false
        modelOffer = nil
    }

    func append(_ text: String) -> UUID {
        let line = SubtitleLine(original: text)
        lines.append(line)
        if lines.count > Self.historyLimit { lines.removeFirst(lines.count - Self.historyLimit) }
        return line.id
    }

    func update(_ id: UUID, translated: String? = nil, failed: Bool = false) {
        guard let i = lines.firstIndex(where: { $0.id == id }) else { return }
        if let translated { lines[i].translated = translated }
        lines[i].failed = failed
    }

    func fail(_ message: String) {
        status = message
        isError = true
    }
}

// MARK: - 字幕條

struct SubtitleView: View {
    @ObservedObject var vm: SubtitleViewModel
    var onToggle: () -> Void
    var onClear: () -> Void
    var onClose: () -> Void
    var onDownloadModel: () -> Void

    @AppStorage(Keys.fontSize) private var fontSize = Defaults.fontSize
    @AppStorage(Keys.showOriginal) private var showOriginal = true
    @AppStorage(Keys.centerTranslation) private var center = true
    @AppStorage(Keys.subtitleLines) private var visibleLines = 3

    private var alignment: HorizontalAlignment { center ? .center : .leading }
    private var textAlignment: TextAlignment { center ? .center : .leading }

    var body: some View {
        VStack(alignment: alignment, spacing: 10) {
            let shown = Array(vm.lines.suffix(max(1, visibleLines)))
            ForEach(shown) { line in
                VStack(alignment: alignment, spacing: 2) {
                    if showOriginal {
                        Text(line.original)
                            .font(.system(size: fontSize * 0.8))
                            .foregroundStyle(.secondary)
                    }
                    Text(line.translated ?? "…")
                        .font(.system(size: fontSize))
                        .foregroundStyle(line.failed ? Color.red : Color.primary)
                }
                .multilineTextAlignment(textAlignment)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: center ? .center : .leading)
                .opacity(line.id == shown.last?.id ? 1 : 0.55)
                .textSelection(.enabled)
            }

            if !vm.pending.isEmpty {
                VStack(alignment: alignment, spacing: 2) {
                    if showOriginal || vm.pendingTranslation.isEmpty {
                        Text(vm.pending + "…")
                            .font(.system(size: fontSize * 0.8))
                            .foregroundStyle(.tertiary)
                    }
                    if !vm.pendingTranslation.isEmpty {
                        Text(vm.pendingTranslation + "…")
                            .font(.system(size: fontSize))
                            .foregroundStyle(.secondary)
                    }
                }
                .italic()
                .multilineTextAlignment(textAlignment)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: center ? .center : .leading)
            } else if vm.lines.isEmpty && vm.isListening && vm.modelOffer == nil {
                Text("等待聲音…")
                    .font(.system(size: fontSize * 0.8))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: center ? .center : .leading)
            }

            if let offer = vm.modelOffer {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                    Text("尚未下載\(offer)的語音辨識模型").font(.callout)
                    Spacer(minLength: 4)
                    Button("下載", action: onDownloadModel).controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: vm.isListening ? "waveform" : "waveform.slash")
                    .foregroundStyle(vm.isListening ? Color.accentColor : Color.secondary)
                    .opacity(vm.isListening ? 0.4 + Double(min(vm.level, 1)) * 0.6 : 1)
                    .help("聲音來源")
                Text(vm.sourceTitle).font(.caption.weight(.semibold)).lineLimit(1)
                Text(vm.status)
                    .font(.caption)
                    .foregroundStyle(vm.isError ? Color.red : Color.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: onToggle) {
                    Image(systemName: vm.isListening ? "pause.circle" : "play.circle")
                }
                .help(vm.isListening ? "停止聽譯（⌥⇧A）" : "開始聽譯（⌥⇧A）")
                Button(action: onClear) { Image(systemName: "trash") }
                    .help("清除字幕")
                    .disabled(vm.lines.isEmpty)
                Button(action: onClose) { Image(systemName: "xmark") }
                    .help("關閉（Esc）")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: vm.width)
        .background(VisualEffectBackground(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12))
        )
    }
}

// MARK: - 聽譯流程

/// 聽譯模式：擷取 App 的聲音 → 串流語音辨識 → 斷句 → 翻譯 → 字幕條
@MainActor
final class ListeningController {
    let vm = SubtitleViewModel()
    private let translator: TranslatorController
    private(set) lazy var panel: ResultPanel = {
        let p = ResultPanel(rootView: SubtitleView(vm: vm,
                                                   onToggle: { [weak self] in self?.toggle() },
                                                   onClear: { [weak self] in self?.vm.lines = [] },
                                                   onClose: { [weak self] in self?.close() },
                                                   onDownloadModel: { [weak self] in self?.downloadModel() }))
        p.onHide = { [weak self] in self?.stop() }
        p.onWidthChange = { [weak self] width, final in
            self?.vm.width = width
            if final { AppSettings.shared.subtitleWidth = width }
        }
        p.onWidthReset = { [weak self] in
            AppSettings.shared.subtitleWidth = 720
            self?.vm.width = 720
        }
        return p
    }()

    private var capture: AudioCapture?
    private var pipeline: AnyObject?      // ListeningPipeline（macOS 26）
    private var levelTimer: Timer?
    private var settleTimer: Timer?
    private var startTask: Task<Void, Never>?
    private var lastSource: AudioSource?
    private var lastIncludeSelf = false

    /// 每一句從「辨識成句」到「譯文出現」的時間（自我測試用）
    private(set) var translationLatencies: [Double] = []
    /// 暫定譯文：翻譯中的工作、翻譯期間 pending 又變了、最近一次的（原文, 譯文）
    private var previewTask: Task<Void, Never>?
    private var previewDirty = false
    private var lastPreview: (source: String, translated: String)?
    /// 暫定譯文出現的次數（自我測試用）
    private(set) var previewCount = 0

    var isListening: Bool { vm.isListening }

    init(translator: TranslatorController) {
        self.translator = translator
    }

    func toggle() {
        if isListening { stop() } else { start(source: lastSource ?? AppSettings.shared.audioSource) }
    }

    func close() {
        stop()
        panel.orderOut(nil)
    }

    /// - Parameter includeSelf: 自我測試用：擷取 Kanpe 自己播放的聲音
    func start(source: AudioSource, includeSelf: Bool = false) {
        stop()
        lastSource = source
        lastIncludeSelf = includeSelf
        vm.reset()
        vm.sourceTitle = source.title
        vm.width = AppSettings.shared.subtitleWidth
        showPanel()

        guard #available(macOS 26.0, *) else {
            vm.fail(SpeechError.needsMacOS26.localizedDescription)
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            vm.fail("需要「螢幕錄製」權限才能擷取 App 的聲音（系統設定 › 隱私權與安全性 › 螢幕與系統錄音）")
            return
        }

        vm.isListening = true
        vm.status = "準備中…"
        startTask = Task { await run(source: source, includeSelf: includeSelf) }
    }

    func stop() {
        startTask?.cancel()
        startTask = nil
        levelTimer?.invalidate()
        levelTimer = nil
        settleTimer?.invalidate()
        settleTimer = nil
        previewTask?.cancel()
        previewTask = nil
        capture?.stop()
        capture = nil
        if #available(macOS 26.0, *), let p = pipeline as? ListeningPipeline {
            // 把最後那句也辨識、翻完
            Task { await p.finish() }
        }
        pipeline = nil
        if vm.isListening {
            vm.isListening = false
            vm.level = 0
            if !vm.isError { vm.status = "已停止" }
        }
    }

    @available(macOS 26.0, *)
    private func run(source: AudioSource, includeSelf: Bool) async {
        let language = AppSettings.shared.speechLanguage
        do {
            let p = ListeningPipeline(language: language)
            p.onLine = { [weak self] text, _, _ in self?.addLine(text) }
            p.onPending = { [weak self] text in self?.setPending(text) }
            p.onError = { [weak self] error in
                guard let self, self.isListening else { return }
                self.stop()
                self.vm.fail("語音辨識中斷：\(error.localizedDescription)")
            }
            try await p.start()
            guard !Task.isCancelled else { p.cancel(); return }
            pipeline = p

            let cap = AudioCapture(
                onBuffer: { [weak p] buffer in p?.feed(buffer) },
                onError: { [weak self] error in
                    Task { @MainActor in
                        guard let self, self.isListening else { return }
                        self.stop()
                        self.vm.fail("聲音擷取中斷：\(error.localizedDescription)")
                    }
                })
            try await cap.start(source: source, includeSelf: includeSelf)
            guard !Task.isCancelled, isListening else { cap.stop(); return }
            capture = cap
            vm.status = "聆聽中（\(LanguageDetect.displayName(language))）"
            levelTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self, weak cap] _ in
                MainActor.assumeIsolated { self?.vm.level = cap?.level ?? 0 }
            }
            // 辨識中的文字停在句尾標點夠久就切句
            settleTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak p] _ in
                MainActor.assumeIsolated { p?.tick(now: CACurrentMediaTime()) }
            }
        } catch SpeechError.modelNotInstalled(let name) {
            vm.isListening = false
            vm.modelOffer = name
            vm.status = ""
        } catch {
            guard !Task.isCancelled else { return }
            stop()
            vm.fail(error.localizedDescription)
        }
    }

    private func downloadModel() {
        guard #available(macOS 26.0, *) else { return }
        let language = AppSettings.shared.speechLanguage
        vm.modelOffer = nil
        vm.isError = false
        vm.status = "下載語音辨識模型中…"
        Task {
            do {
                try await SpeechSession.downloadModel(language: language)
                start(source: lastSource ?? AppSettings.shared.audioSource, includeSelf: lastIncludeSelf)
            } catch {
                vm.fail("下載失敗：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 辨識結果

    private func setPending(_ text: String) {
        guard text != vm.pending else { return }
        vm.pending = text
        if text.isEmpty {
            vm.pendingTranslation = ""
            return
        }
        // 辨識結果改寫了前面的字：舊的暫定譯文已經對不上，先拿掉
        if let last = lastPreview, !text.hasPrefix(last.source) { vm.pendingTranslation = "" }
        schedulePreview()
    }

    /// 邊講邊翻：辨識中的文字每次更新就用 Apple 翻譯（每句幾十毫秒）先顯示暫定譯文。
    /// 同時只翻一個；翻譯期間文字又變了，翻完再翻最新的。
    private func schedulePreview() {
        let source = AppSettings.shared.speechLanguage
        guard AppSettings.shared.livePreview, !LanguageDetect.isTraditionalChinese(source) else { return }
        if previewTask != nil { previewDirty = true; return }
        let text = vm.pending
        previewDirty = false
        previewTask = Task { [weak self] in
            let translated = try? await self?.translator.appleTranslate(text, source: source, useCache: false)
            guard let self, !Task.isCancelled else { return }
            self.previewTask = nil
            if let translated, !self.vm.pending.isEmpty {
                self.lastPreview = (text, translated)
                // 文字已經成句交出去了（pending 換成下一句的開頭）就不要蓋上去
                if self.vm.pending.hasPrefix(text) || text.hasPrefix(self.vm.pending) {
                    self.vm.pendingTranslation = translated
                    self.previewCount += 1
                }
            }
            if self.previewDirty { self.schedulePreview() }
        }
    }

    private func addLine(_ text: String) {
        // 只有標點或空白的片段不翻
        guard SubtitlePunctuation.hasContent(text) else { return }
        let id = vm.append(text)
        // 先沿用暫定譯文，不必閃一下「…」（重新辨識的文字可能和暫定時不同，正式譯文馬上會蓋過去）
        if let last = lastPreview, !last.translated.isEmpty { vm.update(id, translated: last.translated) }
        lastPreview = nil
        let source = AppSettings.shared.speechLanguage
        let started = CACurrentMediaTime()
        Task {
            do {
                var first = true
                try await translator.translateLine(text, source: source) { [weak self] translated in
                    guard let self else { return }
                    self.vm.update(id, translated: translated)
                    if first {
                        first = false
                        let ms = (CACurrentMediaTime() - started) * 1000
                        self.translationLatencies.append(ms)
                        if self.isListening, !self.vm.isError {
                            self.vm.status = "聆聽中 · 翻譯 \(Int(ms))ms"
                        }
                    }
                }
            } catch TranslatorError.needsDownload(let src, let target) {
                vm.update(id, translated: "（尚未下載翻譯語言 \(LanguageDetect.displayName(src)) → \(LanguageDetect.displayName(target))：系統設定 › 一般 › 語言與地區 › 翻譯語言）", failed: true)
            } catch {
                vm.update(id, translated: "（翻譯失敗：\(error.localizedDescription)）", failed: true)
            }
        }
    }

    // MARK: - 字幕條位置

    private func showPanel() {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let vf = screen?.visibleFrame else { return }
        let w = min(vm.width, vf.width - 40)
        vm.width = w
        // 放在螢幕下方中央，往上長
        let anchor = NSRect(x: vf.midX - w / 2, y: vf.minY + 24, width: w, height: 0)
        if !panel.isVisible { panel.show(near: anchor, width: w) }
    }
}
