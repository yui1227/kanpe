import AppKit

@main
struct KanpeApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)   // 只有選單列圖示，沒有 Dock 圖示
        app.run()
    }
}
