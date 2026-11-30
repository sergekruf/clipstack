import AppKit
import AudioToolbox
import AVFoundation
import ClipCore
import os

/// Звук копирования и вставки (раздел 10).
///
/// Проигрывание — `AudioServicesPlaySystemSound`: 0,2 мс с любой очереди, звуки накладываются, а не обрывают
/// друг друга. `NSSound` здесь не годится: `stop()+play()` стоит ~20 мс (замер на macOS 27.2).
/// Громкость задаётся заранее пересчитанной копией файла (у системных звуков нет громкости на звук).
public final class SoundPlayer: @unchecked Sendable {
    public static let systemSoundsDirectory = URL(fileURLWithPath: "/System/Library/Sounds", isDirectory: true)

    private let lock = NSLock()
    private var captureID: SystemSoundID = 0
    private var pasteID: SystemSoundID = 0
    private var captureEnabled = true
    private var pasteEnabled = false
    private let cacheDirectory: URL
    private let log = Logger(subsystem: "local.clipstack", category: "sound")

    public init(cacheDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("ClipStackSounds")) {
        self.cacheDirectory = cacheDirectory
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    deinit {
        if captureID != 0 { AudioServicesDisposeSystemSoundID(captureID) }
        if pasteID != 0 { AudioServicesDisposeSystemSoundID(pasteID) }
    }

    public static func systemSoundNames() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: systemSoundsDirectory.path)) ?? []
        return files.filter { $0.hasSuffix(".aiff") || $0.hasSuffix(".caf") || $0.hasSuffix(".wav") }
            .map { ($0 as NSString).deletingPathExtension }.sorted()
    }

    static func url(name: String, customPath: String?) -> URL? {
        if let customPath, !customPath.isEmpty, FileManager.default.fileExists(atPath: customPath) {
            return URL(fileURLWithPath: customPath)
        }
        for ext in ["aiff", "caf", "wav"] {
            let u = systemSoundsDirectory.appendingPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    /// Копия файла с громкостью `volume` (0…1) в кэше; при 1 — исходный файл.
    func scaled(_ source: URL, volume: Double) -> URL {
        guard volume < 0.995 else { return source }
        let key = "\(source.path.hashValue)-\(Int(volume * 1000)).caf"
        let dest = cacheDirectory.appendingPathComponent(key)
        if FileManager.default.fileExists(atPath: dest.path) { return dest }
        do {
            let input = try AVAudioFile(forReading: source)
            let format = input.processingFormat
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(input.length)) else { return source }
            try input.read(into: buffer)
            if let channels = buffer.floatChannelData {
                let gain = Float(max(0, volume))
                for c in 0..<Int(format.channelCount) {
                    let p = channels[c]
                    for i in 0..<Int(buffer.frameLength) { p[i] *= gain }
                }
            }
            let output = try AVAudioFile(forWriting: dest, settings: format.settings,
                                         commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            try output.write(from: buffer)
            return dest
        } catch {
            log.error("Не удалось подготовить звук: \(error.localizedDescription, privacy: .public)")
            return source
        }
    }

    private func makeID(_ url: URL?) -> SystemSoundID {
        guard let url else { return 0 }
        var id: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr else { return 0 }
        // Не «звук интерфейса»: играет и при выключенных звуковых эффектах системы.
        var isUI: UInt32 = 0
        AudioServicesSetProperty(kAudioServicesPropertyIsUISound, UInt32(MemoryLayout<SystemSoundID>.size), &id,
                                 UInt32(MemoryLayout<UInt32>.size), &isUI)
        return id
    }

    /// Применяет настройки: готовит звуки заранее, чтобы проигрывание ничего не загружало.
    public func configure(_ settings: Settings) {
        let volume = max(0, min(1, settings.soundVolume))
        let captureURL = Self.url(name: settings.captureSoundName, customPath: settings.customSoundPath).map { scaled($0, volume: volume) }
        let pasteURL = Self.url(name: settings.pasteSoundName, customPath: nil).map { scaled($0, volume: volume) }
        let newCapture = makeID(captureURL)
        let newPaste = makeID(pasteURL)
        lock.lock()
        let old = (captureID, pasteID)
        captureID = newCapture
        pasteID = newPaste
        captureEnabled = settings.captureSoundEnabled && volume > 0
        pasteEnabled = settings.pasteSoundEnabled && volume > 0
        lock.unlock()
        if old.0 != 0 { AudioServicesDisposeSystemSoundID(old.0) }
        if old.1 != 0 { AudioServicesDisposeSystemSoundID(old.1) }
    }

    public func playCapture() {
        lock.lock()
        let id = captureEnabled ? captureID : 0
        lock.unlock()
        if id != 0 { AudioServicesPlaySystemSound(id) }
    }

    public func playPaste() {
        lock.lock()
        let id = pasteEnabled ? pasteID : 0
        lock.unlock()
        if id != 0 { AudioServicesPlaySystemSound(id) }
    }

    /// Проба звука из настроек.
    @MainActor
    public static func preview(name: String, customPath: String?, volume: Double) {
        guard let url = url(name: name, customPath: customPath), let s = NSSound(contentsOf: url, byReference: true) else { return }
        s.volume = Float(volume)
        s.play()
    }
}
