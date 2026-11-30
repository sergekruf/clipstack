import AppKit
import Foundation
import Testing
@testable import ClipCore
@testable import ClipSystem

final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [Snapshot] = []
    private var accepted: [(UInt64, AcceptEvent)] = []

    func add(_ s: Snapshot) { lock.lock(); snapshots.append(s); lock.unlock() }
    func accept(_ e: AcceptEvent) { lock.lock(); accepted.append((Metrics.now(), e)); lock.unlock() }
    var all: [Snapshot] { lock.lock(); defer { lock.unlock() }; return snapshots }
    var acceptedEvents: [(UInt64, AcceptEvent)] { lock.lock(); defer { lock.unlock() }; return accepted }
}

func waitUntil(timeout: TimeInterval = 3, _ cond: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return cond()
}

func uniquePasteboard() -> SystemPasteboard {
    SystemPasteboard.named("local.clipstack.test.\(UUID().uuidString)")
}

func write(_ pb: NSPasteboard, _ pairs: [(String, Data)]) -> Int {
    let t = Metrics.now()
    pb.clearContents()
    let item = NSPasteboardItem()
    for (t, d) in pairs { item.setData(d, forType: NSPasteboard.PasteboardType(t)) }
    pb.writeObjects([item])
    let cc = pb.changeCount
    Writes.shared.record(cc, t)
    return cc
}

func makeMonitor(_ source: SystemPasteboard, _ c: Collector, settings: SettingsStore = SettingsStore(url: nil),
                 app: SourceApp? = SourceApp(bundleID: "com.apple.Notes", name: "Заметки")) -> PasteboardMonitor {
    PasteboardMonitor(source: source, settings: settings, allowSelfTest: false,
                      frontmost: { app }, onAccepted: { c.accept($0) }, onSnapshot: { c.add($0) })
}

@Suite(.serialized) struct MonitorTests {
    @Test func capturesTextAndSkipsMarked() async throws {
        let pb = uniquePasteboard()
        let c = Collector()
        let m = makeMonitor(pb, c)
        await m.start()
        defer { Task { await m.stop() } }

        _ = write(pb.pasteboard, [(UTI.plainText, Data("привет".utf8)), (UTI.rtf, Data("{\\rtf1 привет}".utf8))])
        #expect(await waitUntil { c.all.count == 1 })
        let snap = try #require(c.all.first)
        #expect(snap.data(UTI.plainText).flatMap { String(data: $0, encoding: .utf8) } == "привет")
        #expect(snap.source?.bundleID == "com.apple.Notes")

        _ = write(pb.pasteboard, [(UTI.plainText, Data("пароль".utf8)), (UTI.concealed, Data())])
        _ = await waitUntil(timeout: 0.3) { false }
        _ = write(pb.pasteboard, [(UTI.plainText, Data("своё".utf8)), (UTI.ownMarker, Data())])
        _ = await waitUntil(timeout: 0.3) { false }
        _ = write(pb.pasteboard, [(UTI.plainText, Data("временное".utf8)), (UTI.transient, Data())])
        _ = await waitUntil(timeout: 0.3) { false }
        #expect(c.all.count == 1)
        #expect(c.acceptedEvents.count == 1, "звук только для принятых копирований")
    }

    @Test func ownWriteByChangeCountIsSkipped() async throws {
        let pb = uniquePasteboard()
        let c = Collector()
        let m = makeMonitor(pb, c)
        await m.start()
        let writer = PasteboardWriter(pb.pasteboard)
        let cc = writer.writeText("из ClipStack")
        m.markOwnWrite(changeCount: cc)
        _ = await waitUntil(timeout: 0.4) { false }
        #expect(c.all.isEmpty)
        await m.stop()
    }

    @Test func excludedAppAndPause() async throws {
        let pb = uniquePasteboard()
        let c = Collector()
        let settings = SettingsStore(url: nil)
        let m = makeMonitor(pb, c, settings: settings, app: SourceApp(bundleID: "com.1password.1password", name: "1Password"))
        await m.start()
        _ = write(pb.pasteboard, [(UTI.plainText, Data("secret".utf8))])
        _ = await waitUntil(timeout: 0.4) { false }
        #expect(c.all.isEmpty)
        await m.stop()

        let c2 = Collector()
        let m2 = makeMonitor(pb, c2, settings: settings)
        settings.update { $0.paused = true }
        await m2.start()
        _ = write(pb.pasteboard, [(UTI.plainText, Data("на паузе".utf8))])
        _ = await waitUntil(timeout: 0.4) { false }
        #expect(c2.all.isEmpty)
        settings.update { $0.paused = false }
        _ = write(pb.pasteboard, [(UTI.plainText, Data("после паузы".utf8))])
        #expect(await waitUntil { c2.all.count == 1 })
        await m2.stop()
    }

    @Test func multipleItemsAndImage() async throws {
        let pb = uniquePasteboard()
        let c = Collector()
        let m = makeMonitor(pb, c)
        await m.start()
        pb.pasteboard.clearContents()
        let a = NSPasteboardItem(); a.setString("file:///tmp/a.txt", forType: .fileURL)
        let b = NSPasteboardItem(); b.setString("file:///tmp/b.txt", forType: .fileURL)
        pb.pasteboard.writeObjects([a, b])
        #expect(await waitUntil { c.all.count == 1 })
        let snap = try #require(c.all.first)
        let cls = try #require(Classifier.classify(snap))
        #expect(cls.kind == .file)
        #expect(cls.text == "/tmp/a.txt\n/tmp/b.txt")
        await m.stop()
    }

    /// Пустой буфер после clearContents: монитор ждёт данные до 6 × 50 мс.
    @Test func emptyThenFilledIsCaptured() async throws {
        let pb = uniquePasteboard()
        let c = Collector()
        let m = makeMonitor(pb, c)
        await m.start()
        pb.pasteboard.clearContents()
        try await Task.sleep(for: .milliseconds(160))
        pb.pasteboard.setString("позже", forType: .string)
        #expect(await waitUntil { c.all.count == 1 })
        #expect(c.all.first.flatMap { $0.data(UTI.plainText) }.flatMap { String(data: $0, encoding: .utf8) } == "позже")
        await m.stop()
    }

    /// 200 копирований подряд с подсказкой ⌘C (режим с «Универсальным доступом») — ни одного пропуска.
    @Test func noMissesWith200HintedCopies() async throws {
        let pb = uniquePasteboard()
        let c = Collector()
        let m = makeMonitor(pb, c)
        await m.start()
        for i in 0..<200 {
            m.hint()
            try await Task.sleep(for: .milliseconds(5)) // ⌘C → приложение пишет в буфер
            _ = write(pb.pasteboard, [(UTI.plainText, Data("копия \(i)".utf8))])
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(await waitUntil { c.all.count == 200 })
        let texts = c.all.compactMap { $0.data(UTI.plainText).flatMap { String(data: $0, encoding: .utf8) } }
        let missing = Set((0..<200).map { "копия \($0)" }).subtracting(texts)
        if !missing.isEmpty { print("[debug] captured \(c.all.count), accepted \(c.acceptedEvents.count), missing: \(missing.sorted().prefix(10)) skipped: \(Metrics.shared.snapshot.skipped)") }
        #expect(texts == (0..<200).map { "копия \($0)" })
        await m.stop()
        let lat = latencies(c)
        print("[bench] ⌘C(подсказка) → звук: медиана \(f(median(lat))) мс, p95 \(f(percentile(lat, 0.95))) мс, макс \(f(lat.max() ?? 0)) мс")
        #expect(percentile(lat, 0.95) <= 30)
    }

    /// 200 копирований подряд без подсказки (нет «Универсального доступа»), темп 130 мс — без пропусков.
    @Test func noMissesWith200PlainCopies() async throws {
        let pb = uniquePasteboard()
        let c = Collector()
        let m = makeMonitor(pb, c)
        await m.start()
        for i in 0..<200 {
            _ = write(pb.pasteboard, [(UTI.plainText, Data("быстро \(i)".utf8))])
            try await Task.sleep(for: .milliseconds(130))
        }
        #expect(await waitUntil { c.all.count == 200 })
        await m.stop()
        let lat = latencies(c)
        print("[bench] копирование(без подсказки) → звук: медиана \(f(median(lat))) мс, p95 \(f(percentile(lat, 0.95))) мс, макс \(f(lat.max() ?? 0)) мс")
        #expect(percentile(lat, 0.95) <= 130)
    }

    /// Задержка «запись в буфер → звук» по моменту записи (у каждого снимка свой changeCount).
    func latencies(_ c: Collector) -> [Double] {
        c.acceptedEvents.compactMap { at, e in
            guard let w = Writes.shared.time(for: e.changeCount) else { return nil }
            return Double(at &- w) / 1e6
        }
    }
}

func f(_ x: Double) -> String { String(format: "%.1f", x) }
func median(_ xs: [Double]) -> Double { let s = xs.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
func percentile(_ xs: [Double], _ p: Double) -> Double {
    let s = xs.sorted(); guard !s.isEmpty else { return 0 }
    return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

/// Время каждой записи по changeCount (для замера задержки).
final class Writes: @unchecked Sendable {
    static let shared = Writes()
    private let lock = NSLock()
    private var times: [Int: UInt64] = [:]
    func record(_ cc: Int, _ t: UInt64) { lock.lock(); times[cc] = t; lock.unlock() }
    func time(for cc: Int) -> UInt64? { lock.lock(); defer { lock.unlock() }; return times[cc] }
}
