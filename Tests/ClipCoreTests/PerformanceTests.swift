import Foundation
import Testing
@testable import ClipCore

/// Бюджеты этапа 1 на истории из 100 000 элементов. База генерируется один раз и переиспользуется.
@Suite(.serialized) struct PerformanceTests {
    static let count = 100_000

    static func benchStore() throws -> Store {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clipstack-bench-100k-v2", isDirectory: true)
        let marker = dir.appendingPathComponent("ready")
        if FileManager.default.fileExists(atPath: marker.path) {
            return try Store(directory: dir)
        }
        try? FileManager.default.removeItem(at: dir)
        let store = try Store(directory: dir)
        let t = measureMs { try? BenchmarkData.populate(store, count: count) }
        print("[bench] сгенерировано \(count) элементов за \(Int(t)) мс")
        try Data().write(to: marker)
        return store
    }

    func timings(_ runs: Int, _ body: () throws -> Void) rethrows -> [Double] {
        try body() // прогрев кэшей и подготовленных выражений
        return try (0..<runs).map { _ in try measureMs(body) }
    }

    @Test func firstPageUnder5ms() throws {
        let store = try Self.benchStore()
        #expect(try store.count() >= Self.count)
        let t = try timings(50) { _ = try store.rows() }
        let p95 = percentile(t, 0.95)
        print("[bench] первая страница: медиана \(String(format: "%.2f", median(t))) мс, p95 \(String(format: "%.2f", p95)) мс")
        print("[bench] план: \(try store.queryPlan(filter: .all, query: .none))")
        #expect(p95 <= 5)

        let apps = try store.apps()
        for (name, filter) in [("текст", ItemFilter(kinds: [.text, .color])), ("ссылки", ItemFilter(kinds: [.link])),
                               ("приложение", ItemFilter(appID: apps.first?.id))] {
            let tf = try timings(30) { _ = try store.rows(filter: filter) }
            print("[bench] первая страница, фильтр «\(name)»: p95 \(String(format: "%.2f", percentile(tf, 0.95))) мс; план: \(try store.queryPlan(filter: filter, query: .none))")
            #expect(percentile(tf, 0.95) <= 5)
        }
    }

    @Test func searchUnder30ms() throws {
        let store = try Self.benchStore()
        let queries = ["при", "привет", "ПРИВЕТ МИР", "реквизиты оплата", "the", "lazy dog", "№99999", "квантовый",
                       "ени", "ия", "а", "Q", "example.com", "#0", "сервер деплой ошибка"]
        var worst = 0.0
        for q in queries {
            let sq = SearchQuery(q)
            var n = 0
            let t = try timings(10) { n = try store.rows(query: sq).count }
            let p95 = percentile(t, 0.95)
            worst = max(worst, p95)
            print("[bench] поиск «\(q)»: \(n) рез., медиана \(String(format: "%.2f", median(t))) мс, p95 \(String(format: "%.2f", p95)) мс")
        }
        let apps = try store.apps()
        let tf = try timings(10) { _ = try store.rows(filter: ItemFilter(kinds: [.link], appID: apps.first?.id), query: SearchQuery("example")) }
        print("[bench] поиск с фильтрами: p95 \(String(format: "%.2f", percentile(tf, 0.95))) мс")
        print("[bench] план FTS: \(try store.queryPlan(filter: .all, query: SearchQuery("привет")))")
        worst = max(worst, percentile(tf, 0.95))
        print("[bench] худший p95 поиска: \(String(format: "%.2f", worst)) мс")
        #expect(worst <= 30)
    }
}
