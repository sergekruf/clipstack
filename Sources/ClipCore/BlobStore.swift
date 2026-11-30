import Foundation

/// Файлы больших данных `blobs/ab/<sha256>` и миниатюр `thumbs/<hash>.heic`.
public struct BlobStore: Sendable {
    public let blobsURL: URL
    public let thumbsURL: URL
    private let tmpURL: URL

    public init(root: URL) throws {
        blobsURL = root.appendingPathComponent("blobs", isDirectory: true)
        thumbsURL = root.appendingPathComponent("thumbs", isDirectory: true)
        tmpURL = root.appendingPathComponent("tmp", isDirectory: true)
        let fm = FileManager.default
        for dir in [blobsURL, thumbsURL, tmpURL] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // Остатки незавершённых записей после сбоя.
        if let leftovers = try? fm.contentsOfDirectory(at: tmpURL, includingPropertiesForKeys: nil) {
            for f in leftovers { try? fm.removeItem(at: f) }
        }
    }

    public func blobURL(_ hash: String) -> URL {
        let prefix = String(hash.prefix(2))
        return blobsURL.appendingPathComponent(prefix, isDirectory: true).appendingPathComponent(hash)
    }

    public func thumbURL(_ hash: String) -> URL {
        thumbsURL.appendingPathComponent(hash + ".heic")
    }

    /// Атомарная запись: временный файл → rename. Повторная запись того же хеша ничего не делает.
    public func writeBlob(_ data: Data, hash: String) throws {
        let dest = blobURL(hash)
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) { return }
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try atomicWrite(data, to: dest)
    }

    public func readBlob(_ hash: String) -> Data? {
        try? Data(contentsOf: blobURL(hash), options: .mappedIfSafe)
    }

    public func writeThumb(_ data: Data, hash: String) throws {
        let dest = thumbURL(hash)
        if FileManager.default.fileExists(atPath: dest.path) { return }
        try atomicWrite(data, to: dest)
    }

    public func hasThumb(_ hash: String) -> Bool {
        FileManager.default.fileExists(atPath: thumbURL(hash).path)
    }

    private func atomicWrite(_ data: Data, to dest: URL) throws {
        let tmp = tmpURL.appendingPathComponent(UUID().uuidString)
        try data.write(to: tmp)
        do {
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            if !FileManager.default.fileExists(atPath: dest.path) { throw error }
        }
    }

    /// Все хеши, лежащие в `blobs/`.
    public func allBlobHashes() -> [String] {
        let fm = FileManager.default
        guard let prefixes = try? fm.contentsOfDirectory(atPath: blobsURL.path) else { return [] }
        var out: [String] = []
        for p in prefixes {
            let dir = blobsURL.appendingPathComponent(p)
            if let files = try? fm.contentsOfDirectory(atPath: dir.path) {
                out.append(contentsOf: files.filter { !$0.hasPrefix(".") })
            }
        }
        return out
    }

    public func allThumbHashes() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: thumbsURL.path)) ?? []
        return files.filter { $0.hasSuffix(".heic") }.map { String($0.dropLast(5)) }
    }

    public func removeBlob(_ hash: String) {
        try? FileManager.default.removeItem(at: blobURL(hash))
    }

    public func removeThumb(_ hash: String) {
        try? FileManager.default.removeItem(at: thumbURL(hash))
    }

    public func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if v?.isRegularFile == true { total += Int64(v?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }
}
