import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let controller = TranslatorController()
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

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in
            Task { @MainActor in ScreenCapture.invalidate() }
        }

        if CommandLine.arguments.contains("--selftest") {
            Task {
                await SelfTest.run(controller: controller)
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
