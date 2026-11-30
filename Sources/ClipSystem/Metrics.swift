import Foundation
import os
import Synchronization

/// Замеры задержек (раздел 3) и счётчики захвата. Пишутся и в `os_signpost`, и сюда — для «Диагностики».
public final class Metrics: Sendable {
    public static let shared = Metrics()
    public static let signposter = OSSignposter(subsystem: "local.clipstack", category: "perf")
    static let log = Logger(subsystem: "local.clipstack", category: "perf")

    public struct Snapshot: Sendable {
        public var lastCopyToSoundMs: Double?
        public var lastDetectToSoundMs: Double?
        public var lastCopyToVisibleMs: Double?
        public var lastHotkeyToPanelMs: Double?
        public var lastSearchMs: Double?
        public var lastPasteMs: Double?
        public var captured = 0
        public var skipped: [String: Int] = [:]
        public var slowReads = 0
        public var samples: [String: [Double]] = [:]
    }

    private let state = Mutex(Snapshot())

    public var snapshot: Snapshot { state.withLock { $0 } }

    public func record(_ key: String, _ ms: Double) {
        state.withLock { s in
            switch key {
            case "copy→sound": s.lastCopyToSoundMs = ms
            case "detect→sound": s.lastDetectToSoundMs = ms
            case "copy→visible": s.lastCopyToVisibleMs = ms
            case "hotkey→panel": s.lastHotkeyToPanelMs = ms
            case "search": s.lastSearchMs = ms
            case "paste": s.lastPasteMs = ms
            default: break
            }
            var arr = s.samples[key, default: []]
            arr.append(ms)
            if arr.count > 500 { arr.removeFirst(arr.count - 500) }
            s.samples[key] = arr
        }
        Metrics.log.info("\(key, privacy: .public) \(ms, format: .fixed(precision: 2), privacy: .public) ms")
    }

    public func countCaptured() { state.withLock { $0.captured += 1 } }
    public func countSkipped(_ reason: String) { state.withLock { $0.skipped[reason, default: 0] += 1 } }
    public func countSlowRead() { state.withLock { $0.slowReads += 1 } }

    public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    public static func ms(since start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds &- start) / 1e6 }
}
