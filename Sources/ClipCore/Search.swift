import Foundation

/// Построение поисковых запросов (раздел 7 «Поиск»).
public enum SearchQuery: Sendable, Equatable {
    /// Пустой запрос — обычная лента.
    case none
    /// 1–2 символа — подстрока по последним 5 000 элементам; варианты регистра заранее развёрнуты.
    case short(variants: [String])
    /// ≥ 3 символов — FTS5 trigram, ввод обёрнут в кавычки как фраза.
    case fts(phrase: String)

    public static let shortScanLimit = 5_000

    public init(_ input: String) {
        let q = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch q.count {
        case 0: self = .none
        case 1, 2: self = .short(variants: SearchQuery.caseVariants(q))
        default: self = .fts(phrase: SearchQuery.ftsPhrase(q))
        }
    }

    /// `ab"c` → `"ab""c"` — спецсимволы FTS5 не ломают синтаксис.
    public static func ftsPhrase(_ q: String) -> String {
        "\"" + q.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Все сочетания регистра для короткого запроса (SQLite `instr` чувствителен к регистру,
    /// а `LIKE` не сворачивает кириллицу). Для 2 символов — не больше 4 вариантов.
    public static func caseVariants(_ q: String) -> [String] {
        var results = [""]
        for ch in q {
            let s = String(ch)
            var opts = [s.lowercased(), s.uppercased()]
            if opts[0] == opts[1] { opts.removeLast() }
            results = results.flatMap { prefix in opts.map { prefix + $0 } }
            if results.count > 16 { break }
        }
        var seen = Set<String>()
        return results.filter { seen.insert($0).inserted }
    }
}
