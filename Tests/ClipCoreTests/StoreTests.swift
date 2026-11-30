import GRDB
import Foundation
import Testing
@testable import ClipCore

@Suite struct StoreTests {
    let chrome = SourceApp(bundleID: "com.google.Chrome", name: "Google Chrome")
    let notes = SourceApp(bundleID: "com.apple.Notes", name: "Заметки")

    func makeStore() throws -> Store { try Store(directory: tempDir()) }

    @Test func duplicateBumpsInsteadOfInserting() throws {
        let store = try makeStore()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let a = try store.ingest(capture("один"), source: chrome, at: t0)
        _ = try store.ingest(capture("два"), source: chrome, at: t0.addingTimeInterval(1))
        let again = try store.ingest(capture("один"), source: notes, at: t0.addingTimeInterval(2))
        #expect(a == .inserted(a.id))
        #expect(again == .bumped(a.id))
        #expect(try store.count() == 2)
        let rows = try store.rows()
        #expect(rows.first?.id == a.id)
        let d = try #require(try store.detail(id: a.id))
        #expect(d.copyCount == 2)
        #expect(d.appName == "Заметки")
        #expect(try store.representations(id: a.id).count == 1)
    }

    @Test func cyrillicCaseInsensitiveSearch() throws {
        let store = try makeStore()
        try store.ingest(capture("Привет, Мир! Реквизиты ООО «Ромашка»"), source: nil)
        try store.ingest(capture("hello world"), source: nil)
        try store.ingest(capture("ёлка и ЁЖИК"), source: nil)
        #expect(try store.rows(query: SearchQuery("привет")).count == 1)
        #expect(try store.rows(query: SearchQuery("РЕКВИЗИТЫ")).count == 1)
        #expect(try store.rows(query: SearchQuery("ромаш")).count == 1)
        #expect(try store.rows(query: SearchQuery("ёжик")).count == 1)
        #expect(try store.rows(query: SearchQuery("WORLD")).count == 1)
        #expect(try store.rows(query: SearchQuery("нет такого")).isEmpty)
        // Спецсимволы FTS не ломают запрос
        #expect(try store.rows(query: SearchQuery("Мир!")).count == 1)
        #expect(try store.rows(query: SearchQuery("OR * NEAR(")).isEmpty)
        // Короткие запросы
        #expect(try store.rows(query: SearchQuery("мИ")).count == 1)
        #expect(try store.rows(query: SearchQuery("Ё")).count == 1)
        #expect(try store.rows(query: SearchQuery("w")).count == 1)
    }

    @Test func searchByTitleAndFilters() throws {
        let store = try makeStore()
        let a = try store.ingest(capture("текст один"), source: chrome)
        try store.ingest(capture("https://example.com"), source: notes)
        try store.setTitle(a.id, "Реквизиты фирмы")
        #expect(try store.rows(query: SearchQuery("реквизит")).map(\.id) == [a.id])
        #expect(try store.rows(filter: ItemFilter(kinds: [.link])).count == 1)
        #expect(try store.rows(filter: ItemFilter(kinds: [.text, .color])).count == 1)
        let apps = try store.apps()
        #expect(apps.map(\.name) == ["Google Chrome", "Заметки"])
        let chromeID = try #require(apps.first?.id)
        #expect(try store.rows(filter: ItemFilter(appID: chromeID)).map(\.id) == [a.id])
        #expect(try store.rows(filter: ItemFilter(appID: chromeID), query: SearchQuery("example")).isEmpty)
        try store.setTitle(a.id, nil)
        #expect(try store.rows(query: SearchQuery("реквизит")).isEmpty)
    }

    @Test func keysetPagination() throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 10_000)
        for i in 0..<450 { try store.ingest(capture("элемент \(i)"), source: nil, at: base.addingTimeInterval(Double(i))) }
        var all: [ItemRow] = []
        var cursor: PageCursor?
        repeat {
            let page = try store.rows(after: cursor)
            all += page
            cursor = page.last.map(PageCursor.init)
            if page.count < Store.pageSize { break }
        } while true
        #expect(all.count == 450)
        #expect(Set(all.map(\.id)).count == 450)
        #expect(all.first?.preview == "элемент 449")
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.sortAt >= $1.sortAt })
    }

    @Test func largeDataGoesToBlobsAndIsGarbageCollected() throws {
        let store = try makeStore()
        let big = String(repeating: "x", count: Store.inlineLimit + 10)
        let r = try store.ingest(capture(big), source: nil)
        let hashes = store.blobs.allBlobHashes()
        #expect(hashes.count == 1)
        #expect(try store.representations(id: r.id).first?.data.count == big.utf8.count)
        // Посторонний файл без ссылок
        try store.blobs.writeBlob(Data("orphan".utf8), hash: "ffff0000")
        try store.blobs.writeThumb(Data("t".utf8), hash: "deadbeef")
        let gc = try store.collectGarbage()
        #expect(gc.deletedBlobs == 1)
        #expect(gc.deletedThumbs == 1)
        #expect(store.blobs.allBlobHashes() == hashes)
        try store.delete([r.id])
        #expect(store.blobs.allBlobHashes().isEmpty)
        #expect(try store.count() == 0)
    }

    @Test func sharedBlobSurvivesWhileReferenced() throws {
        let store = try makeStore()
        let big = Data(repeating: 7, count: Store.inlineLimit + 1)
        let s1 = Snapshot(representations: [Representation(pbIndex: 0, uti: UTI.plainText, data: Data("a".utf8)),
                                            Representation(pbIndex: 0, uti: "com.x.big", data: big)],
                          changeCount: 1, source: nil, date: Date())
        let s2 = Snapshot(representations: [Representation(pbIndex: 0, uti: UTI.plainText, data: Data("b".utf8)),
                                            Representation(pbIndex: 0, uti: "com.x.big", data: big)],
                          changeCount: 2, source: nil, date: Date())
        let a = try store.ingest(try #require(Classifier.classify(s1)), source: nil)
        _ = try store.ingest(try #require(Classifier.classify(s2)), source: nil)
        try store.delete([a.id])
        #expect(store.blobs.allBlobHashes().count == 1)
    }

    @Test func cleanupByAgeKeepsPinnedAndListed() throws {
        let store = try makeStore()
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        let old1 = try store.ingest(capture("старый 1"), source: nil, at: now.addingTimeInterval(-40 * 86_400))
        let old2 = try store.ingest(capture("старый 2"), source: nil, at: now.addingTimeInterval(-40 * 86_400))
        let old3 = try store.ingest(capture("старый 3"), source: nil, at: now.addingTimeInterval(-40 * 86_400))
        let fresh = try store.ingest(capture("свежий"), source: nil, at: now.addingTimeInterval(-86_400))
        try store.setPinned(old1.id, true)
        let list = try store.createList(name: "Шаблоны")
        try store.addToList(list, items: [old2.id])
        let report = try store.cleanup(policy: RetentionPolicy(maxAge: 30 * 86_400, maxBytes: nil), now: now)
        #expect(report.deletedItems == 1)
        let ids = Set(try store.rows().map(\.id))
        #expect(ids == [old1.id, old2.id, fresh.id])
        #expect(!ids.contains(old3.id))
    }

    @Test func cleanupBySize() throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_000)
        for i in 0..<10 { try store.ingest(capture(String(repeating: "\(i)", count: 1000)), source: nil, at: base.addingTimeInterval(Double(i))) }
        let report = try store.cleanup(policy: RetentionPolicy(maxAge: nil, maxBytes: 3_500), now: base)
        #expect(report.deletedItems == 7)
        #expect(try store.rows().map(\.preview.first) == ["9", "8", "7"])
    }

    @Test func pinnedAndListsFilters() throws {
        let store = try makeStore()
        let a = try store.ingest(capture("a1 a1 a1"), source: nil)
        let b = try store.ingest(capture("b2 b2 b2"), source: nil)
        let c = try store.ingest(capture("c3 c3 c3"), source: nil)
        try store.setPinned(b.id, true)
        #expect(try store.rows(filter: ItemFilter(pinnedOnly: true)).map(\.id) == [b.id])
        let l = try store.createList(name: "Список")
        try store.addToList(l, items: [c.id, a.id, b.id])
        #expect(try store.rows(filter: ItemFilter(listID: l)).map(\.id) == [c.id, a.id, b.id])
        try store.reorderList(l, orderedItems: [b.id, c.id])
        #expect(try store.rows(filter: ItemFilter(listID: l)).map(\.id) == [b.id, c.id, a.id])
        try store.removeFromList(l, items: [c.id])
        #expect(try store.rows(filter: ItemFilter(listID: l)).map(\.id) == [b.id, a.id])
        #expect(try store.listIDs(containing: a.id) == [l])
        try store.renameList(l, name: "Новое")
        #expect(try store.lists().map(\.name) == ["Новое"])
        try store.deleteList(l)
        #expect(try store.lists().isEmpty)
        #expect(try store.count() == 3)
    }

    @Test func clearHistoryKeepsProtected() throws {
        let store = try makeStore()
        let a = try store.ingest(capture("keep me"), source: nil)
        try store.ingest(capture("drop me"), source: nil)
        try store.setPinned(a.id, true)
        try store.clearHistory()
        #expect(try store.rows().map(\.id) == [a.id])
    }

    @Test func markPastedMovesToTop() throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_000)
        let a = try store.ingest(capture("first"), source: nil, at: base)
        try store.ingest(capture("second"), source: nil, at: base.addingTimeInterval(1))
        try store.markPasted([a.id], at: base.addingTimeInterval(5))
        #expect(try store.rows().first?.id == a.id)
        #expect(try store.detail(id: a.id)?.pasteCount == 1)
    }

    @Test func representationOrderPreserved() throws {
        let store = try makeStore()
        let reps = [
            Representation(pbIndex: 0, uti: UTI.rtf, data: Data("{\\rtf1 x}".utf8)),
            Representation(pbIndex: 0, uti: UTI.plainText, data: Data("x".utf8)),
            Representation(pbIndex: 0, uti: UTI.html, data: Data("<b>x</b>".utf8)),
        ]
        let c = try #require(Classifier.classify(Snapshot(representations: reps, changeCount: 1, source: nil, date: Date())))
        let r = try store.ingest(c, source: nil)
        #expect(try store.representations(id: r.id).map(\.uti) == [UTI.rtf, UTI.plainText, UTI.html])
    }

    @Test func corruptDatabaseIsMovedAside() throws {
        let dir = tempDir()
        try Data(repeating: 0x42, count: 8192).write(to: dir.appendingPathComponent("clipstack.sqlite"))
        let (store, moved) = try Store.open(directory: dir)
        #expect(moved != nil)
        #expect(moved.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        try store.ingest(capture("после восстановления"), source: nil)
        #expect(try store.count() == 1)
    }

    @Test func notifiesObservers() throws {
        let store = try makeStore()
        let box = Box()
        store.observe { change in if case .ingested = change { box.set(1) } }
        try store.ingest(capture("x"), source: nil)
        #expect(box.get() == 1)
    }
}

@Suite struct CaptureProcessorTests {
    @Test func imageThumbnailWritten() throws {
        let store = try Store(directory: tempDir())
        let p = CaptureProcessor(store: store, settings: SettingsStore(url: nil))
        let png = makePNG(width: 1200, height: 800)
        let snap = Snapshot(representations: [Representation(pbIndex: 0, uti: UTI.png, data: png)],
                            changeCount: 1, source: nil, date: Date())
        let r = try #require(p.process(snap))
        let row = try #require(try store.row(id: r.id))
        #expect(row.kind == .image)
        #expect(store.blobs.hasThumb(row.hashHex))
        let thumb = try Data(contentsOf: store.blobs.thumbURL(row.hashHex))
        let size = try #require(ImageTools.pixelSize(thumb))
        #expect(max(size.width, size.height) == 640)
    }
}

@Suite struct FTSOrderingTests {
    /// Порционный поиск должен давать тот же результат, что и полная сортировка, включая «поднятые» старые элементы.
    @Test func chunkedSearchMatchesFullSort() throws {
        let store = try Store(directory: tempDir())
        let base = Date(timeIntervalSince1970: 1_000_000)
        var rng = BenchmarkData.RNG(state: 7)
        var batch: [(ClassifiedCapture, SourceApp?, Date)] = []
        for i in 0..<5_000 {
            let word = ["альфа", "бета", "гамма"].randomElement(using: &rng) ?? "альфа"
            batch.append((try capture("\(word) запись \(i)"), BenchmarkData.apps[i % 3], base.addingTimeInterval(Double(i))))
        }
        try store.ingest(batch, notify: false)
        // Поднимаем старые элементы: повторное копирование и вставка.
        for i in stride(from: 10, to: 3_000, by: 97) {
            let word = try store.rows(query: SearchQuery("запись \(i)"), limit: 1).first
            if let word { try store.markPasted([word.id], at: base.addingTimeInterval(10_000 + Double(i))) }
        }
        let apps = try store.apps()
        for filter in [ItemFilter.all, ItemFilter(appID: apps.first?.id), ItemFilter(kinds: [.text])] {
            for q in ["альфа", "запись", "бета запись"] {
                let fast = try store.rows(filter: filter, query: SearchQuery(q))
                let full = try store.pool.read { db -> [ItemRow] in
                    let (sql, args) = Store.buildQuery(filter: filter, query: SearchQuery(q), after: nil, limit: Store.pageSize)
                    return try Row.fetchAll(db, sql: sql, arguments: args).map(Store.decodeRow)
                }
                #expect(fast.map(\.id) == full.map(\.id), "\(q) \(filter)")
                // Вторая страница
                if let last = fast.last {
                    let fast2 = try store.rows(filter: filter, query: SearchQuery(q), after: PageCursor(last))
                    let full2 = try store.pool.read { db -> [ItemRow] in
                        let (sql, args) = Store.buildQuery(filter: filter, query: SearchQuery(q), after: PageCursor(last), limit: Store.pageSize)
                        return try Row.fetchAll(db, sql: sql, arguments: args).map(Store.decodeRow)
                    }
                    #expect(fast2.map(\.id) == full2.map(\.id), "page2 \(q) \(filter)")
                }
            }
        }
    }
}
