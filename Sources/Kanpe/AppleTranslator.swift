import AppKit
import SwiftUI
@preconcurrency import Translation

/// Apple 翻譯的三條路徑：
/// 1. macOS 26+ 且語言已安裝：直接用 `TranslationSession(installedSource:target:)`，
///    不經過 SwiftUI，面板隱藏也能用，最快。
/// 2. 語言未安裝：開一個一般的（有標題列、會啟用 App）小視窗，透過 `.translationTask` 呼叫
///    `prepareTranslation()` 讓系統顯示下載提示。無邊框、不搶焦點的結果面板掛不住系統的下載 sheet。
/// 3. macOS 15：沿用結果面板裡 `.translationTask` + continuation 的橋接（此時語言已安裝，不需要 UI）。
@MainActor
final class AppleTranslator {
    private let bridge: TranslationViewModel
    /// macOS 26 的直接 session，依語言組快取（型別是 TranslationSession，用 AnyObject 存以免 availability 限制）
    private var sessions: [String: AnyObject] = [:]
    private var downloader: TranslationDownloadWindow?

    init(bridge: TranslationViewModel) {
        self.bridge = bridge
    }

    /// 測試用：強制走 SwiftUI 橋接
    var forceBridge = false

    func translate(_ text: String, source: Locale.Language, target: Locale.Language) async throws -> String {
        if #available(macOS 26.0, *), !forceBridge {
            let key = source.maximalIdentifier + ">" + target.maximalIdentifier
            let session: TranslationSession
            if let s = sessions[key] as? TranslationSession {
                session = s
            } else {
                session = TranslationSession(installedSource: source, target: target)
                sessions[key] = session
            }
            do {
                return try await session.translate(text).targetText
            } catch {
                if Self.isNotInstalled(error) {
                    sessions[key] = nil
                    TranslationLanguages.forget(source, target)
                }
                throw error
            }
        }
        return try await bridge.appleTranslate(text, source: source, target: target)
    }

    static func isNotInstalled(_ error: Error) -> Bool {
        if #available(macOS 26.0, *) { return TranslationError.notInstalled ~= error }
        return false
    }

    /// 語言未安裝時顯示下載視窗，等到安裝完成（或使用者取消）為止。
    /// - Returns: true 表示已安裝
    func download(source: Locale.Language, target: Locale.Language) async -> Bool {
        downloader?.close()
        let previous = NSWorkspace.shared.frontmostApplication
        let window = TranslationDownloadWindow(source: source, target: target)
        downloader = window
        let ok = await window.run()
        if downloader === window { downloader = nil }
        // 把焦點還給原本的 App（例如遊戲）
        if let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            NSApp.yieldActivation(to: previous)
            previous.activate()
        }
        return ok
    }
}

// MARK: - 下載視窗

@MainActor
private final class DownloadModel: ObservableObject {
    @Published var config: TranslationSession.Configuration?
    @Published var message = ""
    var onPrepared: ((Error?) -> Void)?
}

private struct DownloadView: View {
    @ObservedObject var model: DownloadModel
    var title: String
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("需要下載翻譯語言", systemImage: "arrow.down.circle")
                .font(.headline)
            Text(title)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.message).font(.caption).foregroundStyle(.secondary)
            }
            Text("也可以到 系統設定 › 一般 › 語言與地區 › 翻譯語言 下載。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消", action: onCancel)
            }
        }
        .padding(20)
        .frame(width: 380)
        .translationTask(model.config) { [model] session in
            do {
                try await session.prepareTranslation()
                model.onPrepared?(nil)
            } catch {
                model.onPrepared?(error)
            }
        }
    }
}

@MainActor
final class TranslationDownloadWindow {
    private let source: Locale.Language
    private let target: Locale.Language
    private let model = DownloadModel()
    private var window: NSWindow?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var pollTask: Task<Void, Never>?

    init(source: Locale.Language, target: Locale.Language) {
        self.source = source
        self.target = target
    }

    func run() async -> Bool {
        await withCheckedContinuation { cont in
            continuation = cont
            let title = "\(LanguageDetect.displayName(source)) → \(LanguageDetect.displayName(target))"
            let view = DownloadView(model: model, title: title) { [weak self] in self?.finish(false) }
            let host = NSHostingController(rootView: view)
            let w = NSWindow(contentViewController: host)
            w.title = "Kanpe"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.level = .floating
            w.center()
            window = w
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w,
                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finish(false) }
            }

            model.message = "請在系統提示中按「下載」…"
            model.onPrepared = { [weak self] error in
                guard let self else { return }
                if let error {
                    self.model.message = "下載未完成：\(error.localizedDescription)"
                }
                self.startPolling(giveUpAfter: error == nil ? 600 : 3)
            }
            NSApp.activate()
            w.makeKeyAndOrderFront(nil)
            model.config = TranslationSession.Configuration(source: source, target: target)
        }
    }

    func close() { finish(false) }

    /// prepareTranslation() 回傳時不一定已經下載完，輪詢狀態直到 installed
    private func startPolling(giveUpAfter seconds: Double) {
        pollTask?.cancel()
        let (s, t) = (source, target)
        pollTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(seconds)
            while !Task.isCancelled, Date() < deadline {
                if await TranslationLanguages.status(s, t) == .installed {
                    self?.finish(true)
                    return
                }
                self?.model.message = "下載中…"
                try? await Task.sleep(for: .milliseconds(500))
            }
            self?.finish(await TranslationLanguages.status(s, t) == .installed)
        }
    }

    private func finish(_ ok: Bool) {
        guard let cont = continuation else { return }
        continuation = nil
        pollTask?.cancel()
        model.config = nil
        window?.orderOut(nil)
        window = nil
        cont.resume(returning: ok)
    }
}
