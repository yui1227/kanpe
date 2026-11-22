import AppKit

/// 全螢幕半透明遮罩，拖曳框選一個範圍。每個螢幕各開一個視窗。
/// 遮罩是 non-activating panel：可以接收鍵盤（Esc）但不會啟用本 App，
/// 所以遊戲不會失去焦點（有些遊戲失焦會暫停或降低畫面更新）。
@MainActor
final class SelectionOverlay {
    private var windows: [NSWindow] = []
    private var completion: ((NSRect?) -> Void)?
    private var previousApp: NSRunningApplication?
    private var wasActive = false

    var isActive: Bool { !windows.isEmpty }
    var windowsForTesting: [NSWindow] { windows }

    /// completion 回傳 AppKit 全域座標（左下角原點）；取消時回傳 nil
    func begin(completion: @escaping (NSRect?) -> Void) {
        if isActive { finish(nil) }
        self.completion = completion
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        // 注意：non-activating panel 成為 key 時 NSApp.isActive 也會變 true，要看系統層級的狀態
        wasActive = NSRunningApplication.current.isActive

        let mouse = NSEvent.mouseLocation
        var keyWindow: NSWindow?

        for screen in NSScreen.screens {
            let window = OverlayPanel(contentRect: screen.frame,
                                      styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered,
                                      defer: false)
            window.isFloatingPanel = true
            window.hidesOnDeactivate = false
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = false
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

            let view = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.onFinish = { [weak self, weak window] localRect in
                guard let self else { return }
                guard let localRect, let window else { self.finish(nil); return }
                self.finish(window.convertToScreen(localRect))
            }
            window.contentView = view
            window.setFrame(screen.frame, display: false)
            window.orderFrontRegardless()
            windows.append(window)

            if screen.frame.contains(mouse) { keyWindow = window }
        }

        let target = keyWindow ?? windows.first
        target?.makeKeyAndOrderFront(nil)
        target?.makeFirstResponder(target?.contentView)
        NSCursor.crosshair.push()
    }

    private func finish(_ rect: NSRect?) {
        guard isActive else { return }
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
        NSCursor.pop()
        // 遮罩本身不會啟用 App；萬一過程中被啟用了（例如使用者點了選單），把焦點還給原本的 App
        if NSRunningApplication.current.isActive, !wasActive, let app = previousApp {
            NSApp.yieldActivation(to: app)
            app.activate()
        }
        previousApp = nil
        let done = completion
        completion = nil
        done?(rect)
    }
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class SelectionView: NSView {
    var onFinish: ((NSRect?) -> Void)?
    private var start: NSPoint?
    private var current: NSPoint?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private var selection: NSRect? {
        guard let s = start, let c = current else { return nil }
        return NSRect(x: min(s.x, c.x), y: min(s.y, c.y),
                      width: abs(s.x - c.x), height: abs(s.y - c.y))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.28).setFill()
        bounds.fill()

        guard let r = selection else { return }
        NSColor.clear.setFill()
        r.fill(using: .copy)

        NSColor.systemBlue.setStroke()
        let path = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
        path.lineWidth = 1.5
        path.stroke()

        // 尺寸標籤
        let label = "\(Int(r.width)) × \(Int(r.height))" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = label.size(withAttributes: attrs)
        var origin = NSPoint(x: r.minX, y: r.maxY + 4)
        if origin.y + size.height > bounds.maxY { origin.y = r.minY - size.height - 4 }
        let bg = NSRect(x: origin.x - 4, y: origin.y - 2, width: size.width + 8, height: size.height + 4)
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 4, yRadius: 4).fill()
        label.draw(at: origin, withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        current = start
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        var p = convert(event.locationInWindow, from: nil)
        p.x = min(max(p.x, bounds.minX), bounds.maxX)
        p.y = min(max(p.y, bounds.minY), bounds.maxY)
        current = p
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        if let r = selection, r.width >= 6, r.height >= 6 {
            onFinish?(r)
        } else {
            onFinish?(nil)
        }
        start = nil
        current = nil
    }

    override func rightMouseDown(with event: NSEvent) { onFinish?(nil) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onFinish?(nil) }   // Esc
        else { super.keyDown(with: event) }
    }
}
