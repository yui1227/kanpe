import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let controller = TranslatorController()
    private lazy var listening = ListeningController(translator: controller)
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "character.bubble",
                                           accessibilityDescription: "Kanpe 螢幕翻譯")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu

        // ⌥⇧T：框選翻譯　⌥⇧R：翻譯上次區域
        let mods = UInt32(optionKey | shiftKey)
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_T), modifiers: mods) { [weak self] in
            self?.controller.startSelection()
        }
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_R), modifiers: mods) { [weak self] in
            self?.controller.translateLastRegion()
        }
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_L), modifiers: mods) { [weak self] in
            self?.controller.toggleLive()
        }
        // ⌥⇧A：開始／停止聽譯（聲音翻譯）
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_A), modifiers: mods) { [weak self] in
            self?.listening.toggle()
        }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in
            Task { @MainActor in ScreenCapture.invalidate() }
        }

        if CommandLine.arguments.contains("--selftest") {
            Task {
                await SelfTest.run(controller: controller, listening: listening)
                NSApp.terminate(nil)
            }
            return
        }

        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
        controller.prewarm()
    }

    // MARK: - 選單

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = AppSettings.shared

        let select = item("框選翻譯", #selector(selectRegion), key: "t")
        select.keyEquivalentModifierMask = [.option, .shift]
        menu.addItem(select)

        let again = item("翻譯上次區域", #selector(translateAgain), key: "r")
        again.keyEquivalentModifierMask = [.option, .shift]
        again.isEnabled = controller.hasLastRegion
        menu.addItem(again)

        let live = item(controller.isLive ? "停止即時翻譯" : "即時翻譯上次區域", #selector(toggleLive), key: "l")
        live.keyEquivalentModifierMask = [.option, .shift]
        live.state = controller.isLive ? .on : .off
        menu.addItem(live)

        let auto = item("框選後持續即時翻譯", #selector(toggleLiveAfterSelect))
        auto.state = s.liveAfterSelect ? .on : .off
        menu.addItem(auto)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: "聽譯（聲音翻譯）"))
        let listen = item(listening.isListening ? "停止聽譯" : "開始聽譯：\(s.audioSource.title)",
                          #selector(toggleListening), key: "a")
        listen.keyEquivalentModifierMask = [.option, .shift]
        listen.state = listening.isListening ? .on : .off
        menu.addItem(listen)
        let sourceItem = NSMenuItem(title: "聲音來源", action: nil, keyEquivalent: "")
        sourceItem.submenu = audioSourceMenu(current: s.audioSource)
        menu.addItem(sourceItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: "翻譯引擎"))
        for mode in EngineMode.allCases {
            let it = item(mode.title, #selector(setEngine(_:)))
            it.representedObject = mode.rawValue
            it.state = s.engine == mode ? .on : .off
            menu.addItem(it)
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: "來源語言"))
        for lang in SourceLanguage.allCases {
            let it = item(lang.title, #selector(setSource(_:)))
            it.representedObject = lang.rawValue
            it.state = s.source == lang ? .on : .off
            menu.addItem(it)
        }

        menu.addItem(.separator())
        menu.addItem(item("設定…", #selector(openSettings), key: ","))
        menu.addItem(item("結束 Kanpe", #selector(quit), key: "q"))
    }

    /// 聲音來源子選單：所有 App，以及目前執行中的一般 App
    private func audioSourceMenu(current: AudioSource) -> NSMenu {
        let sub = NSMenu()
        sub.autoenablesItems = false
        let all = item(AudioSource.allApps.title, #selector(setAudioSource(_:)))
        all.representedObject = AudioSource.allApps.storageValue
        all.state = current == .allApps ? .on : .off
        sub.addItem(all)
        sub.addItem(.separator())

        let me = ProcessInfo.processInfo.processIdentifier
        var apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != me && $0.bundleIdentifier != nil
        }
        // 目前選的 App 沒在執行也列出來（打勾），方便看得出設定
        if case .app(let id, _) = current, !apps.contains(where: { $0.bundleIdentifier == id }) {
            let it = item(current.title + "（未執行）", #selector(setAudioSource(_:)))
            it.representedObject = current.storageValue
            it.state = .on
            sub.addItem(it)
        }
        apps.sort { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        for app in apps {
            guard let id = app.bundleIdentifier else { continue }
            let name = app.localizedName ?? id
            let source = AudioSource.app(bundleID: id, name: name)
            let it = item(name, #selector(setAudioSource(_:)))
            it.representedObject = source.storageValue
            it.state = current == source || (current.storageValue.hasPrefix(id + "|")) ? .on : .off
            if let icon = app.icon {
                icon.size = NSSize(width: 16, height: 16)
                it.image = icon
            }
            sub.addItem(it)
        }
        return sub
    }

    @objc private func toggleListening() { listening.toggle() }

    @objc private func setAudioSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let source = AudioSource(storageValue: raw) else { return }
        AppSettings.shared.audioSource = source
        // 選了來源就直接開始聽（正在聽的話換來源）
        listening.start(source: source)
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        return it
    }

    @objc private func selectRegion() {
        // 等選單收起來再開遮罩
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.controller.startSelection()
        }
    }

    @objc private func translateAgain() { controller.translateLastRegion() }

    @objc private func toggleLive() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.controller.toggleLive()
        }
    }

    @objc private func toggleLiveAfterSelect() {
        UserDefaults.standard.set(!AppSettings.shared.liveAfterSelect, forKey: Keys.liveAfterSelect)
    }

    @objc private func setEngine(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = EngineMode(rawValue: raw) else { return }
        AppSettings.shared.engine = mode
        controller.prewarmLLMIfNeeded()
    }

    @objc private func setSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let lang = SourceLanguage(rawValue: raw) else { return }
        AppSettings.shared.source = lang
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(onPrewarm: { [weak self] in
                self?.controller.prewarmLLMIfNeeded()
            }))
            let window = NSWindow(contentViewController: host)
            window.title = "Kanpe 設定"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        settingsWindow?.center()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
