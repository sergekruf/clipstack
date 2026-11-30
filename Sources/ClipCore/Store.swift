import Foundation
import GRDB
import Synchronization

/// Политика очистки истории.
public struct RetentionPolicy: Sendable, Equatable {
    public var maxAge: TimeInterval?
    public var maxBytes: Int64?

    public init(maxAge: TimeInterval?, maxBytes: Int64?) {
        self.maxAge = maxAge
        self.maxBytes = maxBytes
    }
}

public enum IngestResult: Sendable, Equatable {
    case inserted(Int64)
    case bumped(Int64)

    public var id: Int64 {
        switch self {
        case .inserted(let id), .bumped(let id): id
        }
    }
}

public enum StoreChange: Sendable, Equatable {
    case ingested(IngestResult)
    case updated([Int64])
    case deleted([Int64])
    case listsChanged
    case reset
}

public struct StoreStats: Sendable, Equatable {
    public var itemCount: Int
    public var databaseBytes: Int64
    public var blobBytes: Int64
    public var thumbBytes: Int64
}

public struct CleanupReport: Sendable, Equatable {
    public var deletedItems: Int
    public var deletedBlobs: Int
    public var deletedThumbs: Int
}

public enum StoreError: Error, Sendable {
    case notFound
}

/// Хранилище истории: SQLite (GRDB, WAL) + файлы больших данных и миниатюр.
public final class Store: Sendable {
    /// Данные до этого размера лежат прямо в базе, больше — файлом в `blobs/`.
    public static let inlineLimit = 64 * 1024
    public static let pageSize = 200

    public let directory: URL
    public let databaseURL: URL
    public let blobs: BlobStore
    let pool: DatabasePool
    private let observers = Mutex<[UUID: @Sendable (StoreChange) -> Void]>([:])

    /// Открывает базу; при повреждении переименовывает её в `clipstack.corrupt-<дата>.sqlite` и создаёт новую.
    /// Возвращает хранилище и путь к отложенной повреждённой базе (если была).
    public static func open(directory: URL) throws -> (store: Store, recoveredFrom: URL?) {
        do {
            return (try Store(directory: directory), nil)
        } catch {
            let dbURL = directory.appendingPathComponent("clipstack.sqlite")
            guard FileManager.default.fileExists(atPath: dbURL.path), Store.looksCorrupt(dbURL, error: error) else {
                throw error
            }
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd-HHmmss"
            let moved = directory.appendingPathComponent("clipstack.corrupt-\(fmt.string(from: Date())).sqlite")
            let fm = FileManager.default
            try fm.moveItem(at: dbURL, to: moved)
            for suffix in ["-wal", "-shm"] {
                let side = URL(fileURLWithPath: dbURL.path + suffix)
                if fm.fileExists(atPath: side.path) {
                    try? fm.moveItem(at: side, to: URL(fileURLWithPath: moved.path + suffix))
                }
            }
            return (try Store(directory: directory), moved)
        }
    }

    static func looksCorrupt(_ url: URL, error: any Error) -> Bool {
        if let db = error as? DatabaseError,
           [ResultCode.SQLITE_CORRUPT, .SQLITE_NOTADB, .SQLITE_FORMAT].contains(db.resultCode.primaryResultCode) {
            return true
        }
        // Иначе — честная проверка целостности отдельным соединением.
        guard let queue = try? DatabaseQueue(path: url.path) else { return true }
        do {
            let result = try queue.read { db in try String.fetchOne(db, sql: "PRAGMA integrity_check") }
            return result != "ok"
        } catch {
            return true
        }
    }

    public init(directory: URL) throws {
        self.directory = directory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        databaseURL = directory.appendingPathComponent("clipstack.sqlite")
        blobs = try BlobStore(root: directory)

        var config = Configuration()
        config.label = "ClipStack"
        config.foreignKeysEnabled = true
        config.maximumReaderCount = 2
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            // Кэш страниц по 2 МБ на соединение — укладываемся в бюджет памяти простоя.
            try db.execute(sql: "PRAGMA cache_size = -2048")
            // Чтение через mmap: чистые страницы файла не считаются памятью процесса, поиск не страдает от малого кэша.
            try db.execute(sql: "PRAGMA mmap_size = 536870912")
        }
        pool = try DatabasePool(path: databaseURL.path, configuration: config)
        try Store.migrator.migrate(pool)
        // Ранняя проверка, что файл — действительно рабочая база.
        _ = try pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master") }
    }

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE app (
                  id        INTEGER PRIMARY KEY,
                  bundle_id TEXT NOT NULL UNIQUE,
                  name      TEXT NOT NULL
                );
                CREATE TABLE item (
                  id          INTEGER PRIMARY KEY,
                  kind        INTEGER NOT NULL,
                  hash        BLOB    NOT NULL UNIQUE,
                  text        TEXT,
                  preview     TEXT    NOT NULL,
                  title       TEXT,
                  has_rich    INTEGER NOT NULL DEFAULT 0,
                  byte_size   INTEGER NOT NULL,
                  width       INTEGER,
                  height      INTEGER,
                  app_id      INTEGER REFERENCES app(id),
                  created_at  REAL    NOT NULL,
                  sort_at     REAL    NOT NULL,
                  copy_count  INTEGER NOT NULL DEFAULT 1,
                  paste_count INTEGER NOT NULL DEFAULT 0,
                  pinned_at   REAL
                );
                CREATE INDEX item_sort      ON item(sort_at DESC);
                CREATE INDEX item_kind_sort ON item(kind, sort_at DESC);
                CREATE INDEX item_app_sort  ON item(app_id, sort_at DESC);
                CREATE INDEX item_pinned    ON item(pinned_at) WHERE pinned_at IS NOT NULL;

                CREATE TABLE representation (
                  item_id   INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                  pb_index  INTEGER NOT NULL,
                  uti       TEXT    NOT NULL,
                  data      BLOB,
                  blob_hash TEXT,
                  byte_size INTEGER NOT NULL,
                  ord       INTEGER NOT NULL DEFAULT 0,
                  PRIMARY KEY (item_id, pb_index, uti)
                ) WITHOUT ROWID;
                CREATE INDEX representation_blob ON representation(blob_hash) WHERE blob_hash IS NOT NULL;

                CREATE TABLE list (
                  id INTEGER PRIMARY KEY, name TEXT NOT NULL, color TEXT, sort_order INTEGER NOT NULL
                );
                CREATE TABLE list_item (
                  list_id INTEGER NOT NULL REFERENCES list(id) ON DELETE CASCADE,
                  item_id INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                  sort_order INTEGER NOT NULL,
                  PRIMARY KEY (list_id, item_id)
                ) WITHOUT ROWID;
                CREATE INDEX list_item_item ON list_item(item_id);

                CREATE VIRTUAL TABLE item_fts USING fts5(
                  text, title, content='item', content_rowid='id', tokenize='trigram'
                );
                CREATE TRIGGER item_fts_ai AFTER INSERT ON item BEGIN
                  INSERT INTO item_fts(rowid, text, title) VALUES (new.id, new.text, new.title);
                END;
                CREATE TRIGGER item_fts_ad AFTER DELETE ON item BEGIN
                  INSERT INTO item_fts(item_fts, rowid, text, title) VALUES ('delete', old.id, old.text, old.title);
                END;
                CREATE TRIGGER item_fts_au AFTER UPDATE OF text, title ON item BEGIN
                  INSERT INTO item_fts(item_fts, rowid, text, title) VALUES ('delete', old.id, old.text, old.title);
                  INSERT INTO item_fts(rowid, text, title) VALUES (new.id, new.text, new.title);
                END;
                """)
        }
        return m
    }

    // MARK: - Наблюдение

    @discardableResult
    public func observe(_ observer: @escaping @Sendable (StoreChange) -> Void) -> UUID {
        let id = UUID()
        observers.withLock { $0[id] = observer }
        return id
    }

    public func removeObserver(_ id: UUID) {
        _ = observers.withLock { $0.removeValue(forKey: id) }
    }

    private func notify(_ change: StoreChange) {
        let list = observers.withLock { Array($0.values) }
        for o in list { o(change) }
    }

    // MARK: - Запись захвата

    /// Пишет захваченные элементы одной транзакцией. Дубликат по хешу поднимается наверх.
    @discardableResult
    public func ingest(_ capture: ClassifiedCapture, source: SourceApp?, at date: Date = Date()) throws -> IngestResult {
        let results = try ingest([(capture, source, date)], notify: true)
        guard let first = results.first else { throw StoreError.notFound }
        return first
    }

    @discardableResult
    public func ingest(_ batch: [(ClassifiedCapture, SourceApp?, Date)], notify shouldNotify: Bool = true) throws -> [IngestResult] {
        // Большие данные — файлами до транзакции (идемпотентно по хешу).
        for (capture, _, _) in batch {
            for rep in capture.representations where rep.data.count > Store.inlineLimit {
                try blobs.writeBlob(rep.data, hash: Classifier.digest("", rep.data).hexString)
            }
        }
        let results: [IngestResult] = try pool.write { db in
            var out: [IngestResult] = []
            out.reserveCapacity(batch.count)
            for (capture, source, date) in batch {
                out.append(try Store.ingestOne(db, capture, source: source, at: date.timeIntervalSince1970))
            }
            return out
        }
        if shouldNotify {
            for r in results { notify(.ingested(r)) }
        }
        return results
    }

    private static func ingestOne(_ db: Database, _ c: ClassifiedCapture, source: SourceApp?, at ts: Double) throws -> IngestResult {
        var appID: Int64?
        if let source {
            appID = try Int64.fetchOne(db.cachedStatement(sql: """
                INSERT INTO app(bundle_id, name) VALUES (?, ?)
                ON CONFLICT(bundle_id) DO UPDATE SET name = excluded.name
                RETURNING id
                """), arguments: [source.bundleID, source.name])
        }
        let result: IngestResult
        if let existing = try Int64.fetchOne(db.cachedStatement(sql: "SELECT id FROM item WHERE hash = ?"),
                                             arguments: [c.hash]) {
            try db.cachedStatement(sql: """
                UPDATE item SET sort_at = ?, copy_count = copy_count + 1, app_id = coalesce(?, app_id),
                  has_rich = ?, byte_size = ?, width = coalesce(?, width), height = coalesce(?, height)
                WHERE id = ?
                """).execute(arguments: [ts, appID, c.hasRich, c.byteSize, c.width, c.height, existing])
            try db.cachedStatement(sql: "DELETE FROM representation WHERE item_id = ?").execute(arguments: [existing])
            result = .bumped(existing)
        } else {
            try db.cachedStatement(sql: """
                INSERT INTO item(kind, hash, text, preview, has_rich, byte_size, width, height, app_id, created_at, sort_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """).execute(arguments: [c.kind.rawValue, c.hash, c.text, c.preview, c.hasRich, c.byteSize,
                                         c.width, c.height, appID, ts, ts])
            result = .inserted(db.lastInsertedRowID)
        }
        let insertRep = try db.cachedStatement(sql: """
            INSERT OR REPLACE INTO representation(item_id, pb_index, uti, data, blob_hash, byte_size, ord) VALUES (?, ?, ?, ?, ?, ?, ?)
            """)
        for (ord, rep) in c.representations.enumerated() {
            if rep.data.count > Store.inlineLimit {
                let h = Classifier.digest("", rep.data).hexString
                try insertRep.execute(arguments: [result.id, rep.pbIndex, rep.uti, nil as Data?, h, rep.data.count, ord])
            } else {
                try insertRep.execute(arguments: [result.id, rep.pbIndex, rep.uti, rep.data, nil as String?, rep.data.count, ord])
            }
        }
        return result
    }

    // MARK: - Чтение списка

    static let rowColumns = "item.id, item.kind, item.preview, item.title, item.app_id, item.sort_at, item.width, item.height, item.pinned_at, item.hash"

    static func decodeRow(_ row: Row) -> ItemRow {
        ItemRow(id: row[0], kind: ItemKind(rawValue: row[1]) ?? .text, preview: row[2], title: row[3],
                appID: row[4], sortAt: row[5], width: row[6], height: row[7], pinnedAt: row[8],
                hash: row[9] ?? Data())
    }

    /// Страница истории: фильтр + (необязательный) поиск, ключевая постраничность по `(sort_at, id)`.
    public func rows(filter: ItemFilter = .all, query: SearchQuery = .none, after cursor: PageCursor? = nil,
                     limit: Int = Store.pageSize) throws -> [ItemRow] {
        try pool.read { db in try Store.fetchRows(db, filter: filter, query: query, after: cursor, limit: limit) }
    }

    static func fetchRows(_ db: Database, filter: ItemFilter, query: SearchQuery, after cursor: PageCursor?,
                          limit: Int) throws -> [ItemRow] {
        if case .fts(let phrase) = query, filter.listID == nil, !filter.pinnedOnly {
            return try ftsRows(db, phrase: phrase, filter: filter, after: cursor, limit: limit)
        }
        let (sql, args) = buildQuery(filter: filter, query: query, after: cursor, limit: limit)
        let statement = try db.cachedStatement(sql: sql)
        return try Row.fetchAll(statement, arguments: args).map(decodeRow)
    }

    /// Размер порции кандидатов FTS.
    static let ftsChunk = 1_000
    static let ftsMaxChunks = 8

    /// Поиск FTS с сортировкой по свежести без материализации всех совпадений.
    ///
    /// FTS5 умеет отдавать совпадения по убыванию rowid с LIMIT лениво. `id` растёт вместе с `created_at`,
    /// поэтому кандидаты из старших rowid — самые свежие, кроме «поднятых» (повторно скопированных или вставленных)
    /// старых элементов. Их добираем отдельно: всё, что свежее порога, но с id ниже просмотренных, проверяется
    /// точечным запросом к FTS по rowid. Результат совпадает с полной сортировкой.
    static func ftsRows(_ db: Database, phrase: String, filter: ItemFilter, after cursor: PageCursor?,
                        limit: Int) throws -> [ItemRow] {
        let (filterSQL, filterArgs) = filterClauses(filter, cursor: cursor)
        let candidates = try db.cachedStatement(sql: """
            SELECT rowid FROM item_fts WHERE item_fts MATCH ? AND rowid < ? ORDER BY rowid DESC LIMIT \(ftsChunk)
            """)
        // Сначала только (id, sort_at) — полные строки читаются лишь для итоговой страницы.
        var found: [Int64: Double] = [:]
        var lowest = Int64.max
        var exhausted = false
        var chunks = 0
        func collect(_ sql: String, _ args: [(any DatabaseValueConvertible)?]) throws {
            let cursor = try Row.fetchCursor(db, sql: sql, arguments: StatementArguments(args))
            while let r = try cursor.next() {
                found[r[0]] = r[1]
            }
        }
        while true {
            let ids = try Int64.fetchAll(candidates, arguments: [phrase, lowest])
            chunks += 1
            if let last = ids.last { lowest = last }
            if !ids.isEmpty {
                try collect("SELECT item.id, item.sort_at FROM item WHERE item.id IN (\(ids.map(String.init).joined(separator: ",")))"
                    + (filterSQL.isEmpty ? "" : " AND " + filterSQL), filterArgs)
            }
            if ids.count < ftsChunk { exhausted = true; break }
            if found.count >= limit { break }
            if chunks >= ftsMaxChunks { break }
        }
        if !exhausted && found.count < limit {
            // Очень избирательный фильтр при частом запросе — обычный запрос с полной выборкой.
            let (sql, args) = buildQuery(filter: filter, query: .fts(phrase: phrase), after: cursor, limit: limit)
            return try Row.fetchAll(db.cachedStatement(sql: sql), arguments: args).map(decodeRow)
        }
        func top() -> [(id: Int64, sortAt: Double)] {
            found.map { (id: $0.key, sortAt: $0.value) }.sorted { ($0.sortAt, $0.id) > ($1.sortAt, $1.id) }
        }
        var best = top()
        if !exhausted, best.count >= limit {
            let threshold = best[limit - 1].sortAt
            var sql = """
                SELECT item.id, item.sort_at FROM item WHERE item.sort_at >= ? AND item.id < ?
                AND EXISTS (SELECT 1 FROM item_fts WHERE item_fts MATCH ? AND item_fts.rowid = item.id)
                """
            if !filterSQL.isEmpty { sql += " AND " + filterSQL }
            try collect(sql, [threshold, lowest, phrase] + filterArgs)
            best = top()
        }
        let pageIDs = best.prefix(limit).map(\.id)
        guard !pageIDs.isEmpty else { return [] }
        let rows = try Row.fetchAll(db, sql: "SELECT \(rowColumns) FROM item WHERE item.id IN (\(pageIDs.map(String.init).joined(separator: ",")))")
            .map(decodeRow)
        let order = Dictionary(uniqueKeysWithValues: pageIDs.enumerated().map { ($1, $0) })
        return rows.sorted { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) }
    }

    /// Условия фильтра по виду, приложению и курсору (без списков и закреплённых).
    static func filterClauses(_ filter: ItemFilter, cursor: PageCursor?) -> (String, [(any DatabaseValueConvertible)?]) {
        var clauses: [String] = []
        var args: [(any DatabaseValueConvertible)?] = []
        if let kinds = filter.kinds, !kinds.isEmpty {
            clauses.append("item.kind IN (\(kinds.map { String($0.rawValue) }.sorted().joined(separator: ",")))")
        }
        if let appID = filter.appID {
            clauses.append("item.app_id = ?")
            args.append(appID)
        }
        if let cursor {
            clauses.append("(item.sort_at, item.id) < (?, ?)")
            args.append(cursor.sortAt)
            args.append(cursor.id)
        }
        return (clauses.joined(separator: " AND "), args)
    }

    static func plan(_ db: Database, filter: ItemFilter, query: SearchQuery) throws -> String {
        let (sql, args) = buildQuery(filter: filter, query: query, after: nil, limit: Store.pageSize)
        return try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: args)
            .map { (($0["detail"] as String?) ?? "") }.joined(separator: " | ")
    }

    static func buildQuery(filter: ItemFilter, query: SearchQuery, after cursor: PageCursor?,
                           limit: Int) -> (String, StatementArguments) {
        var clauses: [String] = []
        var args: [(any DatabaseValueConvertible)?] = []
        var from = "item"
        var order = "item.sort_at DESC, item.id DESC"
        var useCursor = true

        if let listID = filter.listID {
            from = "item JOIN list_item li ON li.item_id = item.id"
            clauses.append("li.list_id = ?")
            args.append(listID)
            order = "li.sort_order ASC"
            useCursor = false
        } else if filter.pinnedOnly {
            clauses.append("item.pinned_at IS NOT NULL")
            order = "item.pinned_at DESC, item.id DESC"
            useCursor = false
        }
        if let kinds = filter.kinds, !kinds.isEmpty {
            if kinds.count == 1, let k = kinds.first {
                clauses.append("item.kind = ?")
                args.append(k.rawValue)
            } else {
                // «+» не даёт планировщику взять индекс по виду: для частых видов выгоднее идти по item_sort без сортировки
                clauses.append("+item.kind IN (\(kinds.map { String($0.rawValue) }.sorted().joined(separator: ",")))")
            }
        }
        if let appID = filter.appID {
            clauses.append("item.app_id = ?")
            args.append(appID)
        }
        switch query {
        case .none:
            break
        case .fts(let phrase):
            clauses.append("item.id IN (SELECT rowid FROM item_fts WHERE item_fts MATCH ?)")
            args.append(phrase)
        case .short(let variants):
            // Порог по sort_at вместо списка id: обход item_sort по убыванию останавливается на LIMIT совпадений.
            clauses.append("""
                item.sort_at >= coalesce((SELECT sort_at FROM item ORDER BY sort_at DESC LIMIT 1 OFFSET \(SearchQuery.shortScanLimit - 1)), -1e18)
                """)
            var ors: [String] = []
            for v in variants {
                ors.append("instr(item.text, ?) > 0")
                ors.append("instr(item.title, ?) > 0")
                args.append(v)
                args.append(v)
            }
            if !ors.isEmpty { clauses.append("(" + ors.joined(separator: " OR ") + ")") }
        }
        if useCursor, let cursor {
            clauses.append("(item.sort_at, item.id) < (?, ?)")
            args.append(cursor.sortAt)
            args.append(cursor.id)
        }
        var sql = "SELECT \(rowColumns) FROM \(from)"
        if !clauses.isEmpty { sql += " WHERE " + clauses.joined(separator: " AND ") }
        sql += " ORDER BY \(order) LIMIT \(max(1, limit))"
        return (sql, StatementArguments(args))
    }

    public func row(id: Int64) throws -> ItemRow? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT \(Store.rowColumns) FROM item WHERE id = ?", arguments: [id]).map(Store.decodeRow)
        }
    }

    public func detail(id: Int64) throws -> ItemDetail? {
        try pool.read { db in
            guard let r = try Row.fetchOne(db, sql: """
                SELECT \(Store.rowColumns), item.text, item.has_rich, item.byte_size, item.created_at,
                       item.copy_count, item.paste_count, app.name, app.bundle_id
                FROM item LEFT JOIN app ON app.id = item.app_id WHERE item.id = ?
                """, arguments: [id]) else { return nil }
            return ItemDetail(row: Store.decodeRow(r), text: r[10], hasRich: r[11], byteSize: r[12], createdAt: r[13],
                              copyCount: r[14], pasteCount: r[15], appName: r[16], appBundleID: r[17])
        }
    }

    /// Все представления элемента в исходном порядке; большие данные читаются из файлов.
    public func representations(id: Int64) throws -> [Representation] {
        let raw: [(Int, String, Data?, String?)] = try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT pb_index, uti, data, blob_hash FROM representation WHERE item_id = ? ORDER BY pb_index, ord
                """, arguments: [id]).map { ($0[0], $0[1], $0[2], $0[3]) }
        }
        return raw.compactMap { pbIndex, uti, data, blobHash in
            if let data { return Representation(pbIndex: pbIndex, uti: uti, data: data) }
            if let blobHash, let d = blobs.readBlob(blobHash) { return Representation(pbIndex: pbIndex, uti: uti, data: d) }
            return nil
        }
    }

    public func apps() throws -> [AppInfo] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT app.id, app.bundle_id, app.name FROM app
                WHERE EXISTS (SELECT 1 FROM item WHERE item.app_id = app.id)
                ORDER BY app.name COLLATE NOCASE
                """).map { AppInfo(id: $0[0], bundleID: $0[1], name: $0[2]) }
        }
    }

    public func appsByID() throws -> [Int64: AppInfo] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, bundle_id, name FROM app").reduce(into: [:]) { acc, r in
                let info = AppInfo(id: r[0], bundleID: r[1], name: r[2])
                acc[info.id] = info
            }
        }
    }

    public func count() throws -> Int {
        try pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM item") ?? 0 }
    }

    // MARK: - Изменения

    public func markPasted(_ ids: [Int64], at date: Date = Date()) throws {
        guard !ids.isEmpty else { return }
        try pool.write { db in
            let st = try db.cachedStatement(sql: "UPDATE item SET paste_count = paste_count + 1, sort_at = ? WHERE id = ?")
            // Последний вставленный оказывается выше всех.
            for (i, id) in ids.enumerated() {
                try st.execute(arguments: [date.timeIntervalSince1970 + Double(i) * 1e-6, id])
            }
        }
        notify(.updated(ids))
    }

    public func setPinned(_ id: Int64, _ pinned: Bool, at date: Date = Date()) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE item SET pinned_at = ? WHERE id = ?",
                           arguments: [pinned ? date.timeIntervalSince1970 : nil, id])
        }
        notify(.updated([id]))
    }

    public func setTitle(_ id: Int64, _ title: String?) throws {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        try pool.write { db in
            try db.execute(sql: "UPDATE item SET title = ? WHERE id = ?", arguments: [t?.isEmpty == false ? t : nil, id])
        }
        notify(.updated([id]))
    }

    public func delete(_ ids: [Int64]) throws {
        guard !ids.isEmpty else { return }
        let hashes: [(String, [String])] = try pool.write { db in
            var out: [(String, [String])] = []
            for id in ids {
                let h = try Data.fetchOne(db, sql: "SELECT hash FROM item WHERE id = ?", arguments: [id])
                let b = try String.fetchAll(db, sql: "SELECT blob_hash FROM representation WHERE item_id = ? AND blob_hash IS NOT NULL",
                                            arguments: [id])
                try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [id])
                if let h { out.append((h.hexString, b)) }
            }
            return out
        }
        try releaseFiles(thumbs: hashes.map(\.0), blobs: hashes.flatMap(\.1))
        notify(.deleted(ids))
    }

    /// Удаляет файлы, на которые больше нет ссылок.
    private func releaseFiles(thumbs: [String], blobs blobHashes: [String]) throws {
        guard !thumbs.isEmpty || !blobHashes.isEmpty else { return }
        let stillUsed: Set<String> = try pool.read { db in
            var used = Set<String>()
            for h in Set(blobHashes) where try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM representation WHERE blob_hash = ?)",
                                                              arguments: [h]) ?? false {
                used.insert(h)
            }
            return used
        }
        for h in Set(blobHashes) where !stillUsed.contains(h) { blobs.removeBlob(h) }
        for t in thumbs { blobs.removeThumb(t) }
    }

    /// Очищает историю, кроме закреплённых и состоящих в списках.
    public func clearHistory() throws {
        _ = try pool.write { db in
            try db.execute(sql: """
                DELETE FROM item WHERE pinned_at IS NULL AND NOT EXISTS (SELECT 1 FROM list_item WHERE item_id = item.id)
                """)
        }
        _ = try collectGarbage()
        notify(.reset)
    }

    // MARK: - Списки

    public func lists() throws -> [ListInfo] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, name, color, sort_order FROM list ORDER BY sort_order, id")
                .map { ListInfo(id: $0[0], name: $0[1], color: $0[2], sortOrder: $0[3]) }
        }
    }

    @discardableResult
    public func createList(name: String, color: String? = nil) throws -> Int64 {
        let id: Int64 = try pool.write { db in
            let next = try Int.fetchOne(db, sql: "SELECT coalesce(max(sort_order), 0) + 1 FROM list") ?? 1
            try db.execute(sql: "INSERT INTO list(name, color, sort_order) VALUES (?, ?, ?)", arguments: [name, color, next])
            return db.lastInsertedRowID
        }
        notify(.listsChanged)
        return id
    }

    public func renameList(_ id: Int64, name: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE list SET name = ? WHERE id = ?", arguments: [name, id]) }
        notify(.listsChanged)
    }

    public func deleteList(_ id: Int64) throws {
        try pool.write { db in try db.execute(sql: "DELETE FROM list WHERE id = ?", arguments: [id]) }
        notify(.listsChanged)
    }

    /// Добавляет элементы в конец списка (уже состоящие — пропускаются).
    public func addToList(_ listID: Int64, items: [Int64]) throws {
        try pool.write { db in
            var next = try Int.fetchOne(db, sql: "SELECT coalesce(max(sort_order), 0) + 1 FROM list_item WHERE list_id = ?",
                                        arguments: [listID]) ?? 1
            for id in items {
                try db.execute(sql: "INSERT OR IGNORE INTO list_item(list_id, item_id, sort_order) VALUES (?, ?, ?)",
                               arguments: [listID, id, next])
                next += 1
            }
        }
        notify(.listsChanged)
    }

    public func removeFromList(_ listID: Int64, items: [Int64]) throws {
        try pool.write { db in
            for id in items {
                try db.execute(sql: "DELETE FROM list_item WHERE list_id = ? AND item_id = ?", arguments: [listID, id])
            }
        }
        notify(.listsChanged)
    }

    /// Задаёт ручной порядок списка (элементы, не упомянутые в `orderedItems`, идут следом в прежнем порядке).
    public func reorderList(_ listID: Int64, orderedItems: [Int64]) throws {
        try pool.write { db in
            let current = try Int64.fetchAll(db, sql: "SELECT item_id FROM list_item WHERE list_id = ? ORDER BY sort_order",
                                             arguments: [listID])
            let mentioned = Set(orderedItems)
            let final = orderedItems.filter { current.contains($0) } + current.filter { !mentioned.contains($0) }
            for (i, id) in final.enumerated() {
                try db.execute(sql: "UPDATE list_item SET sort_order = ? WHERE list_id = ? AND item_id = ?",
                               arguments: [i + 1, listID, id])
            }
        }
        notify(.listsChanged)
    }

    public func listIDs(containing itemID: Int64) throws -> Set<Int64> {
        try pool.read { db in
            Set(try Int64.fetchAll(db, sql: "SELECT list_id FROM list_item WHERE item_id = ?", arguments: [itemID]))
        }
    }

    // MARK: - Очистка

    /// Удаляет старые элементы по сроку и по суммарному размеру. Закреплённые и элементы списков не трогаются.
    @discardableResult
    public func cleanup(policy: RetentionPolicy, now: Date = Date()) throws -> CleanupReport {
        let deleted: Int = try pool.write { db in
            var count = 0
            let protected = "pinned_at IS NULL AND NOT EXISTS (SELECT 1 FROM list_item WHERE item_id = item.id)"
            if let age = policy.maxAge {
                try db.execute(sql: "DELETE FROM item WHERE sort_at < ? AND \(protected)",
                               arguments: [now.timeIntervalSince1970 - age])
                count += db.changesCount
            }
            if let maxBytes = policy.maxBytes {
                var total = try Int64.fetchOne(db, sql: "SELECT coalesce(sum(byte_size), 0) FROM item") ?? 0
                if total > maxBytes {
                    let candidates = try Row.fetchAll(db, sql: "SELECT id, byte_size FROM item WHERE \(protected) ORDER BY sort_at ASC")
                    let del = try db.cachedStatement(sql: "DELETE FROM item WHERE id = ?")
                    for r in candidates {
                        guard total > maxBytes else { break }
                        let id: Int64 = r[0]
                        let size: Int64 = r[1]
                        try del.execute(arguments: [id])
                        total -= size
                        count += 1
                    }
                }
            }
            return count
        }
        let gc = try collectGarbage()
        if deleted > 0 { notify(.reset) }
        return CleanupReport(deletedItems: deleted, deletedBlobs: gc.deletedBlobs, deletedThumbs: gc.deletedThumbs)
    }

    /// Сборка мусора: файлы в `blobs/` и `thumbs/`, на которые нет ссылок из базы.
    @discardableResult
    public func collectGarbage() throws -> CleanupReport {
        let (usedBlobs, usedThumbs): (Set<String>, Set<String>) = try pool.read { db in
            let b = Set(try String.fetchAll(db, sql: "SELECT DISTINCT blob_hash FROM representation WHERE blob_hash IS NOT NULL"))
            let t = Set(try Data.fetchAll(db, sql: "SELECT hash FROM item WHERE kind IN (2, 3)").map(\.hexString))
            return (b, t)
        }
        var deletedBlobs = 0
        var deletedThumbs = 0
        for h in blobs.allBlobHashes() where !usedBlobs.contains(h) {
            blobs.removeBlob(h)
            deletedBlobs += 1
        }
        for h in blobs.allThumbHashes() where !usedThumbs.contains(h) {
            blobs.removeThumb(h)
            deletedThumbs += 1
        }
        return CleanupReport(deletedItems: 0, deletedBlobs: deletedBlobs, deletedThumbs: deletedThumbs)
    }

    // MARK: - Переклассификация

    /// Элементы-файлы, у которых есть данные картинки (сохранены до исправления классификатора).
    public func fileItemsWithImageData() throws -> [Int64] {
        try pool.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT item.id FROM item WHERE item.kind = 3 AND EXISTS (
                  SELECT 1 FROM representation r WHERE r.item_id = item.id
                  AND r.uti IN ('public.png', 'public.tiff', 'public.jpeg', 'public.heic', 'public.gif'))
                """)
        }
    }

    /// Обновляет вид, хеш и поля элемента по новой классификации. Если такой хеш уже есть — элемент-дубликат удаляется.
    public func applyClassification(_ id: Int64, _ c: ClassifiedCapture) throws {
        let duplicate: Bool = try pool.write { db in
            if try Int64.fetchOne(db, sql: "SELECT id FROM item WHERE hash = ? AND id != ?", arguments: [c.hash, id]) != nil {
                try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [id])
                return true
            }
            try db.execute(sql: """
                UPDATE item SET kind = ?, hash = ?, text = ?, preview = ?, width = ?, height = ? WHERE id = ?
                """, arguments: [c.kind.rawValue, c.hash, c.text, c.preview, c.width, c.height, id])
            return false
        }
        notify(duplicate ? .deleted([id]) : .updated([id]))
    }

    // MARK: - Диагностика

    /// Освобождает кэши SQLite (вызывается в простое).
    public func releaseMemory() {
        pool.releaseMemory()
    }

    public func stats() throws -> StoreStats {
        let count = try self.count()
        let fm = FileManager.default
        var dbBytes: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            let attrs = try? fm.attributesOfItem(atPath: databaseURL.path + suffix)
            dbBytes += (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return StoreStats(itemCount: count, databaseBytes: dbBytes,
                          blobBytes: blobs.directorySize(blobs.blobsURL),
                          thumbBytes: blobs.directorySize(blobs.thumbsURL))
    }

    /// План запроса SQLite (для тестов производительности).
    public func queryPlan(filter: ItemFilter, query: SearchQuery) throws -> String {
        try pool.read { db in try Store.plan(db, filter: filter, query: query) }
    }
}
