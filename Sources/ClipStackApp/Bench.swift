import AppKit
import ClipCore
import ClipSystem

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
            default: break
            }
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
        out["searchPerChar"] = stats(perChar)
        out["searchDetail"] = detail
        return out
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
