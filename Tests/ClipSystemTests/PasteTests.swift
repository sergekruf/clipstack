import AppKit
import Foundation
import Testing
@testable import ClipCore
@testable import ClipSystem

final class FakeInjector: KeystrokeInjecting, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String] = []
    let pasteboard: NSPasteboard
    var onPress: (@Sendable () -> Void)?
    init(_ pb: NSPasteboard) { pasteboard = pb }
    func pressCommandV() -> Bool {
        let s = pasteboard.string(forType: .string) ?? pasteboard.types?.map(\.rawValue).joined(separator: ",") ?? ""
        lock.lock(); snapshots.append(s); lock.unlock()
        onPress?()
        return true
    }
    var presses: [String] { lock.lock(); defer { lock.unlock() }; return snapshots }
}

final class PID: @unchecked Sendable {
    private let lock = NSLock()
    private var v: pid_t = 100
    var value: pid_t { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
}

@MainActor
@Suite(.serialized) struct PasteTests {
    let pb = NSPasteboard(name: NSPasteboard.Name("local.clipstack.test.paste.\(UUID().uuidString)"))
    let settings: SettingsStore = {
        let s = SettingsStore(url: nil)
        s.update { $0.pasteDelayMs = 0; $0.sequentialPauseMs = 50 }
        return s
    }()

    func makeStore() throws -> Store {
        try Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent("clipstack-paste-\(UUID().uuidString)"))
    }

    func add(_ store: Store, _ reps: [Representation]) throws -> PasteCandidate {
        let c = try #require(Classifier.classify(Snapshot(representations: reps, changeCount: 1, source: nil, date: Date())))
        return PasteCandidate(id: try store.ingest(c, source: nil).id, kind: c.kind)
    }

    func text(_ s: String, rich: Bool = false) -> [Representation] {
        var r = [Representation(pbIndex: 0, uti: UTI.plainText, data: Data(s.utf8))]
        if rich { r.insert(Representation(pbIndex: 0, uti: UTI.rtf, data: Data("{\\rtf1 \(s)}".utf8)), at: 0) }
        return r
    }

    func executor(_ store: Store, _ inj: FakeInjector, pid: PID = PID(), trusted: Bool = true, own: OwnLog = OwnLog(),
                  remote: Bool = false, refocus: @escaping @MainActor () async -> Void = {}) -> PasteExecutor {
        PasteExecutor(store: store, writer: PasteboardWriter(pb), injector: inj, settings: settings,
                      frontmostPID: { pid.value }, markOwnWrite: { own.add($0) }, isTrusted: { trusted },
                      isRemoteTarget: { remote }, remoteSyncMs: 200, refocusTarget: refocus)
    }

    @Test func singleKeepsAllRepresentationsAndMarker() async throws {
        let store = try makeStore()
        let a = try add(store, text("жирный", rich: true))
        let inj = FakeInjector(pb)
        let own = OwnLog()
        let out = await executor(store, inj, own: own).execute(.init(items: [a])) {}
        #expect(out == .pasted(count: 1))
        #expect(inj.presses == ["жирный"])
        let types = pb.types?.map(\.rawValue) ?? []
        #expect(types.contains(UTI.rtf))
        #expect(types.contains(UTI.ownMarker))
        #expect(own.values == [pb.changeCount])
    }

    @Test func plainTextOnly() async throws {
        let store = try makeStore()
        let a = try add(store, text("без формата", rich: true))
        let inj = FakeInjector(pb)
        _ = await executor(store, inj).execute(.init(items: [a], plainText: true)) {}
        let types = Set(pb.types?.map(\.rawValue) ?? [])
        #expect(types.contains(UTI.plainText))
        #expect(!types.contains(UTI.rtf))
    }

    @Test func joinedTextOnePaste() async throws {
        let store = try makeStore()
        let a = try add(store, text("первый"))
        let b = try add(store, text("https://example.com"))
        let c = try add(store, text("третий"))
        let inj = FakeInjector(pb)
        settings.update { $0.joinSeparator = .newline }
        let out = await executor(store, inj).execute(.init(items: [c, a, b])) {}
        #expect(out == .pasted(count: 3))
        #expect(inj.presses == ["третий\nпервый\nhttps://example.com"])
    }

    @Test func filesOneRecord() async throws {
        let store = try makeStore()
        let f1 = try add(store, [Representation(pbIndex: 0, uti: UTI.fileURL, data: Data("file:///tmp/a.txt".utf8))])
        let f2 = try add(store, [Representation(pbIndex: 0, uti: UTI.fileURL, data: Data("file:///tmp/b.txt".utf8))])
        let inj = FakeInjector(pb)
        let out = await executor(store, inj).execute(.init(items: [f1, f2])) {}
        #expect(out == .pasted(count: 2))
        #expect(inj.presses.count == 1)
        let urls = (pb.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
        #expect(urls.map(\.path) == ["/tmp/a.txt", "/tmp/b.txt"])
    }

    @Test func imagesSequentialWithLazyTIFF() async throws {
        let store = try makeStore()
        let i1 = try add(store, [Representation(pbIndex: 0, uti: UTI.png, data: makeTestPNG(seed: 1))])
        let i2 = try add(store, [Representation(pbIndex: 0, uti: UTI.png, data: makeTestPNG(seed: 2))])
        let t = try add(store, text("текст"))
        let inj = FakeInjector(pb)
        let out = await executor(store, inj).execute(.init(items: [i1, t, i2])) {}
        #expect(out == .pasted(count: 3))
        #expect(inj.presses.count == 3)
        #expect(inj.presses[1] == "текст")
        // TIFF отдаётся лениво по запросу читателя
        #expect(pb.data(forType: .tiff).map { ImageTools.pixelSize($0) != nil } == true)
    }

    @Test func sequentialAbortsWhenAppChanges() async throws {
        let store = try makeStore()
        let items = try (0..<4).map { try add(store, text("элемент \($0)")) }
        let inj = FakeInjector(pb)
        let pid = PID()
        inj.onPress = { if inj.presses.count == 2 { pid.value = 999 } }
        let out = await executor(store, inj, pid: pid).execute(.init(items: items, forceSequential: true)) {}
        #expect(out == .aborted(pastedBefore: 2))
        #expect(inj.presses == ["элемент 0", "элемент 1"])
    }

    /// ⌘ нажимается и отпускается отдельными событиями — иначе «Общий экран» передаёт просто «v».
    @Test func commandKeyIsPressedAndReleased() throws {
        let events = try #require(KeystrokeInjector.commandVEvents())
        #expect(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
        #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [55, 9, 9, 55])
        #expect(events.map { $0.flags.contains(.maskCommand) } == [true, true, true, false])
        #expect(events.allSatisfy { $0.flags.isDisjoint(with: [.maskShift, .maskAlternate, .maskControl]) })
    }

    @Test func remoteTargetWaitsForClipboardSync() async throws {
        #expect(PasteExecutor.needsRemoteSync(bundleID: "com.apple.ScreenSharing"))
        #expect(!PasteExecutor.needsRemoteSync(bundleID: "com.apple.finder"))
        let store = try makeStore()
        let a = try add(store, text("раз"))
        let b = try add(store, text("два"))
        let inj = FakeInjector(pb)
        let clock = ContinuousClock()
        let single = await clock.measure {
            _ = await executor(store, inj, remote: true).execute(.init(items: [a])) {}
        }
        #expect(single >= .milliseconds(200))
        // По одному: ожидание после каждой записи в буфер
        var synced: [String] = []
        let refocus: @MainActor () async -> Void = { synced.append(self.pb.string(forType: .string) ?? "") }
        let seq = await clock.measure {
            _ = await executor(store, inj, remote: true, refocus: refocus).execute(.init(items: [a, b], forceSequential: true)) {}
        }
        #expect(seq >= .milliseconds(600))
        // Фокус возвращается цели после каждой записи: «Общий экран» читает буфер только в этот момент
        #expect(synced == ["раз", "два"])
        #expect(inj.presses == ["раз", "раз", "два"])
    }

    @Test func withoutAccessibilityOnlyCopies() async throws {
        let store = try makeStore()
        let a = try add(store, text("в буфер"))
        let inj = FakeInjector(pb)
        var hidden = false
        let out = await executor(store, inj, trusted: false).execute(.init(items: [a])) { hidden = true }
        #expect(out == .copiedOnly(needsPermission: true))
        #expect(inj.presses.isEmpty)
        #expect(hidden)
        #expect(pb.string(forType: .string) == "в буфер")
        let copy = await executor(store, inj, trusted: true).execute(.init(items: [a], copyOnly: true)) {}
        #expect(copy == .copiedOnly(needsPermission: false))
        #expect(inj.presses.isEmpty)
    }

    @Test func pasteUpdatesCounters() async throws {
        let store = try makeStore()
        let a = try add(store, text("счётчик"))
        _ = await executor(store, FakeInjector(pb)).execute(.init(items: [a])) {}
        try await Task.sleep(for: .milliseconds(200))
        #expect(try store.detail(id: a.id)?.pasteCount == 1)
    }
}

final class OwnLog: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [Int] = []
    func add(_ x: Int) { lock.lock(); v.append(x); lock.unlock() }
    var values: [Int] { lock.lock(); defer { lock.unlock() }; return v }
}

func makeTestPNG(seed: Int) -> Data {
    guard let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return Data() }
    ctx.setFillColor(CGColor(red: CGFloat(seed) / 10, green: 0.5, blue: 0.5, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    guard let img = ctx.makeImage() else { return Data() }
    return ImageTools.encode(img, type: .png) ?? Data()
}

@Suite struct RichTextTests {
    @Test func stripsHTML() {
        #expect(RichText.stripHTML("<p>Привет&nbsp;<b>мир</b></p><script>x()</script>") == "Привет мир")
    }

    @Test func rtfToPlain() {
        let rtf = Data("{\\rtf1\\ansi Hello \\b world\\b0}".utf8)
        #expect(RichText.extractor(rtf, UTI.rtf)?.contains("Hello world") == true)
    }
}
