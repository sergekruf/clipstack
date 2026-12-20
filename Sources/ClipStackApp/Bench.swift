import AppKit
import ClipCore
import ClipSystem
import Quartz

/// Замеры бюджетов в живом приложении (раздел 3). Включается переменной `CLIPSTACK_BENCH`:
/// - `ui` — хоткей → панель, символ → результаты (на базе из `CLIPSTACK_DATA_DIR`);
/// - `capture` — копирование → звук и → видно в открытой панели (текст и картинка 4K), 200 копий подряд.
/// Пишет в общий буфер только с метками Transient + `local.clipstack.selftest` (другие менеджеры их не сохраняют),
/// в конце восстанавливает исходное содержимое буфера. Итог — JSON в `CLIPSTACK_BENCH_OUT`.
@MainActor
enum Bench {
    nonisolated static var isActive: Bool { ProcessInfo.processInfo.environment["CLIPSTACK_BENCH"] != nil }

    static func runIfRequested(app: AppDelegate) {
        guard let mode = ProcessInfo.processInfo.environment["CLIPSTACK_BENCH"] else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            var result: [String: Any] = ["mode": mode]
            switch mode {
            case "ui": result.merge(await ui(app), uniquingKeysWith: { $1 })
            case "listen": result.merge(await listen(app), uniquingKeysWith: { $1 })
            case "snapshot": result.merge(await snapshot(app), uniquingKeysWith: { $1 })
            case "soak": result.merge(await soak(app), uniquingKeysWith: { $1 })
            case "live": result.merge(await livePaste(app), uniquingKeysWith: { $1 })
            case "quicklook": result.merge(await quickLookCheck(app), uniquingKeysWith: { $1 })
            case "drag": result.merge(dragCheck(app), uniquingKeysWith: { $1 })
            case "tabs": result.merge(await tabsCheck(app), uniquingKeysWith: { $1 })
            case "demo": result.merge(await Demo.run(app), uniquingKeysWith: { $1 })
            default: break
            }
            result["events"] = EventLog.shared.all.filter { !$0.hasPrefix("accept") && !$0.hasPrefix("visible") }
            result["items"] = (try? app.store?.count()) ?? -1
            let m = Metrics.shared.snapshot
            result["samples"] = m.samples.mapValues { stats($0) }
            result["captured"] = m.captured
            result["skipped"] = m.skipped
            result["memoryMB"] = Double(ProcessMemory.residentBytes()) / 1_048_576
            if let out = ProcessInfo.processInfo.environment["CLIPSTACK_BENCH_OUT"],
               let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: out))
            }
            NSApp.terminate(nil)
        }
    }

    static func stats(_ xs: [Double]) -> [String: Double] {
        let s = xs.sorted()
        guard !s.isEmpty else { return [:] }
        return ["n": Double(s.count), "median": s[s.count / 2], "p95": s[min(s.count - 1, Int(Double(s.count - 1) * 0.95))],
                "max": s[s.count - 1], "min": s[0]]
    }

    private static func waitFor(_ timeout: TimeInterval, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return cond()
    }

    // MARK: - Интерфейс

    static func ui(_ app: AppDelegate) async -> [String: Any] {
        guard let panel = app.panel, let model = app.model, let store = app.store else { return [:] }
        var out: [String: Any] = ["items": (try? store.count()) ?? 0]
        // Хоткей → панель: 30 открытий подряд
        for _ in 0..<30 {
            panel.show(startedAt: Metrics.now())
            try? await Task.sleep(for: .milliseconds(120))
            panel.hide()
            try? await Task.sleep(for: .milliseconds(80))
        }
        // Символ → результаты: набор слов посимвольно
        panel.show()
        var perChar: [Double] = []
        var detail: [String] = []
        for word in ["привет мир", "реквизиты", "the quick", "сервер", "example.com", "ПРИВЕТ", "№123"] {
            panel.searchField.stringValue = ""
            model.setQuery("")
            try? await Task.sleep(for: .milliseconds(50))
            var typed = ""
            for ch in word {
                typed.append(ch)
                let before = Metrics.shared.snapshot.samples["search"]?.count ?? 0
                panel.searchField.stringValue = typed
                let start = Metrics.now()
                model.setQuery(typed, startedAt: start)
                _ = await waitFor(2) { (Metrics.shared.snapshot.samples["search"]?.count ?? 0) > before }
                let spent = Metrics.ms(since: start)
                perChar.append(spent)
                detail.append("\(typed)=\(String(format: "%.1f", spent))")
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        panel.hide()
        // Открыть панель и сразу набрать первый символ (без паузы)
        var firstChar: [Double] = []
        for ch in ["п", "р", "с", "t", "e", "а", "м", "д", "к", "о"] {
            panel.show()
            try? await Task.sleep(for: .milliseconds(100)) // реакция человека между хоткеем и первым символом
            let before = Metrics.shared.snapshot.samples["search"]?.count ?? 0
            panel.searchField.stringValue = ch
            let start = Metrics.now()
            model.setQuery(ch, startedAt: start)
            _ = await waitFor(2) { (Metrics.shared.snapshot.samples["search"]?.count ?? 0) > before }
            firstChar.append(Metrics.ms(since: start))
            try? await Task.sleep(for: .milliseconds(150))
            panel.hide()
            try? await Task.sleep(for: .milliseconds(100))
        }
        out["openThenFirstChar"] = stats(firstChar)
        out["pasteToCommandV"] = stats(await pasteLatency(app))
        out["searchPerChar"] = stats(perChar)
        out["searchDetail"] = detail
        return out
    }

    // MARK: - Вставка: Enter → ⌘V (без реального нажатия, на именованном буфере)

    final class TimingInjector: KeystrokeInjecting, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var pressedAt: [UInt64] = []
        func pressCommandV() -> Bool { lock.lock(); pressedAt.append(Metrics.now()); lock.unlock(); return true }
        var count: Int { lock.lock(); defer { lock.unlock() }; return pressedAt.count }
        var last: UInt64 { lock.lock(); defer { lock.unlock() }; return pressedAt.last ?? 0 }
    }

    static func pasteLatency(_ app: AppDelegate) async -> [Double] {
        guard let store = app.store, let panel = app.panel, let model = app.model else { return [] }
        let injector = TimingInjector()
        let pb = NSPasteboard(name: NSPasteboard.Name("local.clipstack.bench.paste"))
        let pid = ProcessInfo.processInfo.processIdentifier
        let executor = PasteExecutor(store: store, writer: PasteboardWriter(pb), injector: injector, settings: app.settings,
                                     frontmostPID: { pid }, markOwnWrite: { _ in }, isTrusted: { true })
        var out: [Double] = []
        for i in 0..<20 {
            panel.show()
            try? await Task.sleep(for: .milliseconds(80))
            guard model.rows.indices.contains(i) else { break }
            let r = model.rows[i]
            let start = Metrics.now()
            _ = await executor.execute(.init(items: [PasteCandidate(id: r.id, kind: r.kind)], startedAt: start)) { panel.hide() }
            out.append(Double(injector.last &- start) / 1e6)
            try? await Task.sleep(for: .milliseconds(50))
        }
        return out
    }

    // MARK: - Живая вставка в активное приложение (нужен «Универсальный доступ»)

    static func livePaste(_ app: AppDelegate) async -> [String: Any] {
        var out: [String: Any] = ["trusted": Permissions.isAccessibilityTrusted]
        if !Permissions.isAccessibilityTrusted, ProcessInfo.processInfo.environment["CLIPSTACK_BENCH_REQUEST"] == "1" {
            Permissions.requestAccessibility()
        }
        guard Permissions.isAccessibilityTrusted, ProcessInfo.processInfo.environment["CLIPSTACK_BENCH_PASTE"] == "1",
              let store = app.store else { return out }
        let pb = NSPasteboard.general
        let saved = (pb.pasteboardItems ?? []).map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } }
        func add(_ reps: [Representation]) -> PasteCandidate? {
            guard let c = Classifier.classify(Snapshot(representations: reps, changeCount: 0, source: nil, date: Date())),
                  let r = try? store.ingest(c, source: nil) else { return nil }
            return PasteCandidate(id: r.id, kind: c.kind)
        }
        let attr = NSMutableAttributedString(string: "ЖИРНЫЙ ", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
        attr.append(NSAttributedString(string: "обычный\n", attributes: [.font: NSFont.systemFont(ofSize: 14)]))
        let rich = (try? attr.data(from: NSRange(location: 0, length: attr.length),
                                   documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])) ?? Data()
        let one = add([Representation(pbIndex: 0, uti: UTI.rtf, data: rich),
                       Representation(pbIndex: 0, uti: UTI.plainText, data: Data("ЖИРНЫЙ обычный".utf8))])
        let a = add([Representation(pbIndex: 0, uti: UTI.plainText, data: Data("первая строка".utf8))])
        let b = add([Representation(pbIndex: 0, uti: UTI.plainText, data: Data("вторая строка".utf8))])
        let target = app.frontmost.app?.name ?? "?"
        out["target"] = target
        // CLIPSTACK_BENCH_REMOTE=1 — вести себя с целью как с «Общим экраном» (проверка на имитаторе).
        let remote = ProcessInfo.processInfo.environment["CLIPSTACK_BENCH_REMOTE"] == "1"
        let bouncer = FocusBouncer()
        let executor = PasteExecutor(store: store, writer: PasteboardWriter(.general, extraMarkers: [UTI.transient]),
                                     injector: KeystrokeInjector(), settings: app.settings,
                                     frontmostPID: { app.frontmost.pid }, markOwnWrite: { _ in },
                                     isRemoteTarget: { remote }, refocusTarget: { await bouncer.bounce() })
        var results: [String] = []
        let cases: [(String, [PasteCandidate?], Bool, Bool)] = [
            ("single", [one], false, false), ("plain", [one], true, false),
            ("joined", [a, b], false, false), ("sequential", [a, b], false, true),
        ]
        for (name, items, plain, seq) in cases {
            let req = PasteExecutor.Request(items: items.compactMap { $0 }, plainText: plain, forceSequential: seq,
                                            startedAt: Metrics.now())
            let r = await executor.execute(req) {}
            results.append("\(name)=\(r)")
            try? await Task.sleep(for: .milliseconds(400))
        }
        out["results"] = results
        if !saved.isEmpty {
            pb.clearContents()
            pb.writeObjects(saved.map { pairs in let it = NSPasteboardItem(); for (t, d) in pairs { it.setData(d, forType: t) }; return it })
        }
        return out
    }

    // MARK: - Пробел → Quick Look

    /// ←/→ листают вкладки при пустом поиске и двигают курсор в тексте, пока пользователь правит запрос.
    static func tabsCheck(_ app: AppDelegate) async -> [String: Any] {
        guard let panel = app.panel, let model = app.model else { return [:] }
        func arrow(_ right: Bool) async {
            let ch = String(UnicodeScalar(UInt16(right ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey)).map(Character.init) ?? " ")
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.panel.windowNumber,
                                        context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false,
                                        keyCode: right ? 124 : 123) {
                NSApp.postEvent(e, atStart: false)
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        var out: [String: Any] = [:]
        panel.show()
        try? await Task.sleep(for: .milliseconds(500))
        await arrow(true); await arrow(true)
        out["afterRightRight"] = model.kindFilter.rawValue
        await arrow(false)
        out["afterLeft"] = model.kindFilter.rawValue
        await arrow(false); await arrow(false); await arrow(false)
        out["clampedAtFirst"] = model.kindFilter.rawValue
        panel.searchField.stringValue = "при"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        await arrow(true)
        out["whileTypingStays"] = model.kindFilter.rawValue
        panel.hide()
        return out
    }

    static func quickLookCheck(_ app: AppDelegate) async -> [String: Any] {
        guard let panel = app.panel, let model = app.model else { return [:] }
        func space() {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: panel.panel.windowNumber, context: nil, characters: " ",
                                        charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) {
                NSApp.postEvent(e, atStart: false)
            }
        }
        func qlVisible() -> Bool { QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isVisible ?? false) }
        var out: [String: Any] = [:]
        NSApp.deactivate()
        try? await Task.sleep(for: .milliseconds(300))
        panel.show()
        try? await Task.sleep(for: .milliseconds(500))
        out["activeAfterShow"] = NSApp.isActive
        // Время «пробел → окно Quick Look видно»: первое открытие и повторные
        var times: [Double] = []
        for i in 0..<6 {
            model.moveCursor(i == 0 ? 1 : 1)
            let t = Metrics.now()
            space()
            _ = await waitFor(3) { qlVisible() }
            times.append(Metrics.ms(since: t))
            try? await Task.sleep(for: .milliseconds(400))
            if i < 5 { QLPreviewPanel.shared()?.orderOut(nil); try? await Task.sleep(for: .milliseconds(400)) }
        }
        out["keyAfterOpen"] = "\(panel.panel.isKeyWindow) app=\(NSApp.isActive) key=\(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil")"
        out["spaceToVisible"] = times.map { (($0 * 10).rounded()) / 10 }
        let current = (QLPreviewPanel.shared()?.currentPreviewItem?.previewItemURL)?.lastPathComponent ?? "нет"
        out["currentItemMatches"] = current == panel.quickLook.urls.first?.lastPathComponent
        out["openedBySpace"] = qlVisible()
        out["items"] = panel.quickLook.urls.map { $0.pathExtension }
        out["panelStillVisible"] = panel.isVisible
        out["searchFieldText"] = panel.searchField.stringValue
        // ↓ при открытом предпросмотре — следующий элемент
        let before = panel.quickLook.urls.first?.lastPathComponent ?? ""
        model.moveCursor(1)
        panel.quickLook.onMove?(0)
        try? await Task.sleep(for: .milliseconds(800))
        out["changedOnMove"] = (panel.quickLook.urls.first?.lastPathComponent ?? "") != before
        // Пока открыт Quick Look, фокус остаётся у панели — второй пробел приходит туда же, куда и первый.
        out["keyAfterMove"] = "\(panel.panel.isKeyWindow) key=\(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil")"
        out["qlIsKey"] = QLPreviewPanel.shared()?.isKeyWindow ?? false
        out["panelKeyWhileQL"] = panel.panel.isKeyWindow
        space()
        try? await Task.sleep(for: .milliseconds(500))
        out["closed"] = !qlVisible()
        out["panelKeyAfterClose"] = panel.panel.isKeyWindow
        // Набор в поиске: пробел должен попасть в запрос
        panel.searchField.stringValue = "при"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        space()
        try? await Task.sleep(for: .milliseconds(800))
        out["spaceWhileTypingOpensQL"] = qlVisible()
        panel.hide()
        return out
    }

    /// Содержимое перетаскивания: два текста и картинка → текстовое поле получает оба текста, картинка — PNG и файл.
    static func dragCheck(_ app: AppDelegate) -> [String: Any] {
        guard let store = app.store, let all = try? store.rows() else { return [:] }
        let texts = all.filter { $0.kind == .text }.prefix(2)
        let images = all.filter { $0.kind == .image }.prefix(1)
        let rows = Array(texts) + Array(images)
        let content = DragOut.content(for: rows, store: store)
        let pb = NSPasteboard(name: NSPasteboard.Name("local.clipstack.dragcheck.\(getpid())"))
        pb.clearContents()
        pb.writeObjects(content.items)
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        tv.isRichText = false
        _ = tv.readSelection(from: pb)
        let expected = texts.compactMap { (try? store.representations(id: $0.id)).flatMap { PasteboardWriter.plainText(from: $0) } }
        let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let out: [String: Any] = [
            "rows": rows.map { $0.kind.rawValue },
            "pbItems": pb.pasteboardItems?.map { $0.types.map(\.rawValue).filter { !$0.hasPrefix("dyn.") } } ?? [],
            "textViewGotAllTexts": expected.allSatisfy { tv.string.contains($0) },
            "imageFiles": fileURLs.map { FileManager.default.fileExists(atPath: $0.path) },
        ]
        pb.releaseGlobally()
        return out
    }

    // MARK: - Снимки окон (проверка вёрстки без записи экрана)

    static func snapshot(_ app: AppDelegate) async -> [String: Any] {
        guard let panel = app.panel, let out = ProcessInfo.processInfo.environment["CLIPSTACK_BENCH_SNAPDIR"] else { return [:] }
        var files: [String] = []
        func save(_ view: NSView?, _ name: String) {
            guard let view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                let path = (out as NSString).appendingPathComponent(name + ".png")
                try? png.write(to: URL(fileURLWithPath: path))
                files.append(path)
            }
        }
        if let file = ProcessInfo.processInfo.environment["CLIPSTACK_BENCH_FILE"], let store = app.store,
           let c = Classifier.classify(Snapshot(representations: [Representation(pbIndex: 0, uti: UTI.fileURL,
                                                                                  data: Data(URL(fileURLWithPath: file).absoluteString.utf8))],
                                                changeCount: 0, source: nil, date: Date())) {
            _ = try? store.ingest(c, source: nil)
            try? await Task.sleep(for: .milliseconds(300))
        }
        panel.show()
        try? await Task.sleep(for: .milliseconds(900))
        let geometry = ["panel": NSStringFromRect(panel.panel.frame),
                        "statusItem": panel.statusItemFrame?().map(NSStringFromRect) ?? "нет",
                        "screen": NSStringFromRect(panel.panel.screen?.visibleFrame ?? .zero)]
        save(panel.panel.contentView, "panel")
        app.model?.toggleMark(app.model?.rows.first?.id ?? 0)
        app.model?.moveCursor(2)
        if let id = app.model?.rows.dropFirst(2).first?.id { app.model?.toggleMark(id) }
        try? await Task.sleep(for: .milliseconds(300))
        save(panel.panel.contentView, "panel-marks")
        panel.searchField.stringValue = "при"
        app.model?.setQuery("при")
        try? await Task.sleep(for: .milliseconds(400))
        save(panel.panel.contentView, "panel-search")
        panel.hide()
        let before = NSApp.activationPolicy().rawValue
        app.openSettings()
        try? await Task.sleep(for: .milliseconds(800))
        let opened = NSApp.activationPolicy().rawValue
        save(NSApp.windows.first { $0.title.contains("Настройки") }?.contentView, "settings")
        NSApp.windows.first { $0.title.contains("Настройки") }?.close()
        try? await Task.sleep(for: .milliseconds(300))
        let closed = NSApp.activationPolicy().rawValue
        app.showOnboarding()
        try? await Task.sleep(for: .milliseconds(800))
        save(NSApp.windows.first { $0.title.contains("Добро") }?.contentView, "onboarding")
        Toast.show("Скопировано, нажмите ⌘V")
        // 0 = regular (есть в ⌘Tab), 1 = accessory (только строка меню)
        return ["files": files, "policy": [before, opened, closed], "geometry": geometry]
    }

    // MARK: - Долгий прогон: память под нагрузкой

    static func soak(_ app: AppDelegate) async -> [String: Any] {
        guard let processor = app.processor, let panel = app.panel, let model = app.model else { return [:] }
        let env = ProcessInfo.processInfo.environment
        let minutes = Double(env["CLIPSTACK_BENCH_MINUTES"] ?? "") ?? 5
        let start = Date()
        var memory: [[Double]] = []
        var i = 0
        let words = ["договор", "счёт", "привет", "server", "deploy", "реквизиты", "встреча", "отчёт"]
        while Date().timeIntervalSince(start) < minutes * 60 {
            // ~10 захватов в секунду: текст, иногда картинка
            for _ in 0..<10 {
                i += 1
                var reps = [Representation(pbIndex: 0, uti: UTI.plainText,
                                           data: Data("soak \(i) \(words[i % words.count]) \(String(repeating: "x", count: i % 500))".utf8))]
                if i % 50 == 0, let png = make4K(seed: i) { reps = [Representation(pbIndex: 0, uti: UTI.png, data: png)] }
                processor.submit(Snapshot(representations: reps, changeCount: i, source: nil, date: Date()))
            }
            if i % 100 == 0 {
                panel.show()
                model.setQuery(words[(i / 100) % words.count])
                try? await Task.sleep(for: .milliseconds(200))
                panel.hide()
            }
            if i % 300 == 0 {
                processor.drain()
                memory.append([Date().timeIntervalSince(start), Double(ProcessMemory.residentBytes()) / 1_048_576])
            }
            try? await Task.sleep(for: .milliseconds(1000))
        }
        processor.drain()
        // Простой после нагрузки (панель закрыта, срабатывает освобождение памяти)
        for _ in 0..<6 {
            try? await Task.sleep(for: .seconds(15))
            memory.append([Date().timeIntervalSince(start), Double(ProcessMemory.residentBytes()) / 1_048_576])
        }
        return ["captures": i, "memorySeries": memory]
    }

    // MARK: - Захват (писатель — отдельный процесс scripts/bench-writer.swift)

    /// Журнал событий: `accept <changeCount> <ns>` и `visible <preview> <ns>` (ns — uptime, общий для процессов).
    final class EventLog: @unchecked Sendable {
        static let shared = EventLog()
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    static func listen(_ app: AppDelegate) async -> [String: Any] {
        guard let panel = app.panel, let model = app.model else { return [:] }
        let env = ProcessInfo.processInfo.environment
        let seconds = Double(env["CLIPSTACK_BENCH_SECONDS"] ?? "") ?? 60
        model.onVisibleCapture = { preview in EventLog.shared.add("visible \(Metrics.now()) \(preview)") }
        if env["CLIPSTACK_BENCH_PANEL"] != "0" { panel.show() }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !panel.isVisible, env["CLIPSTACK_BENCH_PANEL"] != "0" {
                EventLog.shared.add("reshow \(Metrics.now())")
                panel.show()
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        app.processor?.drain()
        var out: [String: Any] = [:]
        if let token = env["CLIPSTACK_BENCH_TOKEN"] {
            out["dbMatches"] = (try? app.store?.rows(query: SearchQuery(token), limit: 100_000).count) ?? 0
        }
        if let path = env["CLIPSTACK_BENCH_EVENTS"] {
            try? EventLog.shared.all.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
        return out
    }

    static func make4K(seed: Int) -> Data? {
        let w = 3840, h = 2160
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let colors = [CGColor(red: CGFloat(seed % 5) / 5, green: 0.3, blue: 0.8, alpha: 1),
                      CGColor(red: 0.9, green: CGFloat(seed % 3) / 3, blue: 0.2, alpha: 1)] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: w, y: h), options: [])
        }
        for k in 0..<200 {
            ctx.setFillColor(CGColor(red: CGFloat((k * 37 + seed) % 255) / 255, green: CGFloat((k * 91) % 255) / 255, blue: 0.5, alpha: 0.6))
            ctx.fillEllipse(in: CGRect(x: (k * 197 + seed * 13) % w, y: (k * 113) % h, width: 120, height: 120))
        }
        guard let image = ctx.makeImage() else { return nil }
        return ImageTools.encode(image, type: .png)
    }
}
