import CoreGraphics

public protocol KeystrokeInjecting: Sendable {
    /// Синтетический ⌘V. Возвращает false, если событие не удалось создать.
    func pressCommandV() -> Bool
}

/// ⌘V через `CGEvent`: код клавиши 9, флаги ровно `.maskCommand` — зажатые пользователем модификаторы не протекают.
public struct KeystrokeInjector: KeystrokeInjecting {
    public init() {}

    public func pressCommandV() -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}
