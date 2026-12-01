import AppKit
import ClipCore

/// Снимки для README на придуманных данных (`CLIPSTACK_BENCH=demo`).
/// Слежение за буфером останавливается, база очищается и заполняется примерами, панель показывается
/// на собственном фоне. Снимает экран скрипт `scripts/demo-screenshots.sh`: приложение пишет
/// `step-N.json` с областью или номером окна и ждёт `step-N.done`.
@MainActor
enum Demo {
    static func run(_ app: AppDelegate) async -> [String: Any] {
        guard let panel = app.panel, let model = app.model, let store = app.store,
              let dir = ProcessInfo.processInfo.environment["CLIPSTACK_DEMO_DIR"] else { return [:] }
        await app.monitor?.stop()
        if let all = try? store.rows(limit: 100_000) { try? store.delete(all.map(\.id)) }
        seed(store)
        try? await Task.sleep(for: .milliseconds(600))

        let stage = makeStage()
        stage.orderFrontRegardless()

        panel.show()
        try? await Task.sleep(for: .milliseconds(500))
        centre(panel.panel, on: stage)
        panel.panel.hasShadow = false
        // Отмечены две строки (номера порядка вставки), курсор на картинке.
        let rows = model.rows
        if rows.count > 3 {
            model.selectOnly(1)
            model.commandToggle(3)
        }
        try? await Task.sleep(for: .milliseconds(700))
        await capture(dir, 1, region: panel.panel.frame.insetBy(dx: -48, dy: -48))

        panel.searchField.stringValue = "договор"
        model.setQuery("договор")
        try? await Task.sleep(for: .milliseconds(700))
        await capture(dir, 2, region: panel.panel.frame.insetBy(dx: -48, dy: -48))

        panel.hide()
        stage.orderOut(nil)
        return ["demo": "ok"]
    }

    // MARK: - Снятие

    private static func capture(_ dir: String, _ step: Int, region: NSRect? = nil, window: Int? = nil) async {
        var info: [String: Any] = ["step": step]
        var region = region
        // CLIPSTACK_DEMO_ASPECT=1.6 — кадр с полями до нужного соотношения сторон (обложка 16:10).
        if let r = region, let aspect = Double(ProcessInfo.processInfo.environment["CLIPSTACK_DEMO_ASPECT"] ?? ""), aspect > 0 {
            let w = max(r.width, r.height * aspect)
            region = NSRect(x: r.midX - w / 2, y: r.minY, width: w, height: w / aspect).offsetBy(dx: 0, dy: (r.height - w / aspect) / 2)
        }
        if let region, let screen = NSScreen.screens.first {
            // screencapture -R: точки, начало в левом верхнем углу главного экрана.
            info["rect"] = [Int(region.minX), Int(screen.frame.maxY - region.maxY), Int(region.width), Int(region.height)]
        }
        if let window { info["window"] = window }
        let base = (dir as NSString).appendingPathComponent("step-\(step)")
        if let data = try? JSONSerialization.data(withJSONObject: info) { try? data.write(to: URL(fileURLWithPath: base + ".json")) }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !FileManager.default.fileExists(atPath: base + ".done") {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func centre(_ window: NSWindow, on stage: NSWindow) {
        let f = stage.frame
        window.setFrameOrigin(NSPoint(x: f.midX - window.frame.width / 2, y: f.midY - window.frame.height / 2))
    }

    /// Фон под панелью — своё окно с градиентом: стекло панели размывает его, а не чужие окна.
    private static func makeStage() -> NSWindow {
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        w.isReleasedWhenClosed = false
        w.contentView = StageView(frame: NSRect(origin: .zero, size: frame.size))
        return w
    }

    final class StageView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let g = NSGradient(colors: [NSColor(srgbRed: 0.16, green: 0.22, blue: 0.52, alpha: 1),
                                        NSColor(srgbRed: 0.45, green: 0.30, blue: 0.70, alpha: 1),
                                        NSColor(srgbRed: 0.95, green: 0.55, blue: 0.45, alpha: 1)])
            g?.draw(in: bounds, angle: -35)
            NSColor(white: 1, alpha: 0.10).setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - 520, y: bounds.midY - 80, width: 640, height: 640)).fill()
            NSColor(srgbRed: 0.98, green: 0.80, blue: 0.40, alpha: 0.25).setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX + 120, y: bounds.midY - 420, width: 520, height: 520)).fill()
        }
    }

    // MARK: - Примеры

    private static func seed(_ store: Store) {
        let telegram = SourceApp(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        let safari = SourceApp(bundleID: "com.apple.Safari", name: "Safari")
        let mail = SourceApp(bundleID: "com.apple.mail", name: "Почта")
        let xcode = SourceApp(bundleID: "com.apple.dt.Xcode", name: "Xcode")
        let figma = SourceApp(bundleID: "com.figma.Desktop", name: "Figma")
        let terminal = SourceApp(bundleID: "com.apple.Terminal", name: "Терминал")
        let preview = SourceApp(bundleID: "com.apple.Preview", name: "Просмотр")
        let notes = SourceApp(bundleID: "com.apple.Notes", name: "Заметки")

        // От старых к новым: последний окажется наверху.
        var items: [([Representation], SourceApp, Double)] = [
            (text("Адрес офиса: Екатеринбург, ул. Ленина, 1, офис 101. Вход со двора, домофон 101."), notes, 3 * 86_400),
            (text("https://developer.apple.com/documentation/appkit"), safari, 2 * 86_400 + 600),
            (text("Договор поставки № 17 — финальная версия, правки юриста учтены."), mail, 26 * 3600),
            (text("#5E5CE6"), figma, 5 * 3600),
            (text("git commit -m \"Панель под значком в строке меню\""), terminal, 3 * 3600),
            (text("let store = try Store.open(at: dataDirectory)"), xcode, 2 * 3600),
            (text("Добрый день! Высылаю договор на согласование, жду комментарии до пятницы."), mail, 50 * 60),
            (text("https://github.com/groue/GRDB.swift"), safari, 25 * 60),
            (text("Созвон переносим на четверг, 15:00 — ссылку пришлю отдельно 👍"), telegram, 9 * 60),
        ]
        if let png = landscape() { items.insert(([Representation(pbIndex: 0, uti: UTI.png, data: png)], preview, 40 * 60), at: 7) }
        if let png = chart() { items.append(([Representation(pbIndex: 0, uti: UTI.png, data: png)], safari, 2 * 60)) }
        let now = Date()
        for (reps, app, age) in items {
            guard let c = Classifier.classify(Snapshot(representations: reps, changeCount: 0, source: app, date: now)) else { continue }
            if let data = c.imageData, let thumb = ImageTools.thumbnail(from: data) {
                try? store.blobs.writeThumb(thumb, hash: c.hash.hexString)
            }
            let r = try? store.ingest(c, source: app, at: now.addingTimeInterval(-age))
            if reps.first.flatMap({ String(data: $0.data, encoding: .utf8) })?.hasPrefix("Адрес офиса") == true, let id = r?.id {
                try? store.setPinned(id, true, at: now.addingTimeInterval(-age))
            }
        }
    }

    private static func text(_ s: String) -> [Representation] {
        [Representation(pbIndex: 0, uti: UTI.plainText, data: Data(s.utf8))]
    }

    private static func render(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> Data? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        draw(ctx)
        guard let cg = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    /// Пейзаж: небо, солнце, холмы.
    private static func landscape() -> Data? {
        render(1600, 1000) { c in
            let space = CGColorSpaceCreateDeviceRGB()
            if let sky = CGGradient(colorsSpace: space, colors: [CGColor(red: 0.98, green: 0.62, blue: 0.42, alpha: 1),
                                                                 CGColor(red: 0.40, green: 0.45, blue: 0.85, alpha: 1)] as CFArray,
                                    locations: [0, 1]) {
                c.drawLinearGradient(sky, start: CGPoint(x: 0, y: 300), end: CGPoint(x: 0, y: 1000), options: [])
            }
            c.setFillColor(CGColor(red: 1, green: 0.88, blue: 0.55, alpha: 1))
            c.fillEllipse(in: CGRect(x: 1050, y: 520, width: 220, height: 220))
            let hills: [(CGFloat, CGColor)] = [(520, CGColor(red: 0.33, green: 0.30, blue: 0.62, alpha: 1)),
                                               (400, CGColor(red: 0.22, green: 0.20, blue: 0.48, alpha: 1)),
                                               (260, CGColor(red: 0.13, green: 0.12, blue: 0.32, alpha: 1))]
            for (i, (top, color)) in hills.enumerated() {
                c.setFillColor(color)
                c.move(to: CGPoint(x: 0, y: 0))
                c.addLine(to: CGPoint(x: 0, y: top - 60))
                let shift = CGFloat(i) * 260
                c.addCurve(to: CGPoint(x: 1600, y: top - 20), control1: CGPoint(x: 450 + shift, y: top + 140),
                           control2: CGPoint(x: 1000 - shift / 2, y: top - 160))
                c.addLine(to: CGPoint(x: 1600, y: 0))
                c.closePath()
                c.fillPath()
            }
        }
    }

    /// Столбчатая диаграмма.
    private static func chart() -> Data? {
        render(1400, 900) { c in
            c.setFillColor(CGColor(red: 0.97, green: 0.97, blue: 0.99, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: 1400, height: 900))
            let values: [CGFloat] = [0.35, 0.52, 0.47, 0.68, 0.61, 0.82, 0.9]
            for (i, v) in values.enumerated() {
                c.setFillColor(i == values.count - 1 ? CGColor(red: 0.37, green: 0.36, blue: 0.90, alpha: 1)
                                                     : CGColor(red: 0.62, green: 0.64, blue: 0.93, alpha: 1))
                let path = CGPath(roundedRect: CGRect(x: 140 + CGFloat(i) * 170, y: 120, width: 110, height: 680 * v),
                                  cornerWidth: 18, cornerHeight: 18, transform: nil)
                c.addPath(path)
                c.fillPath()
            }
            c.setFillColor(CGColor(red: 0.8, green: 0.8, blue: 0.86, alpha: 1))
            c.fill(CGRect(x: 100, y: 110, width: 1200, height: 4))
        }
    }
}
