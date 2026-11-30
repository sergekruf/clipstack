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

    public init(store: Store, settings: SettingsStore, richText: Classifier.RichTextExtractor? = nil) {
        self.store = store
        self.settings = settings
        self.richText = richText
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
        guard let capture = Classifier.classify(snapshot, options: settings.current.captureOptions, richText: richText) else {
            return nil
        }
        if capture.kind == .image, let data = capture.imageData {
            let hash = capture.hash.hexString
            if !store.blobs.hasThumb(hash), let thumb = ImageTools.thumbnail(from: data) {
                do { try store.blobs.writeThumb(thumb, hash: hash) } catch {
                    log.error("Не удалось записать миниатюру: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        do {
            return try store.ingest(capture, source: snapshot.source, at: snapshot.date)
        } catch {
            log.error("Ошибка записи захвата: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Ждёт, пока обработаются все отправленные снимки (для тестов и выхода).
    public func drain() {
        queue.sync {}
    }
}
