import AppKit

/// На миг забирает клавиатурный фокус невидимой неактивирующей панелью и возвращает его целевому окну.
/// «Общий экран» проверяет локальный буфер только когда его окно становится ключевым, поэтому при вставке
/// по одному без этого другой Mac не узнаёт о второй и следующих записях. Активное приложение не меняется.
@MainActor
public final class FocusBouncer {
    private final class KeyPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private lazy var panel: NSPanel = {
        let p = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        p.alphaValue = 0
        p.level = .floating
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        return p
    }()

    public init() {}

    public func bounce() async {
        panel.orderFrontRegardless()
        panel.makeKey()
        try? await Task.sleep(for: .milliseconds(80))
        panel.orderOut(nil)
    }
}
