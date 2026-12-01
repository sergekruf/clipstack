import AppKit
import ClipCore
import ClipSystem
import Quartz

/// Неактивирующая панель: целевое приложение остаётся активным, но панель принимает ввод.
final class HistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    weak var quickLook: QuickLookController?

    // Панель — контроллер системного Quick Look (ищется по цепочке ответчиков).
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = quickLook
            panel.delegate = quickLook
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }
}

/// Таблица не забирает фокус у поля поиска.
final class PassiveTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
}

/// Тип перетаскивания элементов истории внутри панели.
extension NSPasteboard.PasteboardType {
    static let clipItemIDs = NSPasteboard.PasteboardType("local.clipstack.item-ids")
}

/// Кнопка списка, на которую можно перетащить элементы.
final class ListChip: NSButton {
    var listID: Int64 = 0
    var onDrop: ((Int64, [Int64]) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.clipItemIDs])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        highlight(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        highlight(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        highlight(false)
        guard let s = sender.draggingPasteboard.string(forType: .clipItemIDs) else { return false }
        let ids = s.split(separator: ",").compactMap { Int64($0) }
        onDrop?(listID, ids)
        return !ids.isEmpty
    }
}

@MainActor
final class PanelController: NSObject {
    let panel: HistoryPanel
    let model: HistoryModel
    private let store: Store

    /// Вставка/копирование — выполняет AppDelegate через PasteExecutor.
    var onPaste: ((PasteExecutor.Request) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    /// Рамка значка ClipStack в строке меню (в координатах экрана) — панель открывается под ним.
    var statusItemFrame: (() -> NSRect?)?

    private let root = PanelRootView()
    private let searchIcon = NSImageView()
    let searchField = NSTextField()
    private let pasteButton = NSButton(title: "Вставить", target: nil, action: nil)
    private let kindControl = NSSegmentedControl()
    private let chipsStack = NSStackView()
    private let listMenuButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let appPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scroll = NSScrollView()
    let table = PassiveTableView()
    let quickLook = QuickLookController()
    /// Пользователь выбирает строки (клик, стрелки), а не печатает: пробел открывает предпросмотр.
    private var browsing = true
    private let footerLeft = NSTextField(labelWithString: "")
    private let footerRight = NSTextField(labelWithString: "пробел — просмотр · ⌘клик — отметить")
    private let emptyLabel = NSTextField(labelWithString: "")
    private var keyMonitor: Any?
    private var pendingShowStart: UInt64?
    private var chipsStale = true

    init(store: Store, model: HistoryModel) {
        self.store = store
        self.model = model
        panel = HistoryPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 520),
                             styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        super.init()
        configurePanel()
        configureViews()
        model.onRowsChanged = { [weak self] reason in self?.rowsChanged(reason) }
        model.onMarksChanged = { [weak self] in self?.marksChanged() }
        model.onMetaChanged = { [weak self] in self?.rebuildMeta() }
    }

    // MARK: - Окно

    private func configurePanel() {
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 400, height: 360)
        // Размер, который пользователь задал мышью, сохраняется между запусками; положение — всегда у значка.
        panel.setFrameAutosaveName("ClipStackHistoryPanelNarrow")
        panel.delegate = self
        panel.animationBehavior = .none
        // Цепочку фокуса не пересчитываем: в панели фокус всегда в поле поиска (иначе — раскладка каждой строки).
        panel.autorecalculatesKeyViewLoop = false
        panel.isReleasedWhenClosed = false

        if ProcessInfo.processInfo.environment["CLIPSTACK_NO_GLASS"] == "1" {
            let v = NSVisualEffectView()
            v.material = .hudWindow
            v.state = .active
            v.wantsLayer = true
            v.layer?.cornerRadius = 20
            v.layer?.masksToBounds = true
            v.addSubview(root)
            root.autoresizingMask = [.width, .height]
            panel.contentView = v
            root.frame = v.bounds
        } else {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 20
            glass.contentView = root
            panel.contentView = glass
        }
    }

    private func configureViews() {
        root.controller = self
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchIcon.contentTintColor = .secondaryLabelColor
        searchIcon.symbolConfiguration = .init(pointSize: 17, weight: .medium)

        searchField.placeholderString = "Поиск…"
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 20)
        searchField.delegate = self
        searchField.cell?.usesSingleLineMode = true
        searchField.cell?.isScrollable = true

        pasteButton.bezelStyle = .push
        pasteButton.target = self
        pasteButton.action = #selector(pasteButtonClicked)
        pasteButton.refusesFirstResponder = true
        pasteButton.keyEquivalent = ""

        kindControl.segmentCount = HistoryModel.KindFilter.allCases.count
        for k in HistoryModel.KindFilter.allCases {
            kindControl.setLabel(k.title, forSegment: k.rawValue)
            kindControl.setWidth(0, forSegment: k.rawValue)
        }
        kindControl.trackingMode = .selectOne
        kindControl.selectedSegment = 0
        kindControl.segmentStyle = .automatic
        kindControl.controlSize = .small
        kindControl.target = self
        kindControl.action = #selector(kindChanged)
        kindControl.refusesFirstResponder = true

        chipsStack.orientation = .horizontal
        chipsStack.spacing = 4

        listMenuButton.controlSize = .small
        listMenuButton.bezelStyle = .push
        listMenuButton.refusesFirstResponder = true
        listMenuButton.menu?.delegate = self

        appPopup.controlSize = .small
        appPopup.refusesFirstResponder = true
        appPopup.target = self
        appPopup.action = #selector(appChanged)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.doubleAction = #selector(rowDoubleClicked)
        table.usesAutomaticRowHeights = false
        table.registerForDraggedTypes([.clipItemIDs])
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)

        panel.quickLook = quickLook
        quickLook.onMove = { [weak self] delta in
            self?.model.moveCursor(delta)
            self?.reloadQuickLook()
        }
        quickLook.onClose = { [weak self] in
            guard let self, self.panel.isVisible else { return }
            self.panel.makeKey()
            self.panel.makeFirstResponder(self.searchField)
        }

        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.font = .systemFont(ofSize: 14)
        emptyLabel.isHidden = true

        footerLeft.font = .systemFont(ofSize: 11)
        footerLeft.textColor = .secondaryLabelColor
        footerLeft.lineBreakMode = .byTruncatingTail
        footerRight.font = .systemFont(ofSize: 11)
        footerRight.textColor = .tertiaryLabelColor
        footerRight.alignment = .right
        footerRight.lineBreakMode = .byTruncatingHead

        for v in [searchIcon, searchField, pasteButton, kindControl, chipsStack, listMenuButton, appPopup, scroll,
                  footerLeft, footerRight, emptyLabel] as [NSView] {
            root.addSubview(v)
        }
        rebuildMeta()
        updatePasteButton()
    }

    func layoutViews(in bounds: NSRect) {
        let pad: CGFloat = 12
        let w = bounds.width, h = bounds.height
        let searchH: CGFloat = 36
        var y = h - pad - searchH
        searchIcon.frame = NSRect(x: pad + 2, y: y + 7, width: 22, height: 22)
        let buttonW: CGFloat = 104
        pasteButton.frame = NSRect(x: w - pad - buttonW, y: y + 4, width: buttonW, height: 28)
        searchField.frame = NSRect(x: pad + 32, y: y + 5, width: w - pad * 2 - 32 - buttonW - 8, height: 26)
        // Строка видов
        y -= 30
        kindControl.frame = NSRect(x: pad, y: y + 3, width: min(kindControl.fittingSize.width, w - pad * 2), height: 22)
        // Строка списков и приложений
        y -= 28
        let appW: CGFloat = min(170, w * 0.4), listW: CGFloat = 86
        appPopup.frame = NSRect(x: w - pad - appW, y: y + 1, width: appW, height: 24)
        listMenuButton.frame = NSRect(x: appPopup.frame.minX - 6 - listW, y: y + 1, width: listW, height: 24)
        chipsStack.frame = NSRect(x: pad, y: y + 2, width: max(0, listMenuButton.frame.minX - 8 - pad), height: 24)
        let footerH: CGFloat = 26
        footerLeft.frame = NSRect(x: pad, y: 7, width: w * 0.48 - pad, height: 16)
        footerRight.frame = NSRect(x: w * 0.48, y: 7, width: w * 0.52 - pad, height: 16)
        let bodyTop = y - 4
        let bodyBottom = footerH + 4
        scroll.frame = NSRect(x: 0, y: bodyBottom, width: w, height: bodyTop - bodyBottom)
        emptyLabel.frame = NSRect(x: 0, y: (bodyTop + bodyBottom) / 2 - 10, width: w, height: 20)
    }


    // MARK: - Показ и скрытие

    var isVisible: Bool { panel.isVisible }

    func toggle(startedAt: UInt64 = Metrics.now()) {
        if panel.isVisible { hide() } else { show(startedAt: startedAt) }
    }

    func show(startedAt: UInt64 = Metrics.now()) {
        let signpost = Metrics.signposter.beginInterval("panel.show")
        var t = Metrics.now()
        func lap(_ name: String) { Metrics.shared.record("show." + name, Metrics.ms(since: t)); t = Metrics.now() }
        model.resetForShow()
        browsing = true
        lap("reset")
        searchField.stringValue = ""
        kindControl.selectedSegment = 0
        appPopup.selectItem(at: 0)
        if chipsStale { rebuildChips() }
        lap("controls")
        positionUnderStatusItem()
        installKeyMonitor()
        panel.orderFrontRegardless()
        lap("orderFront")
        panel.makeKey()
        panel.makeFirstResponder(searchField)
        lap("makeKey")
        panel.displayIfNeeded()
        lap("display")
        onVisibilityChanged?(true)
        Metrics.signposter.endInterval("panel.show", signpost)
        Metrics.shared.record("hotkey→panel", Metrics.ms(since: startedAt))
    }

    /// Под значком в строке меню; если значок не виден (спрятан за вырезом или другим менеджером строки меню) —
    /// в правом верхнем углу экрана с курсором.
    private func positionUnderStatusItem() {
        let size = panel.frame.size
        let anchor = statusItemFrame?().flatMap { $0.width > 0 ? $0 : nil }
        let screen = anchor.flatMap { a in NSScreen.screens.first { $0.frame.intersects(a) } }
            ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        var x: CGFloat
        if let a = anchor, vf.minX...vf.maxX ~= a.midX {
            x = a.midX - size.width / 2
        } else {
            x = vf.maxX - size.width - 12
        }
        x = min(max(x, vf.minX + 8), vf.maxX - size.width - 8)
        let y = max(vf.minY + 8, vf.maxY - size.height - 6)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// Прогрев: первая раскладка и отрисовка панели при запуске, чтобы первое открытие было тёплым.
    func prewarm() {
        _ = QLPreviewPanel.shared() // загрузка Quick Look заранее
        model.resetForShow()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.layoutIfNeeded()
        panel.displayIfNeeded()
        panel.orderOut(nil)
        panel.alphaValue = 1
    }

    func hide() {
        guard panel.isVisible else { return }
        removeKeyMonitor()
        if quickLookVisible { QLPreviewPanel.shared()?.orderOut(nil) }
        panel.orderOut(nil)
        onVisibilityChanged?(false)
        // Возврат к ленте — сразу после скрытия, чтобы следующее открытие не перезагружало таблицу.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.panel.isVisible else { return }
                self.searchField.stringValue = ""
                self.kindControl.selectedSegment = 0
                self.appPopup.selectItem(at: 0)
                self.model.resetForShow()
                if self.chipsStale || self.model.listFilter == nil { self.rebuildChips() }
            }
        }
    }

    // MARK: - Клавиши

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled: Bool = MainActor.assumeIsolated {
                guard let self else { return false }
                // Окно Quick Look в фокусе: пробел закрывает, ↑/↓ листают историю.
                if self.quickLookVisible, let ql = QLPreviewPanel.shared(), event.window === ql {
                    return self.handleQuickLookKey(event)
                }
                guard self.panel.isKeyWindow, event.window === self.panel else { return false }
                if self.handleSpace(event) { return true }
                return self.handleKeyEquivalent(event)
            }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func handleQuickLookKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard flags.isEmpty else { return false }
        switch event.keyCode {
        case 49: // пробел
            QLPreviewPanel.shared()?.orderOut(nil)
            quickLook.onClose?()
            return true
        case 126: quickLook.onMove?(-1); return true // ↑
        case 125: quickLook.onMove?(1); return true  // ↓
        default: return false
        }
    }

    /// Пробел открывает предпросмотр, если пользователь выбирает строки, а не печатает запрос.
    private func handleSpace(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard event.keyCode == 49, flags.isEmpty else { return false }
        if quickLookVisible {
            QLPreviewPanel.shared()?.orderOut(nil)
            return true
        }
        guard browsing || searchField.stringValue.isEmpty, model.cursorRow != nil else { return false }
        toggleQuickLook()
        return true
    }

    /// ⌘-сочетания панели (раздел 8). Возвращает true, если событие обработано.
    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control) else { return false }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch event.keyCode {
        case 8: // C
            if let editor = searchField.currentEditor(), editor.selectedRange.length > 0 { return false }
            paste(copyOnly: true)
            return true
        case 35: // P
            togglePin()
            return true
        case 51, 117: // ⌫, Delete
            deleteSelection()
            return true
        case 43: // ,
            hide()
            onOpenSettings?()
            return true
        default:
            break
        }
        // Цифры по коду клавиши — не зависят от раскладки.
        let digitCodes: [UInt16: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9]
        if let n = digitCodes[event.keyCode] ?? Int(key), (1...9).contains(n), !flags.contains(.shift) {
            pasteRow(at: n - 1)
            return true
        }
        if event.keyCode == 13 { // W
            hide()
            return true
        }
        return false
    }

    func handleCommand(_ selector: Selector) -> Bool {
        let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        switch selector {
        case #selector(NSResponder.moveUp(_:)): browsing = true; model.moveCursor(-1)
        case #selector(NSResponder.moveDown(_:)): browsing = true; model.moveCursor(1)
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveRight(_:)):
            // ←/→ листают вкладки, если поле поиска пустое или пользователь выбирает строки, а не правит запрос.
            guard browsing || searchField.stringValue.isEmpty else { return false }
            switchKind(selector == #selector(NSResponder.moveLeft(_:)) ? -1 : 1)
        case #selector(NSResponder.moveUpAndModifySelection(_:)): model.extendMark(-1)
        case #selector(NSResponder.moveDownAndModifySelection(_:)): model.extendMark(1)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)): model.moveCursor(-10)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)): model.moveCursor(10)
        case #selector(NSResponder.insertTab(_:)): model.markCursorAndAdvance()
        case #selector(NSResponder.insertNewline(_:)):
            paste(plainText: flags.contains(.shift), forceSequential: flags.contains(.option))
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            paste(plainText: flags.contains(.shift), forceSequential: true)
        case #selector(NSResponder.cancelOperation(_:)): escape()
        default: return false
        }
        return true
    }

    /// Esc: снять отметки → очистить поиск → закрыть панель.
    func escape() {
        if !model.marks.isEmpty {
            model.clearMarks()
        } else if !searchField.stringValue.isEmpty {
            searchField.stringValue = ""
            model.setQuery("")
        } else {
            hide()
        }
    }

    // MARK: - Действия

    private func paste(plainText: Bool = false, forceSequential: Bool = false, copyOnly: Bool = false) {
        let items = model.pasteCandidates()
        guard !items.isEmpty else { return }
        onPaste?(PasteExecutor.Request(items: items, plainText: plainText, forceSequential: forceSequential,
                                       copyOnly: copyOnly, startedAt: eventStart()))
    }

    private func pasteRow(at index: Int) {
        guard model.rows.indices.contains(index) else { return }
        let r = model.rows[index]
        onPaste?(PasteExecutor.Request(items: [PasteCandidate(id: r.id, kind: r.kind)], startedAt: eventStart()))
    }

    /// Момент нажатия клавиши в шкале uptime (для бюджета «Enter → вставка»).
    private func eventStart() -> UInt64 {
        guard let ts = NSApp.currentEvent?.timestamp, ts > 0 else { return Metrics.now() }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let ageNs = UInt64(max(0, nowUptime - ts) * 1e9)
        return Metrics.now() &- ageNs
    }

    @objc private func pasteButtonClicked() {
        paste()
    }

    /// Клик — выбрать одну строку (посмотреть), ⌘‑клик — добавить в набор / убрать, ⇧‑клик — интервал.
    @objc private func rowClicked() {
        let row = table.clickedRow
        guard model.rows.indices.contains(row) else { return }
        let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        browsing = true
        if flags.contains(.shift) {
            model.markRange(to: row)
        } else if flags.contains(.command) {
            model.commandToggle(row)
        } else {
            model.selectOnly(row)
        }
        panel.makeFirstResponder(searchField)
    }

    @objc private func rowDoubleClicked() {
        let row = table.clickedRow
        guard model.rows.indices.contains(row) else { return }
        let r = model.rows[row]
        onPaste?(PasteExecutor.Request(items: [PasteCandidate(id: r.id, kind: r.kind)], startedAt: Metrics.now()))
    }

    /// Строки, к которым относится действие: отмеченные, иначе под курсором (или под правым кликом).
    private func targetRows(clicked: Bool = false) -> [ItemRow] {
        if clicked, model.rows.indices.contains(table.clickedRow) {
            let r = model.rows[table.clickedRow]
            if model.marks.contains(r.id) { return model.markedRows() }
            return [r]
        }
        if !model.marks.isEmpty { return model.markedRows() }
        return model.cursorRow.map { [$0] } ?? []
    }

    private func togglePin(clicked: Bool = false) {
        let rows = targetRows(clicked: clicked)
        guard !rows.isEmpty else { return }
        let pin = !rows.allSatisfy(\.isPinned)
        let store = self.store
        Task.detached { for r in rows { try? store.setPinned(r.id, pin) } }
    }

    private func deleteSelection(clicked: Bool = false) {
        let ids = targetRows(clicked: clicked).map(\.id)
        guard !ids.isEmpty else { return }
        for id in ids { model.unmark(id) }
        let store = self.store
        Task.detached { try? store.delete(ids) }
    }

    /// Соседняя вкладка «Все · Текст · Ссылки · Картинки · Файлы · 📌», без перехода по кругу.
    func switchKind(_ delta: Int) {
        let next = max(0, min(kindControl.segmentCount - 1, kindControl.selectedSegment + delta))
        guard next != kindControl.selectedSegment else { return }
        kindControl.selectedSegment = next
        kindChanged()
    }

    @objc private func kindChanged() {
        model.kindFilter = HistoryModel.KindFilter(rawValue: kindControl.selectedSegment) ?? .all
        model.reload()
        panel.makeFirstResponder(searchField)
    }

    @objc private func appChanged() {
        model.appFilter = appPopup.selectedItem?.representedObject as? Int64
        model.reload()
        panel.makeFirstResponder(searchField)
    }

    @objc private func chipClicked(_ sender: ListChip) {
        model.listFilter = model.listFilter == sender.listID ? nil : sender.listID
        rebuildChips()
        model.reload()
        panel.makeFirstResponder(searchField)
    }

    @objc private func scrolled() {
        let visible = table.rows(in: scroll.contentView.bounds)
        model.loadMoreIfNeeded(visibleRow: visible.location + visible.length)
    }

    // MARK: - Обновление интерфейса

    private var previewWork: DispatchWorkItem?

    /// При наборе превью обновляется после паузы 60 мс — раскладка длинного текста не тормозит следующий символ.
    private func schedulePreview(debounce: Bool) {
        previewWork?.cancel()
        guard debounce else { refreshPreview(); return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.refreshPreview() } }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func rowsChanged(_ reason: HistoryModel.ChangeReason) {
        let t0 = Metrics.now()
        table.reloadData()
        emptyLabel.isHidden = !model.rows.isEmpty
        if model.rows.isEmpty {
            emptyLabel.stringValue = model.isDefaultView ? "История пуста — скопируйте что-нибудь" : "Ничего не найдено"
        }
        syncSelection(scroll: reason != .append)
        if case .search(let started) = reason {
            schedulePreview(debounce: true)
            // Замер «символ → результаты» — до конца отрисовки таблицы, а не до reloadData.
            Metrics.shared.record("search.reload", Metrics.ms(since: t0))
            let t1 = Metrics.now()
            panel.displayIfNeeded()
            Metrics.shared.record("search.display", Metrics.ms(since: t1))
            Metrics.shared.record("search.query", Metrics.ms(since: started) - Metrics.ms(since: t0))
            Metrics.shared.record("search", Metrics.ms(since: started))
        } else if reason != .append {
            schedulePreview(debounce: false)
        }
        if case .capture = reason, panel.isVisible {
            panel.displayIfNeeded()
            CaptureClock.shared.recordVisible()
            if let first = model.rows.first { model.onVisibleCapture?(first.preview) }
        }
    }

    private func marksChanged() {
        // Строки не менялись — обновляются только номера отметок и подсветка, без перенастройки ячеек.
        let visible = table.rows(in: scroll.contentView.bounds)
        let range = max(0, visible.location - 1)..<min(model.rows.count, visible.location + visible.length + 1)
        for i in range {
            let id = model.rows[i].id
            (table.view(atColumn: 0, row: i, makeIfNecessary: false) as? ItemCellView)?.setNumber(model.markNumber(for: id))
            (table.rowView(atRow: i, makeIfNecessary: false) as? ItemRowView)?.isMarked = model.marks.contains(id)
        }
        syncSelection(scroll: true)
        schedulePreview(debounce: false)
        updatePasteButton()
    }

    private func syncSelection(scroll: Bool) {
        if model.rows.isEmpty {
            table.deselectAll(nil)
        } else {
            table.selectRowIndexes(IndexSet(integer: model.cursor), byExtendingSelection: false)
            if scroll { table.scrollRowToVisible(model.cursor) }
        }
    }

    private func configureVisibleCell(at row: Int) {
        guard model.rows.indices.contains(row) else { return }
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ItemCellView {
            configure(cell, row: row)
        }
        if let rv = table.rowView(atRow: row, makeIfNecessary: false) as? ItemRowView {
            rv.isMarked = model.marks.contains(model.rows[row].id)
        }
    }

    private var footerToken = 0

    /// Строка состояния: сведения о выбранном элементе или число отмеченных.
    private func refreshPreview() {
        footerToken += 1
        let t = footerToken
        if model.marks.count > 1 {
            updateFooter(nil)
            return
        }
        guard let row = model.cursorRow else {
            footerLeft.stringValue = ""
            return
        }
        let store = self.store
        let id = row.id
        Task.detached(priority: .userInitiated) {
            let detail = try? store.detail(id: id)
            await MainActor.run {
                guard t == self.footerToken else { return }
                self.updateFooter(detail)
            }
        }
        if quickLookVisible { reloadQuickLook() }
    }

    // MARK: - Quick Look

    private var quickLookVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isVisible ?? false)
    }

    /// Пробел: открыть или закрыть системный предпросмотр выбранного элемента.
    func toggleQuickLook() {
        if quickLookVisible {
            QLPreviewPanel.shared()?.orderOut(nil)
            return
        }
        guard let row = model.cursorRow else { return }
        let store = self.store
        let start = Metrics.now()
        Task.detached(priority: .userInitiated) {
            let urls = QuickLookFiles.urls(for: row, store: store)
            Metrics.shared.record("ql.prepare", Metrics.ms(since: start))
            await MainActor.run {
                defer { Metrics.shared.record("ql.ordered", Metrics.ms(since: start)) }
                guard !urls.isEmpty, self.panel.isVisible, let ql = QLPreviewPanel.shared() else { return }
                // Quick Look при открытии синхронно ждёт загрузки предпросмотра (до ~0,5 с). Поэтому окно
                // открывается пустым, а элемент подставляется следом — загрузка идёт уже без блокировки.
                self.quickLook.urls = []
                ql.dataSource = self.quickLook
                ql.delegate = self.quickLook
                ql.reloadData()
                // Фокус остаётся у панели: у фонового приложения окно Quick Look клавиш не получает,
                // а панель ловит пробел (закрыть) и ↑/↓ (листать) своим монитором.
                ql.becomesKeyOnlyIfNeeded = true
                ql.orderFront(nil)
                self.quickLook.urls = urls
                ql.reloadData()
                self.keepPanelKey()
            }
        }
    }

    /// До этого момента фокус, ушедший от панели, считается взятым Quick Look при загрузке предпросмотра.
    private var quickLookFocusGuard = Date.distantPast

    /// Quick Look при показе и при смене элемента забирает фокус и, не став ключевым у фонового
    /// приложения, оставляет его ничьим — пробел и стрелки уходят в никуда. Возвращаем фокус панели.
    private func keepPanelKey() {
        quickLookFocusGuard = Date().addingTimeInterval(1.5)
        if panel.isVisible, !panel.isKeyWindow { panel.makeKey() }
    }

    private func reloadQuickLook() {
        guard quickLookVisible, let row = model.cursorRow else { return }
        let store = self.store
        Task.detached(priority: .userInitiated) {
            let urls = QuickLookFiles.urls(for: row, store: store)
            await MainActor.run {
                guard let ql = QLPreviewPanel.shared(), !urls.isEmpty else { return }
                self.quickLook.urls = urls
                ql.reloadData()
                ql.refreshCurrentPreviewItem()
                self.keepPanelKey()
            }
        }
    }

    private func updatePasteButton() {
        let n = model.marks.count
        pasteButton.title = n > 0 ? "Вставить (\(n))" : "Вставить"
    }

    private func updateFooter(_ d: ItemDetail?) {
        guard let d else {
            footerLeft.stringValue = model.marks.count > 1 ? "Отмечено: \(model.marks.count)" : ""
            return
        }
        var parts: [String] = []
        if let app = d.appName { parts.append(app) }
        parts.append(ItemCellView.relative(d.row.sortAt))
        switch d.row.kind {
        case .image:
            if let w = d.row.width, let h = d.row.height { parts.append("\(w)×\(h)") }
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(d.byteSize), countStyle: .file))
        case .file:
            let n = d.text?.split(separator: "\n").count ?? 1
            parts.append("\(n) \(n == 1 ? "файл" : "файлов")")
            if let first = d.text?.split(separator: "\n").first { FilePathCache.shared.set(String(first), for: d.row.id) }
        default:
            let count = d.text?.count ?? 0
            parts.append("\(count.formatted(.number.locale(Locale(identifier: "ru_RU")))) символов")
        }
        if d.copyCount > 1 { parts.append("скопировано \(d.copyCount)×") }
        footerLeft.stringValue = parts.joined(separator: " · ")
    }

    func rebuildMeta() {
        let apps = model.appList
        appPopup.removeAllItems()
        appPopup.addItem(withTitle: "Все приложения")
        appPopup.lastItem?.representedObject = nil
        for a in apps {
            appPopup.addItem(withTitle: a.name)
            appPopup.lastItem?.representedObject = a.id
            appPopup.lastItem?.image = ImageCache.shared.appIcon(bundleID: a.bundleID)
        }
        if let f = model.appFilter, let i = appPopup.itemArray.firstIndex(where: { ($0.representedObject as? Int64) == f }) {
            appPopup.selectItem(at: i)
        }
        chipsStale = true
        if panel.isVisible { rebuildChips() }
        rebuildListMenu()
    }

    private func rebuildChips() {
        chipsStale = false
        for v in chipsStack.arrangedSubviews { v.removeFromSuperview() }
        for l in model.lists {
            let chip = ListChip(frame: .zero)
            chip.title = l.name
            chip.listID = l.id
            chip.bezelStyle = .push
            chip.controlSize = .small
            chip.setButtonType(.pushOnPushOff)
            chip.state = model.listFilter == l.id ? .on : .off
            chip.refusesFirstResponder = true
            chip.target = self
            chip.action = #selector(chipClicked(_:))
            chip.onDrop = { [weak self] listID, ids in self?.addToList(listID, ids) }
            chipsStack.addArrangedSubview(chip)
        }
    }

    private func rebuildListMenu() {
        guard let menu = listMenuButton.menu else { return }
        menu.removeAllItems()
        menu.addItem(withTitle: "Списки", action: nil, keyEquivalent: "")
        let new = menu.addItem(withTitle: "Новый список…", action: #selector(newListMenu), keyEquivalent: "")
        new.target = self
        if let current = model.listFilter, let l = model.lists.first(where: { $0.id == current }) {
            menu.addItem(.separator())
            let r = menu.addItem(withTitle: "Переименовать «\(l.name)»…", action: #selector(renameList), keyEquivalent: "")
            r.target = self
            let d = menu.addItem(withTitle: "Удалить «\(l.name)»", action: #selector(deleteList), keyEquivalent: "")
            d.target = self
        }
    }

    // MARK: - Списки и названия

    private func addToList(_ listID: Int64, _ ids: [Int64]) {
        let store = self.store
        Task.detached { try? store.addToList(listID, items: ids) }
    }

    private func ask(_ title: String, initial: String = "", confirm: String = "Готово", completion: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Отмена")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: panel) { [weak self] response in
            MainActor.assumeIsolated {
                if response == .alertFirstButtonReturn {
                    let v = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    completion(v)
                }
                if let self { self.panel.makeKey(); self.panel.makeFirstResponder(self.searchField) }
            }
        }
    }

    @objc private func newListMenu() {
        newList(adding: [])
    }

    private func newList(adding ids: [Int64]) {
        ask("Новый список") { [weak self] name in
            guard !name.isEmpty, let self else { return }
            let store = self.store
            Task.detached {
                if let id = try? store.createList(name: name), !ids.isEmpty { try? store.addToList(id, items: ids) }
            }
        }
    }

    @objc private func renameList() {
        guard let id = model.listFilter, let l = model.lists.first(where: { $0.id == id }) else { return }
        ask("Название списка", initial: l.name) { [weak self] name in
            guard !name.isEmpty, let store = self?.store else { return }
            Task.detached { try? store.renameList(id, name: name) }
        }
    }

    @objc private func deleteList() {
        guard let id = model.listFilter else { return }
        model.listFilter = nil
        let store = self.store
        Task.detached { try? store.deleteList(id) }
        model.reload()
    }

    private func renameItem(_ row: ItemRow) {
        ask("Название элемента", initial: row.title ?? "") { [weak self] name in
            guard let store = self?.store else { return }
            Task.detached { try? store.setTitle(row.id, name.isEmpty ? nil : name) }
        }
    }

    // MARK: - Контекстное меню (действия)

    @objc fileprivate func menuPaste(_ sender: NSMenuItem) {
        let rows = targetRows(clicked: true)
        onPaste?(PasteExecutor.Request(items: rows.map { PasteCandidate(id: $0.id, kind: $0.kind) },
                                       plainText: sender.tag == 1, copyOnly: sender.tag == 2))
    }

    @objc fileprivate func menuPin(_ sender: NSMenuItem) { togglePin(clicked: true) }
    @objc fileprivate func menuDelete(_ sender: NSMenuItem) { deleteSelection(clicked: true) }

    @objc fileprivate func menuRename(_ sender: NSMenuItem) {
        if let r = targetRows(clicked: true).first { renameItem(r) }
    }

    @objc fileprivate func menuAddToList(_ sender: NSMenuItem) {
        let ids = targetRows(clicked: true).map(\.id)
        if let listID = sender.representedObject as? Int64 {
            addToList(listID, ids)
        } else {
            newList(adding: ids)
        }
    }

    @objc fileprivate func menuRemoveFromList(_ sender: NSMenuItem) {
        guard let listID = model.listFilter else { return }
        let ids = targetRows(clicked: true).map(\.id)
        let store = self.store
        Task.detached { try? store.removeFromList(listID, items: ids) }
    }

    fileprivate func configure(_ cell: ItemCellView, row: Int) {
        let r = model.rows[row]
        let thumb = r.kind == .image ? store.blobs.thumbURL(r.hashHex) : nil
        var path: String?
        if r.kind == .file {
            path = FilePathCache.shared.path(for: r.id)
            if path == nil { loadFilePath(r.id) }
        }
        cell.configure(row: r, number: model.markNumber(for: r.id), appName: r.appID.flatMap { model.apps[$0]?.name },
                       position: row, thumbURL: thumb, filePath: path)
    }

    private var loadingPaths: Set<Int64> = []
    fileprivate var dragProviders: [NSObject] = []

    private func loadFilePath(_ id: Int64) {
        guard !loadingPaths.contains(id) else { return }
        loadingPaths.insert(id)
        let store = self.store
        Task.detached(priority: .utility) {
            let text = try? store.detail(id: id)?.text
            await MainActor.run {
                self.loadingPaths.remove(id)
                guard let first = text?.split(separator: "\n").first else { return }
                FilePathCache.shared.set(String(first), for: id)
                if let row = self.model.rows.firstIndex(where: { $0.id == id }) { self.configureVisibleCell(at: row) }
            }
        }
    }
}

// MARK: - Таблица

extension PanelController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        model.rows.indices.contains(row) && model.rows[row].kind == .image ? ItemCellView.imageHeight : ItemCellView.textHeight
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: ItemCellView.identifier, owner: nil) as? ItemCellView) ?? ItemCellView(frame: .zero)
        configure(cell, row: row)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rv = (tableView.makeView(withIdentifier: ItemRowView.identifier, owner: nil) as? ItemRowView) ?? ItemRowView()
        rv.identifier = ItemRowView.identifier
        rv.isMarked = model.rows.indices.contains(row) && model.marks.contains(model.rows[row].id)
        return rv
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { true }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let sel = table.selectedRow
        if sel >= 0, sel != model.cursor { model.setCursor(sel) }
    }

    // Перетаскивание: на название списка и ручной порядок внутри списка.
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard model.rows.indices.contains(row) else { return nil }
        let id = model.rows[row].id
        let ids = model.marks.contains(id) ? model.marks : [id]
        let item = NSPasteboardItem()
        item.setString(ids.map(String.init).joined(separator: ","), forType: .clipItemIDs)
        return item
    }

    /// Перетаскивание наружу: отмеченные элементы (если тянут один из них) или одна строка — с настоящим
    /// содержимым. Идентификаторы для своих списков остаются на первом объекте.
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                   forRowIndexes rowIndexes: IndexSet) {
        let dragged = rowIndexes.compactMap { model.rows.indices.contains($0) ? model.rows[$0] : nil }
        let rows = dragged.contains(where: { model.marks.contains($0.id) }) ? model.markedRows() : dragged
        let content = DragOut.content(for: rows, store: store)
        guard let first = content.items.first else { return }
        first.setString(rows.map { String($0.id) }.joined(separator: ","), forType: .clipItemIDs)
        dragProviders = content.providers
        session.draggingPasteboard.clearContents()
        session.draggingPasteboard.writeObjects(content.items)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                   operation: NSDragOperation) {
        dragProviders = []
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard model.listFilter != nil, info.draggingSource as? NSTableView === table else { return [] }
        tableView.setDropRow(row, dropOperation: .above)
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let listID = model.listFilter, let s = info.draggingPasteboard.string(forType: .clipItemIDs) else { return false }
        let moving = s.split(separator: ",").compactMap { Int64($0) }
        var order = model.rows.map(\.id)
        let before = order.prefix(row).filter { !moving.contains($0) }.count
        order.removeAll { moving.contains($0) }
        order.insert(contentsOf: moving, at: min(before, order.count))
        let store = self.store
        Task.detached { try? store.reorderList(listID, orderedItems: order) }
        return true
    }
}

// MARK: - Поле поиска

extension PanelController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        browsing = false
        model.setQuery(searchField.stringValue, startedAt: Metrics.now())
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        handleCommand(commandSelector)
    }
}

// MARK: - Окно

extension PanelController: NSWindowDelegate {
    func windowDidResignKey(_ notification: Notification) {
        // Закрываемся при потере фокуса, но не из-за своего листа (переименование) и не из-за Quick Look.
        guard (notification.object as? NSWindow) === panel, panel.attachedSheet == nil else { return }
        if quickLookVisible, Date() < quickLookFocusGuard {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.panel.isVisible, !self.panel.isKeyWindow else { return }
                    self.panel.makeKey()
                }
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.panel.isKeyWindow, !self.quickLookVisible else { return }
                self.hide()
            }
        }
    }

    func windowDidResize(_ notification: Notification) {
        root.needsLayout = true
    }
}

// MARK: - Меню

extension PanelController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === listMenuButton.menu {
            rebuildListMenu()
            return
        }
        menu.removeAllItems()
        let rows = targetRows(clicked: true)
        guard !rows.isEmpty else { return }
        let suffix = rows.count > 1 ? " (\(rows.count))" : ""
        func add(_ title: String, _ action: Selector, tag: Int = 0) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = tag
            return item
        }
        _ = add("Вставить" + suffix, #selector(menuPaste(_:)))
        _ = add("Вставить без форматирования" + suffix, #selector(menuPaste(_:)), tag: 1)
        _ = add("Скопировать" + suffix, #selector(menuPaste(_:)), tag: 2)
        menu.addItem(.separator())
        _ = add(rows.allSatisfy(\.isPinned) ? "Открепить" : "Закрепить", #selector(menuPin(_:)))
        if rows.count == 1 { _ = add("Задать название…", #selector(menuRename(_:))) }
        let listsItem = NSMenuItem(title: "Добавить в список", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for l in model.lists {
            let i = sub.addItem(withTitle: l.name, action: #selector(menuAddToList(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = l.id
        }
        if !model.lists.isEmpty { sub.addItem(.separator()) }
        let n = sub.addItem(withTitle: "Новый список…", action: #selector(menuAddToList(_:)), keyEquivalent: "")
        n.target = self
        listsItem.submenu = sub
        menu.addItem(listsItem)
        if model.listFilter != nil { _ = add("Убрать из списка", #selector(menuRemoveFromList(_:))) }
        menu.addItem(.separator())
        _ = add("Удалить из истории" + suffix, #selector(menuDelete(_:)))
    }
}

/// Корневой вид панели: раскладка фреймами.
final class PanelRootView: NSView {
    weak var controller: PanelController?

    override func layout() {
        super.layout()
        MainActor.assumeIsolated { controller?.layoutViews(in: bounds) }
    }
}

extension HistoryModel.ChangeReason: Equatable {
    static func == (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case (.reload, .reload), (.append, .append), (.capture, .capture), (.search, .search): true
        default: false
        }
    }
}
