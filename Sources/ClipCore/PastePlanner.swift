import Foundation

public struct PasteCandidate: Sendable, Hashable {
    public var id: Int64
    public var kind: ItemKind

    public init(id: Int64, kind: ItemKind) {
        self.id = id
        self.kind = kind
    }
}

/// Стратегия вставки (раздел 9).
public enum PasteStrategy: Sendable, Equatable {
    /// Один элемент со всеми представлениями.
    case single(Int64)
    /// Тексты и ссылки склеиваются через разделитель — одна запись и один ⌘V.
    case joinedText([Int64])
    /// Несколько файлов одной записью — один ⌘V.
    case files([Int64])
    /// По одному: записать → ⌘V → пауза → следующий.
    case sequential([Int64])
}

public enum PastePlanner {
    static let textual: Set<ItemKind> = [.text, .link, .color]

    public static func plan(_ items: [PasteCandidate], forceSequential: Bool = false) -> PasteStrategy? {
        guard let first = items.first else { return nil }
        if items.count == 1 { return .single(first.id) }
        let ids = items.map(\.id)
        if forceSequential { return .sequential(ids) }
        let kinds = Set(items.map(\.kind))
        if kinds.isSubset(of: textual) { return .joinedText(ids) }
        if kinds == [.file] { return .files(ids) }
        return .sequential(ids)
    }

    public static func join(_ texts: [String], separator: JoinSeparator) -> String {
        texts.joined(separator: separator.string)
    }
}
