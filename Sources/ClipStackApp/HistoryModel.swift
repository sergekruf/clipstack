import AppKit
import ClipCore
import ClipSystem

/// Состояние панели истории: выборка, поиск, курсор и упорядоченные отметки.
@MainActor
final class HistoryModel {
    enum KindFilter: Int, CaseIterable {
        case all, text, links, images, files, pinned

        var title: String {
            switch self {
            case .all: "Все"
            case .text: "Текст"
            case .links: "Ссылки"
            case .images: "Картинки"
            case .files: "Файлы"
            case .pinned: "📌"
            }
        }

        var kinds: Set<ItemKind>? {
            switch self {
            case .all, .pinned: nil
            case .text: [.text, .color]
            case .links: [.link]
            case .images: [.image]
            case .files: [.file]
            }
        }
    }

    let store: Store
    private(set) var rows: [ItemRow] = []
    private(set) var marks: [Int64] = []
    private(set) var cursor: Int = 0
    private(set) var hasMore = false
    private(set) var apps: [Int64: AppInfo] = [:]
    private(set) var appList: [AppInfo] = []
    private(set) var lists: [ListInfo] = []

    var kindFilter: KindFilter = .all
    var appFilter: Int64?
    var listFilter: Int64?
    private(set) var queryText = ""

    /// Первая страница ленты всегда в памяти — панель открывается без запроса к базе.
    private var firstPage: [ItemRow] = []
    private var generation = 0
    private var loadingMore = false

    /// Вызывается после смены строк (полная перезагрузка таблицы).
    var onRowsChanged: ((_ reason: ChangeReason) -> Void)?
    /// Вызывается при смене отметок/курсора без смены строк.
    var onMarksChanged: (() -> Void)?
    var onMetaChanged: (() -> Void)?
    /// Для замеров: новая строка показана в открытой панели.
    var onVisibleCapture: ((String) -> Void)?

    enum ChangeReason { case reload, append, capture, search(startedAt: UInt64) }

    init(store: Store) {
        self.store = store
    }

    var filter: ItemFilter {
        ItemFilter(kinds: kindFilter.kinds, appID: appFilter, pinnedOnly: kindFilter == .pinned, listID: listFilter)
    }

    var isDefaultView: Bool { filter.isAll && queryText.trimmingCharacters(in: .whitespaces).isEmpty }

    // MARK: - Загрузка

    /// Начальная загрузка (при запуске, вне главного потока).
    func bootstrap() {
        let store = self.store
        Task.detached(priority: .userInitiated) {
            let page = (try? store.rows()) ?? []
            let apps = (try? store.appsByID()) ?? [:]
            let appList = (try? store.apps()) ?? []
            let lists = (try? store.lists()) ?? []
            // Прогрев страниц SQLite для поиска: первый символ иначе ищется по холодному кэшу.
            _ = try? store.rows(query: SearchQuery("а"))
            _ = try? store.rows(query: SearchQuery("при"))
            await MainActor.run {
                self.firstPage = page
                self.apps = apps
                self.appList = appList
                self.lists = lists
                if self.isDefaultView { self.apply(page, reason: .reload) }
                self.onMetaChanged?()
            }
        }
    }

    /// Сброс к ленте при открытии панели: строки берутся из кэша мгновенно.
    func resetForShow() {
        let unchanged = isDefaultView && marks.isEmpty && rows == firstPage
        queryText = ""
        kindFilter = .all
        appFilter = nil
        listFilter = nil
        marks = []
        markedCache = [:]
        generation += 1
        if unchanged {
            // Лента уже показана (обновлялась при захвате, пока панель была скрыта) — только курсор наверх.
            if cursor != 0 { cursor = 0; onMarksChanged?() }
            return
        }
        apply(firstPage, reason: .reload)
    }

    func setQuery(_ text: String, startedAt: UInt64 = Metrics.now()) {
        guard text != queryText else { return }
        queryText = text
        reload(reason: .search(startedAt: startedAt))
    }

    func reload(reason: ChangeReason = .reload) {
        generation += 1
        let g = generation
        if isDefaultView {
            apply(firstPage, reason: reason)
            return
        }
        let store = self.store
        let filter = self.filter
        let query = SearchQuery(queryText)
        // Каждый новый символ отменяет предыдущий запрос: устаревший результат отбрасывается по поколению.
        Task.detached(priority: .userInitiated) {
            let rows = (try? store.rows(filter: filter, query: query)) ?? []
            await MainActor.run {
                guard g == self.generation else { return }
                self.apply(rows, reason: reason)
            }
        }
    }

    private func apply(_ newRows: [ItemRow], reason: ChangeReason) {
        let previousID = rows.indices.contains(cursor) ? rows[cursor].id : nil
        rows = newRows
        hasMore = newRows.count >= Store.pageSize && listFilter == nil && kindFilter != .pinned
        switch reason {
        case .capture:
            if let previousID, let i = rows.firstIndex(where: { $0.id == previousID }), cursor != 0 { cursor = i } else { cursor = 0 }
        default:
            cursor = 0
        }
        if !rows.isEmpty { cursor = min(cursor, rows.count - 1) } else { cursor = 0 }
        if case .append = reason {} else { anchor = nil }
        onRowsChanged?(reason)
    }

    func loadMoreIfNeeded(visibleRow: Int) {
        guard hasMore, !loadingMore, visibleRow >= rows.count - 40, let last = rows.last else { return }
        loadingMore = true
        let g = generation
        let store = self.store
        let filter = self.filter
        let query = SearchQuery(queryText)
        let cursor = PageCursor(last)
        Task.detached(priority: .userInitiated) {
            let more = (try? store.rows(filter: filter, query: query, after: cursor)) ?? []
            await MainActor.run {
                self.loadingMore = false
                guard g == self.generation else { return }
                self.hasMore = more.count >= Store.pageSize
                let known = Set(self.rows.map(\.id))
                self.rows += more.filter { !known.contains($0.id) }
                self.onRowsChanged?(.append)
            }
        }
    }

    /// Изменение в базе (с любой очереди): обновляем кэш первой страницы и, если надо, текущий вид.
    nonisolated func storeChanged(_ change: StoreChange) {
        let store = self.store
        let page = (try? store.rows()) ?? []
        let needsMeta: Bool
        switch change {
        case .ingested(.inserted), .listsChanged, .reset, .deleted: needsMeta = true
        default: needsMeta = false
        }
        let apps = needsMeta ? ((try? store.appsByID()) ?? [:]) : nil
        let appList = needsMeta ? ((try? store.apps()) ?? []) : nil
        let lists = needsMeta ? ((try? store.lists()) ?? []) : nil
        Task { @MainActor in
            self.firstPage = page
            if let apps { self.apps = apps }
            if let appList { self.appList = appList }
            if let lists { self.lists = lists }
            if needsMeta { self.onMetaChanged?() }
            let liveIDs: Set<Int64>?
            if case .deleted(let ids) = change { liveIDs = Set(self.rows.map(\.id)).subtracting(ids) } else { liveIDs = nil }
            if let liveIDs { self.marks.removeAll { !liveIDs.contains($0) } }
            if self.isDefaultView {
                self.generation += 1
                self.apply(page, reason: .capture)
            } else {
                self.reload(reason: .capture)
            }
        }
    }

    // MARK: - Курсор и отметки

    var cursorRow: ItemRow? { rows.indices.contains(cursor) ? rows[cursor] : nil }

    /// Опорная строка для ⇧‑клика.
    private(set) var anchor: Int?

    func moveCursor(_ delta: Int) {
        guard !rows.isEmpty else { return }
        cursor = max(0, min(rows.count - 1, cursor + delta))
        anchor = cursor
        onMarksChanged?()
    }

    /// Клик: выбрана только эта строка (для просмотра), отметки сняты.
    func selectOnly(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        marks = []
        cursor = index
        anchor = index
        onMarksChanged?()
    }

    /// ⌘‑клик: добавить строку в набор или убрать. Если набора ещё нет, в него сначала попадает выбранная строка.
    func commandToggle(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        let id = rows[index].id
        if marks.isEmpty, cursor != index, rows.indices.contains(cursor) {
            mark(rows[cursor].id)
        }
        if let i = marks.firstIndex(of: id) { marks.remove(at: i) } else { mark(id) }
        cursor = index
        anchor = index
        onMarksChanged?()
    }

    /// ⇧‑клик: отмечен весь интервал от опорной строки до нажатой (сверху вниз).
    func markRange(to index: Int) {
        guard rows.indices.contains(index) else { return }
        let from = anchor.flatMap { rows.indices.contains($0) ? $0 : nil } ?? cursor
        marks = []
        for i in min(from, index)...max(from, index) { mark(rows[i].id) }
        cursor = index
        anchor = from
        onMarksChanged?()
    }

    func setCursor(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        cursor = index
        onMarksChanged?()
    }

    func markNumber(for id: Int64) -> Int? {
        marks.firstIndex(of: id).map { $0 + 1 }
    }

    func toggleMark(_ id: Int64) {
        if let i = marks.firstIndex(of: id) { marks.remove(at: i) } else { mark(id) }
        onMarksChanged?()
    }

    func mark(_ id: Int64) {
        if !marks.contains(id) { marks.append(id) }
        if let r = row(id: id) { markedCache[id] = r }
    }

    func unmark(_ id: Int64) {
        marks.removeAll { $0 == id }
        onMarksChanged?()
    }

    /// Tab: отметить строку под курсором и перейти на следующую.
    func markCursorAndAdvance() {
        guard let row = cursorRow else { return }
        mark(row.id)
        cursor = min(rows.count - 1, cursor + 1)
        onMarksChanged?()
    }

    /// ⇧↑/⇧↓: расширить отметку диапазоном.
    func extendMark(_ delta: Int) {
        guard let row = cursorRow else { return }
        mark(row.id)
        let next = max(0, min(rows.count - 1, cursor + delta))
        cursor = next
        mark(rows[next].id)
        onMarksChanged?()
    }

    func clearMarks() {
        marks = []
        onMarksChanged?()
    }

    func row(id: Int64) -> ItemRow? { rows.first { $0.id == id } }

    /// Что вставлять по Enter: отмеченные по порядку, иначе строка под курсором.
    func pasteCandidates() -> [PasteCandidate] {
        if !marks.isEmpty {
            return markedRows().map { PasteCandidate(id: $0.id, kind: $0.kind) }
        }
        return cursorRow.map { [PasteCandidate(id: $0.id, kind: $0.kind)] } ?? []
    }

    /// Отмеченные строки по порядку (отметки переживают смену поиска и фильтра).
    func markedRows() -> [ItemRow] {
        marks.compactMap { id in row(id: id) ?? markedCache[id] }
    }

    private var markedCache: [Int64: ItemRow] = [:]
}
