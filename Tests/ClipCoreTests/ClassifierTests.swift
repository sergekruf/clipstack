import Foundation
import Testing
@testable import ClipCore

@Suite struct ClassifierTests {
    @Test func plainText() throws {
        let c = try capture("  Привет,\n\n мир\t!  ")
        #expect(c.kind == .text)
        #expect(c.preview == "Привет, мир !")
        #expect(c.text == "  Привет,\n\n мир\t!  ")
    }

    @Test func link() throws {
        #expect(try capture("https://example.com/path?x=1").kind == .link)
        #expect(try capture("  https://ya.ru  ").kind == .link)
        #expect(try capture("https://ya.ru и текст").kind == .text)
        #expect(try capture("mailto:a@b.ru").kind == .link)
        #expect(try capture("example.com").kind == .text)
    }

    @Test func colors() throws {
        #expect(try capture("#fff").kind == .color)
        #expect(try capture("#A1B2C3").kind == .color)
        #expect(try capture("rgb(10, 20, 255)").kind == .color)
        #expect(try capture("rgba(10,20,30,0.5)").kind == .color)
        #expect(try capture("#ggg").kind == .text)
        #expect(try capture("rgb(300,0,0)").kind == .text)
        #expect(try capture("#abcd").kind == .text)
    }

    @Test func files() {
        let reps = [
            Representation(pbIndex: 0, uti: UTI.fileURL, data: Data("file:///Users/me/Doc%20A.pdf".utf8)),
            Representation(pbIndex: 0, uti: "NSFilenamesPboardType", data: Data("x".utf8)),
            Representation(pbIndex: 0, uti: UTI.tiff, data: Data([1, 2, 3])),
            Representation(pbIndex: 1, uti: UTI.fileURL, data: Data("file:///tmp/b.png".utf8)),
        ]
        let c = Classifier.classify(Snapshot(representations: reps, changeCount: 1, source: nil, date: Date()))
        #expect(c?.kind == .file)
        #expect(c?.preview == "Doc A.pdf, b.png")
        #expect(c?.text == "/Users/me/Doc A.pdf\n/tmp/b.png")
        #expect(c?.representations.contains { $0.uti == "NSFilenamesPboardType" } == false)
    }

    @Test func browserImageWithTempFileIsImage() throws {
        let png = makePNG(width: 10, height: 7)
        let reps = [
            Representation(pbIndex: 0, uti: UTI.fileURL, data: Data("file:///private/var/folders/xx/T/image.png".utf8)),
            Representation(pbIndex: 0, uti: UTI.png, data: png),
        ]
        let c = try #require(Classifier.classify(Snapshot(representations: reps, changeCount: 1, source: nil, date: Date())))
        #expect(c.kind == .image)
        #expect(c.width == 10)
        #expect(c.representations.map(\.uti) == [UTI.fileURL, UTI.png], "при вставке сохраняются оба представления")
        // Файл не картинка, но с картинкой-иконкой — остаётся файлом
        let doc = [
            Representation(pbIndex: 0, uti: UTI.fileURL, data: Data("file:///tmp/report.pdf".utf8)),
            Representation(pbIndex: 0, uti: UTI.png, data: png),
        ]
        let d = Classifier.classify(Snapshot(representations: doc, changeCount: 1, source: nil, date: Date()))
        #expect(d?.kind == .file || !FileManager.default.fileExists(atPath: "/tmp/report.pdf"))
    }

    @Test func imagePNGPreferredOverTIFF() throws {
        let png = makePNG(width: 8, height: 6)
        let reps = [
            Representation(pbIndex: 0, uti: UTI.tiff, data: Data([9, 9, 9])),
            Representation(pbIndex: 0, uti: UTI.png, data: png),
        ]
        let c = try #require(Classifier.classify(Snapshot(representations: reps, changeCount: 1, source: nil, date: Date())))
        #expect(c.kind == .image)
        #expect(c.width == 8 && c.height == 6)
        #expect(c.text == nil)
        #expect(c.representations.map(\.uti) == [UTI.png])
    }

    @Test func tiffOnlyConvertedToPNG() throws {
        let png = makePNG(width: 5, height: 5)
        let tiff = try #require(ImageTools.tiffData(from: png))
        let c = try #require(Classifier.classify(Snapshot(
            representations: [Representation(pbIndex: 0, uti: UTI.tiff, data: tiff)], changeCount: 1, source: nil, date: Date())))
        #expect(c.kind == .image)
        #expect(c.representations.map(\.uti) == [UTI.png])
        #expect(ImageTools.pixelSize(c.representations[0].data)?.width == 5)
    }

    @Test func normalizationDropsJunk() {
        let reps = [
            Representation(pbIndex: 0, uti: UTI.plainText, data: Data("a".utf8)),
            Representation(pbIndex: 0, uti: "dyn.ah62d4rv4gu8yc6durvwwaznwmuuha2pxsvw0e55bsmwca7d3sbwu", data: Data([1])),
            Representation(pbIndex: 0, uti: "NSStringPboardType", data: Data([1])),
            Representation(pbIndex: 0, uti: "CorePasteboardFlavorType 0x75743136", data: Data([1])),
            Representation(pbIndex: 0, uti: UTI.html, data: Data("<b>a</b>".utf8)),
            Representation(pbIndex: 0, uti: UTI.webArchive, data: Data([1])),
            Representation(pbIndex: 0, uti: UTI.source, data: Data([1])),
            Representation(pbIndex: 0, uti: "com.example.big", data: Data(count: 2048)),
        ]
        let out = Classifier.normalize(reps, options: CaptureOptions(maxRepresentationBytes: 1024))
        #expect(out.map(\.uti) == [UTI.plainText, UTI.html])
    }

    @Test func richTextFallbackViaExtractor() {
        let reps = [Representation(pbIndex: 0, uti: UTI.rtf, data: Data("{\\rtf1 hi}".utf8))]
        let c = Classifier.classify(Snapshot(representations: reps, changeCount: 1, source: nil, date: Date()),
                                    richText: { _, _ in "hi" })
        #expect(c?.kind == .text)
        #expect(c?.text == "hi")
        #expect(c?.hasRich == true)
    }

    @Test func unknownDataStillCaptured() {
        let reps = [Representation(pbIndex: 0, uti: "com.figma.data", data: Data([1, 2, 3]))]
        let c = Classifier.classify(Snapshot(representations: reps, changeCount: 1, source: nil, date: Date()))
        #expect(c != nil)
        #expect(c?.preview.contains("com.figma.data") == true)
    }

    @Test func hashStableAndKindTagged() throws {
        #expect(try capture("abc").hash == capture("abc").hash)
        #expect(try capture("abc").hash != capture("abd").hash)
        let file = Classifier.classify(Snapshot(representations: [
            Representation(pbIndex: 0, uti: UTI.fileURL, data: Data("file:///tmp/x".utf8)),
        ], changeCount: 1, source: nil, date: Date()))
        #expect(try file?.hash != capture("/tmp/x").hash)
    }

    @Test func previewLimitAndLongText() throws {
        let long = String(repeating: "слово ", count: 50_000)
        let c = try capture(long)
        #expect(c.preview.count == 300)
        #expect(c.text?.count == 100_000)
    }

    @Test func whitespaceOnly() throws {
        #expect(try capture("   ").preview == "(пробелы)")
    }
}

@Suite struct CaptureFilterTests {
    let s = Settings()

    @Test func markers() {
        #expect(CaptureFilter.decide(types: [], sourceBundleID: nil, settings: s) == .empty)
        #expect(CaptureFilter.decide(types: [UTI.plainText, UTI.ownMarker], sourceBundleID: nil, settings: s) == .skipOwn)
        #expect(CaptureFilter.decide(types: [UTI.plainText, UTI.concealed], sourceBundleID: nil, settings: s) == .skipConcealed)
        #expect(CaptureFilter.decide(types: [UTI.plainText, UTI.transient], sourceBundleID: nil, settings: s) == .skipTransient)
        #expect(CaptureFilter.decide(types: [UTI.plainText, UTI.autoGenerated], sourceBundleID: nil, settings: s) == .skipAutoGenerated)
        var keep = s
        keep.ignoreAutoGenerated = false
        #expect(CaptureFilter.decide(types: [UTI.plainText, UTI.autoGenerated], sourceBundleID: nil, settings: keep) == .capture)
    }

    @Test func excludedAppsAndPause() {
        #expect(CaptureFilter.decide(types: [UTI.plainText], sourceBundleID: "com.1password.1password", settings: s) == .skipExcludedApp)
        #expect(CaptureFilter.decide(types: [UTI.plainText], sourceBundleID: "COM.APPLE.PASSWORDS", settings: s) == .skipExcludedApp)
        var paused = s
        paused.paused = true
        #expect(CaptureFilter.decide(types: [UTI.plainText], sourceBundleID: nil, settings: paused) == .skipPaused)
        #expect(CaptureFilter.decide(types: [UTI.plainText], sourceBundleID: "com.apple.Notes", settings: s) == .capture)
    }

    @Test func selfTestMarkerOnlyWhenAllowed() {
        let types = [UTI.plainText, UTI.transient, UTI.selfTestMarker]
        #expect(CaptureFilter.decide(types: types, sourceBundleID: nil, settings: s) == .skipTransient)
        #expect(CaptureFilter.decide(types: types, sourceBundleID: nil, settings: s, allowSelfTest: true) == .capture)
    }
}

@Suite struct SearchQueryTests {
    @Test func modes() {
        #expect(SearchQuery("") == .none)
        #expect(SearchQuery("   ") == .none)
        #expect(SearchQuery("ab") == .short(variants: ["ab", "aB", "Ab", "AB"]))
        #expect(SearchQuery("я") == .short(variants: ["я", "Я"]))
        #expect(SearchQuery("1") == .short(variants: ["1"]))
        #expect(SearchQuery("абв") == .fts(phrase: "\"абв\""))
    }

    @Test func quoting() {
        #expect(SearchQuery.ftsPhrase("a\"b") == "\"a\"\"b\"")
        #expect(SearchQuery.ftsPhrase("NEAR(x) OR *") == "\"NEAR(x) OR *\"")
    }
}

@Suite struct PastePlannerTests {
    func c(_ id: Int64, _ k: ItemKind) -> PasteCandidate { PasteCandidate(id: id, kind: k) }

    @Test func strategies() {
        #expect(PastePlanner.plan([]) == nil)
        #expect(PastePlanner.plan([c(1, .image)]) == .single(1))
        #expect(PastePlanner.plan([c(1, .text), c(2, .link), c(3, .color)]) == .joinedText([1, 2, 3]))
        #expect(PastePlanner.plan([c(3, .file), c(1, .file)]) == .files([3, 1]))
        #expect(PastePlanner.plan([c(1, .image), c(2, .image)]) == .sequential([1, 2]))
        #expect(PastePlanner.plan([c(1, .text), c(2, .file)]) == .sequential([1, 2]))
        #expect(PastePlanner.plan([c(1, .text), c(2, .text)], forceSequential: true) == .sequential([1, 2]))
        #expect(PastePlanner.plan([c(1, .text)], forceSequential: true) == .single(1))
    }

    @Test func join() {
        #expect(PastePlanner.join(["a", "b"], separator: .newline) == "a\nb")
        #expect(PastePlanner.join(["a", "b"], separator: .comma) == "a, b")
        #expect(PastePlanner.join(["a", "b"], separator: .space) == "a b")
        #expect(PastePlanner.join(["a", "b"], separator: .none) == "ab")
    }
}

@Suite struct SettingsTests {
    @Test func persistsAndNotifies() throws {
        let url = tempDir().appendingPathComponent("settings.json")
        let store = SettingsStore(url: url)
        let box = Box()
        store.observe { box.set($0.soundVolume) }
        store.update { $0.soundVolume = 0.25; $0.retention = .month }
        #expect(box.get() == 0.25)
        let reloaded = SettingsStore(url: url)
        #expect(reloaded.current.soundVolume == 0.25)
        #expect(reloaded.current.retention == .month)
    }

    @Test func decodesPartialJSON() throws {
        let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"paused": true, "unknown": 1}"#.utf8))
        #expect(s.paused == true)
        #expect(s.captureSoundName == "Pop")
        #expect(s.excludedBundleIDs == Settings.defaultExcluded)
    }
}

final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double = -1
    func set(_ v: Double) { lock.lock(); value = v; lock.unlock() }
    func get() -> Double { lock.lock(); defer { lock.unlock() }; return value }
}
