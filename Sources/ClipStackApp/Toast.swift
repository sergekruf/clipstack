import AppKit

/// Короткая подсказка поверх всех окон, не забирает фокус.
@MainActor
enum Toast {
    private static var panel: NSPanel?
    private static var hideWork: DispatchWorkItem?

    static func show(_ text: String, duration: TimeInterval = 1.8) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.alignment = .center
        label.textColor = .labelColor
        let maxW: CGFloat = 420
        let size = label.sizeThatFits(NSSize(width: maxW - 40, height: 200))
        let frame = NSRect(x: 0, y: 0, width: min(maxW, size.width + 48), height: size.height + 28)
        let p = panel ?? {
            let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            panel = p
            return p
        }()
        let glass = NSGlassEffectView(frame: frame)
        glass.cornerRadius = 14
        let container = NSView(frame: frame)
        label.frame = NSRect(x: 24, y: 14, width: frame.width - 48, height: size.height)
        container.addSubview(label)
        glass.contentView = container
        p.contentView = glass
        p.setContentSize(frame.size)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: vf.midX - frame.width / 2, y: vf.minY + vf.height * 0.18))
        }
        p.alphaValue = 1
        p.orderFrontRegardless()
        hideWork?.cancel()
        let work = DispatchWorkItem {
            MainActor.assumeIsolated { panel?.orderOut(nil) }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}
