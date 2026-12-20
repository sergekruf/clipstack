import CoreGraphics

public protocol KeystrokeInjecting: Sendable {
    /// Синтетический ⌘V. Возвращает false, если событие не удалось создать.
    func pressCommandV() -> Bool
}

/// ⌘V через `CGEvent` полной последовательностью: ⌘ вниз → V вниз → V вверх → ⌘ вверх.
/// Одного флага `.maskCommand` на V хватает локальным приложениям, но «Общий экран» пересылает
/// клавиши по отдельности, и без нажатия самой ⌘ на удалённый Mac приходит просто «v».
/// Других модификаторов во флагах нет — зажатые пользователем не протекают.
public struct KeystrokeInjector: KeystrokeInjecting {
    private static let commandKey: CGKeyCode = 55
    private static let vKey: CGKeyCode = 9
    /// Как у настоящей левой ⌘: общий флаг и бит левой клавиши (NX_DEVICELCMDKEYMASK).
    static let commandFlags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)

    public init() {}

    public func pressCommandV() -> Bool {
        guard let events = Self.commandVEvents() else { return false }
        for e in events { e.post(tap: .cghidEventTap) }
        return true
    }

    /// Все события создаются до отправки первого, чтобы ⌘ не осталась нажатой при ошибке.
    static func commandVEvents() -> [CGEvent]? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        let steps: [(key: CGKeyCode, down: Bool, flags: CGEventFlags)] = [
            (commandKey, true, commandFlags), (vKey, true, commandFlags),
            (vKey, false, commandFlags), (commandKey, false, []),
        ]
        var events: [CGEvent] = []
        for s in steps {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: s.key, keyDown: s.down) else { return nil }
            e.flags = s.flags
            events.append(e)
        }
        return events
    }
}
