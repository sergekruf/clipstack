import AppKit

/// Глобальный монитор ⌘C/⌘X — только ускоритель опроса, источник истины — `changeCount`.
/// Без «Универсального доступа» монитор просто молчит. `CGEventTap` намеренно не используется.
@MainActor
public final class CopyHintMonitor {
    private var token: Any?
    private let onHint: @Sendable (TimeInterval) -> Void

    public init(onHint: @escaping @Sendable (TimeInterval) -> Void) {
        self.onHint = onHint
    }

    public func start() {
        guard token == nil else { return }
        let onHint = self.onHint
        token = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.contains(.command), !flags.contains(.control) else { return }
            // 8 = C, 7 = X (ANSI, физические клавиши — не зависят от раскладки)
            if event.keyCode == 8 || event.keyCode == 7 {
                onHint(event.timestamp)
            }
        }
    }

    /// Перезапуск (например, после выдачи «Универсального доступа»).
    public func restart() {
        stop()
        start()
    }

    public func stop() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }
}
