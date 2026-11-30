import Foundation

/// Генератор синтетической истории для замеров бюджетов (этапы 1 и 3).
public enum BenchmarkData {
    struct RNG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static let words = """
    привет мир буфер обмена история копирование вставка поиск список закреплённые настройки приложение \
    договор счёт реквизиты оплата клиент проект задача встреча телефон адрес почта сервер деплой ошибка \
    функция переменная массив строка число таблица запрос база данных индекс миграция тест сборка релиз \
    the quick brown fox jumps over lazy dog clipboard history paste search swift code build release server \
    function variable array string number table query database index migration test deploy error warning \
    Москва Екатеринбург Россия компания менеджер отчёт квартал выручка бюджет план график сотрудник
    """.split(separator: " ").map(String.init)

    static let apps = [
        SourceApp(bundleID: "com.google.Chrome", name: "Google Chrome"),
        SourceApp(bundleID: "ru.keepcoder.Telegram", name: "Telegram"),
        SourceApp(bundleID: "com.microsoft.VSCode", name: "Visual Studio Code"),
        SourceApp(bundleID: "com.apple.Terminal", name: "Терминал"),
        SourceApp(bundleID: "com.apple.finder", name: "Finder"),
        SourceApp(bundleID: "com.apple.Notes", name: "Заметки"),
        SourceApp(bundleID: "com.apple.Safari", name: "Safari"),
    ]

    public static func makeCapture(index i: Int, rng: inout some RandomNumberGenerator) -> ClassifiedCapture {
        let roll = Int.random(in: 0..<100, using: &rng)
        let text: String
        if roll < 8 {
            text = "https://example.com/\(words.randomElement(using: &rng) ?? "a")/\(i)?q=\(Int.random(in: 0..<1_000_000, using: &rng))"
        } else if roll < 10 {
            text = String(format: "#%06X", Int.random(in: 0..<0xFFFFFF, using: &rng))
        } else {
            let long = roll >= 99
            let n = long ? Int.random(in: 500...2_000, using: &rng) : Int.random(in: 3...60, using: &rng)
            var parts: [String] = []
            parts.reserveCapacity(n + 1)
            for _ in 0..<n { parts.append(words.randomElement(using: &rng) ?? "слово") }
            parts.append("№\(i)")
            text = parts.joined(separator: " ")
        }
        let snapshot = Snapshot(representations: [Representation(pbIndex: 0, uti: UTI.plainText, data: Data(text.utf8))],
                                changeCount: i, source: nil, date: Date())
        // classify() для текста не может вернуть nil
        return Classifier.classify(snapshot) ?? ClassifiedCapture(
            kind: .text, hash: Classifier.digest("t:", Data(text.utf8)), text: text, preview: text,
            hasRich: false, byteSize: text.utf8.count, width: nil, height: nil, representations: [], imageData: nil)
    }

    /// Заполняет хранилище `count` элементами (детерминированно), самые новые — с бóльшим индексом.
    public static func populate(_ store: Store, count: Int, seed: UInt64 = 42, now: Date = Date()) throws {
        var rng = RNG(state: seed)
        let batchSize = 5_000
        var i = 0
        while i < count {
            var batch: [(ClassifiedCapture, SourceApp?, Date)] = []
            batch.reserveCapacity(batchSize)
            for _ in 0..<min(batchSize, count - i) {
                let c = makeCapture(index: i, rng: &rng)
                let date = now.addingTimeInterval(-Double(count - i) * 60)
                batch.append((c, apps[i % apps.count], date))
                i += 1
            }
            try store.ingest(batch, notify: false)
        }
    }
}
