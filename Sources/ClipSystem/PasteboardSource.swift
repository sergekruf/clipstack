import AppKit
import ClipCore

/// Источник буфера обмена. За протоколом — чтобы тестировать на именованном `NSPasteboard(name:)`.
public protocol PasteboardSource: Sendable {
    var changeCount: Int { get }
    /// Объединение типов всех элементов (метаданные, без чтения данных).
    func types() -> [String]
    /// Данные всех элементов по типам, прошедшим `include`.
    func readRepresentations(include: (String) -> Bool) -> [Representation]
}

/// Обёртка над `NSPasteboard`. Используется только с очереди монитора или писателя.
public final class SystemPasteboard: PasteboardSource, @unchecked Sendable {
    public let pasteboard: NSPasteboard

    public init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public static func named(_ name: String) -> SystemPasteboard {
        SystemPasteboard(NSPasteboard(name: NSPasteboard.Name(name)))
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func types() -> [String] {
        (pasteboard.types ?? []).map(\.rawValue)
    }

    public func readRepresentations(include: (String) -> Bool) -> [Representation] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        var out: [Representation] = []
        for (index, item) in items.enumerated() {
            for type in item.types where include(type.rawValue) {
                if let data = item.data(forType: type) {
                    out.append(Representation(pbIndex: index, uti: type.rawValue, data: data))
                }
            }
        }
        return out
    }

    public var accessBehaviorDescription: String {
        switch pasteboard.accessBehavior {
        case .default: "default"
        case .ask: "ask"
        case .alwaysAllow: "alwaysAllow"
        case .alwaysDeny: "alwaysDeny"
        @unknown default: "unknown(\(pasteboard.accessBehavior.rawValue))"
        }
    }

    /// Чтение ограничено системой (нужна настройка «Вставка из других приложений»).
    public var isAccessRestricted: Bool {
        switch pasteboard.accessBehavior {
        case .ask, .alwaysDeny: true
        default: false
        }
    }
}
