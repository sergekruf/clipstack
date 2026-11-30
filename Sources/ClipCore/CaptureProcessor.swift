import CoreGraphics
import Darwin
import Foundation
import os

/// Обработка снимка: классификация, миниатюра, запись в базу. Работает на своей очереди `.userInitiated`,
/// монитор после передачи снимка сразу свободен.
public final class CaptureProcessor: Sendable {
    public let store: Store
    private let settings: SettingsStore
    private let richText: Classifier.RichTextExtractor?
    private let queue = DispatchQueue(label: "local.clipstack.capture", qos: .userInitiated)
    private let log = Logger(subsystem: "local.clipstack", category: "capture")
    /// Необязательный приёмник замеров этапов (имя, мс).
    public let timing: (@Sendable (String, Double) -> Void)?

    public init(store: Store, settings: SettingsStore, richText: Classifier.RichTextExtractor? = nil,
                timing: (@Sendable (String, Double) -> Void)? = nil) {
        self.timing = timing
        self.store = store
        self.settings = settings
        self.richText = richText
        // Прогрев ImageIO/HEIC: первая миниатюра иначе стоит ~1 с.
        queue.async {
            if let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
               let img = ctx.makeImage(), let png = ImageTools.encode(img, type: .png) {
                _ = ImageTools.thumbnail(from: png, maxPixel: 32)
            }
        }
    }

    public func submit(_ snapshot: Snapshot, completion: (@Sendable (IngestResult?) -> Void)? = nil) {
        queue.async { [self] in
            let r = process(snapshot)
            completion?(r)
        }
    }

    /// Синхронная обработка (используется очередью и тестами).
    @discardableResult
    public func process(_ snapshot: Snapshot) -> IngestResult? {
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer { timing?("process.total", Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6) }
        guard let capture = Classifier.classify(snapshot, options: settings.current.captureOptions, richText: richText) else {
            return nil
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        timing?("process.classify", Double(t1 - t0) / 1e6)
        if capture.kind == .image, let data = capture.imageData {
            let hash = capture.hash.hexString
            if !store.blobs.hasThumb(hash), let thumb = ImageTools.thumbnail(from: data) {
                do { try store.blobs.writeThumb(thumb, hash: hash) } catch {
                    log.error("Не удалось записать миниатюру: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        let t2 = DispatchTime.now().uptimeNanoseconds
        timing?("process.thumbnail", Double(t2 - t1) / 1e6)
        do {
            defer {
                timing?("process.ingest", Double(DispatchTime.now().uptimeNanoseconds - t2) / 1e6)
                // Декодирование 4K оставляет десятки МБ в зонах malloc — возвращаем их системе.
                if capture.byteSize > 1_000_000 { malloc_zone_pressure_relief(nil, 0) }
            }
            return try store.ingest(capture, source: snapshot.source, at: snapshot.date)
        } catch {
            log.error("Ошибка записи захвата: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Переклассифицирует сохранённые ранее «файлы», в которых на самом деле картинка из браузера.
    public func reclassifyBrowserImages() {
        queue.async { [self] in
            guard let ids = try? store.fileItemsWithImageData() else { return }
            for id in ids {
                guard let reps = try? store.representations(id: id),
                      let c = Classifier.classify(Snapshot(representations: reps, changeCount: 0, source: nil, date: Date()),
                                                  options: settings.current.captureOptions, richText: richText),
                      c.kind == .image else { continue }
                if let data = c.imageData, !store.blobs.hasThumb(c.hash.hexString), let thumb = ImageTools.thumbnail(from: data) {
                    try? store.blobs.writeThumb(thumb, hash: c.hash.hexString)
                }
                try? store.applyClassification(id, c)
            }
        }
    }

    /// Ждёт, пока обработаются все отправленные снимки (для тестов и выхода).
    public func drain() {
        queue.sync {}
    }
}
