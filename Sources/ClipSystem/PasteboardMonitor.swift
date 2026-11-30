import ClipCore
import CoreGraphics
import Dispatch
import Foundation
import os

/// Событие «копирование принято» — по нему играет звук.
public struct AcceptEvent: Sendable {
    /// Момент обнаружения изменения (наносекунды uptime).
    public var detectedAt: UInt64
    /// Момент нажатия ⌘C/⌘X по подсказке (секунды uptime, как `NSEvent.timestamp`), если был недавно.
    public var hintAt: TimeInterval?
    public var changeCount: Int
}

/// Опрос `changeCount` на собственной последовательной очереди (раздел 6).
///
/// Актор исполняется на `DispatchSerialQueue`, таймер — `DispatchSourceTimer` на той же очереди,
/// поэтому всё состояние изолировано компилятором, а интерфейс не участвует в захвате.
public actor PasteboardMonitor {
    public struct Timing: Sendable {
        public var normal: DispatchTimeInterval = .milliseconds(100)
        public var normalLeeway: DispatchTimeInterval = .milliseconds(20)
        public var idle: DispatchTimeInterval = .milliseconds(500)
        public var idleAfter: TimeInterval = 30
        public var burst: DispatchTimeInterval = .milliseconds(8)
        public var burstDuration: TimeInterval = 0.4
        /// Пока открыта панель — элемент должен появиться в ней за ≤ 100 мс.
        public var panelOpen: DispatchTimeInterval = .milliseconds(16)
        public var emptyRetries = 60
        public var emptyRetryDelay: TimeInterval = 0.005
        public var readAttempts = 3
        public init() {}
    }

    enum Mode: Equatable { case normal, idle, burst, panel }

    private let queue: DispatchSerialQueue
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let source: any PasteboardSource
    private let settings: SettingsStore
    private let frontmost: @Sendable () -> SourceApp?
    private let onAccepted: @Sendable (AcceptEvent) -> Void
    private let onSnapshot: @Sendable (Snapshot) -> Void
    private let timing: Timing
    private let allowSelfTest: Bool
    private let log = Logger(subsystem: "local.clipstack", category: "monitor")

    private var timer: DispatchSourceTimer?
    private var lastChangeCount: Int
    private var mode: Mode = .normal
    private var burstUntil: TimeInterval = 0
    private var lastHint: TimeInterval?
    private var ownChangeCounts: Set<Int> = []
    private var panelVisible = false
    private var ticks = 0

    public init(source: any PasteboardSource,
                settings: SettingsStore,
                timing: Timing = Timing(),
                allowSelfTest: Bool = ProcessInfo.processInfo.environment["CLIPSTACK_SELFTEST"] == "1",
                frontmost: @escaping @Sendable () -> SourceApp?,
                onAccepted: @escaping @Sendable (AcceptEvent) -> Void,
                onSnapshot: @escaping @Sendable (Snapshot) -> Void) {
        self.queue = DispatchSerialQueue(label: "local.clipstack.monitor", qos: .userInteractive)
        self.source = source
        self.settings = settings
        self.timing = timing
        self.allowSelfTest = allowSelfTest
        self.frontmost = frontmost
        self.onAccepted = onAccepted
        self.onSnapshot = onSnapshot
        self.lastChangeCount = source.changeCount
    }

    // MARK: - Управление

    public func start() {
        guard timer == nil else { return }
        lastChangeCount = source.changeCount
        let t = DispatchSource.makeTimerSource(flags: [], queue: queue)
        t.setEventHandler { [weak self] in
            self?.assumeIsolated { $0.tick() }
        }
        timer = t
        mode = .normal
        reschedule()
        t.resume()
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Подсказка от `CopyHintMonitor`: пользователь нажал ⌘C/⌘X — опрашиваем часто 400 мс.
    public nonisolated func hint(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        queue.async { [self] in
            self.assumeIsolated { $0.applyHint(timestamp) }
        }
    }

    /// Изменение буфера с этим `changeCount` — наша собственная запись.
    public nonisolated func markOwnWrite(changeCount: Int) {
        queue.async { [self] in
            _ = self.assumeIsolated { $0.ownChangeCounts.insert(changeCount) }
        }
    }

    /// Панель открыта — опрашиваем каждые 16 мс, закрыта — обычный режим.
    public nonisolated func setPanelVisible(_ visible: Bool) {
        queue.async { [self] in
            self.assumeIsolated { m in
                m.panelVisible = visible
                m.updateMode(force: true)
                if visible { m.tick() }
            }
        }
    }

    /// Немедленная проверка (для тестов и после пробуждения).
    public func checkNow() {
        tick()
    }

    // MARK: - Опрос

    private func applyHint(_ timestamp: TimeInterval) {
        lastHint = timestamp
        burstUntil = ProcessInfo.processInfo.systemUptime + timing.burstDuration
        if mode != .burst {
            mode = .burst
            reschedule()
        }
        tick()
    }

    private func reschedule() {
        guard let timer else { return }
        switch mode {
        case .normal: timer.schedule(deadline: .now() + timing.normal, repeating: timing.normal, leeway: timing.normalLeeway)
        case .idle: timer.schedule(deadline: .now() + timing.idle, repeating: timing.idle, leeway: .milliseconds(100))
        case .burst: timer.schedule(deadline: .now() + timing.burst, repeating: timing.burst, leeway: .milliseconds(1))
        case .panel: timer.schedule(deadline: .now() + timing.panelOpen, repeating: timing.panelOpen, leeway: .milliseconds(4))
        }
    }

    private func updateMode(force: Bool = false) {
        ticks &+= 1
        let now = ProcessInfo.processInfo.systemUptime
        var wanted = mode
        if now < burstUntil {
            wanted = .burst
        } else if panelVisible {
            wanted = .panel
        } else if mode == .burst || mode == .panel || force {
            wanted = .normal
        } else if ticks % 5 == 0 {
            wanted = Self.secondsSinceInput() > timing.idleAfter ? .idle : .normal
        }
        if wanted != mode {
            mode = wanted
            reschedule()
        }
    }

    static func secondsSinceInput() -> TimeInterval {
        guard let any = CGEventType(rawValue: ~UInt32(0)) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    private func tick() {
        let cc = source.changeCount
        if cc != lastChangeCount {
            handleChange(cc, depth: 0)
        }
        updateMode()
    }

    private func handleChange(_ changeCount: Int, depth: Int) {
        lastChangeCount = changeCount
        if ownChangeCounts.remove(changeCount) != nil {
            Metrics.shared.countSkipped("own")
            return
        }
        let detectedAt = Metrics.now()
        let signpostID = Metrics.signposter.makeSignpostID()
        let interval = Metrics.signposter.beginInterval("capture", id: signpostID)
        defer { Metrics.signposter.endInterval("capture", interval) }

        // Приложение могло сделать clearContents и ещё не записать данные — ждём.
        let typesStart = Metrics.now()
        var types = source.types()
        Metrics.shared.record("monitor.types", Metrics.ms(since: typesStart))
        var retries = 0
        while types.isEmpty && retries < timing.emptyRetries {
            Thread.sleep(forTimeInterval: timing.emptyRetryDelay)
            retries += 1
            let now = source.changeCount
            if now != changeCount {
                if depth < timing.readAttempts { handleChange(now, depth: depth + 1) }
                return
            }
            types = source.types()
        }
        if types.isEmpty {
            // Буфер очищен и так и не заполнен — ничего не пишем.
            Metrics.shared.countSkipped("empty")
            return
        }
        if retries > 0 { Metrics.shared.record("monitor.emptyRetries", Double(retries)) }
        let app = frontmost()
        let decision = CaptureFilter.decide(types: types, sourceBundleID: app?.bundleID, settings: settings.current,
                                            allowSelfTest: allowSelfTest)
        guard decision == .capture else {
            Metrics.shared.countSkipped(String(describing: decision))
            return
        }

        // Звук — сразу, до чтения данных и записи в базу.
        let hint = lastHint.flatMap { ProcessInfo.processInfo.systemUptime - $0 < 1.0 ? $0 : nil }
        onAccepted(AcceptEvent(detectedAt: detectedAt, hintAt: hint, changeCount: changeCount))
        lastHint = nil

        let readStart = Metrics.now()
        let reps = source.readRepresentations { !Classifier.isLegacyOrDynamic($0) }
        let readMs = Metrics.ms(since: readStart)
        Metrics.shared.record("monitor.read", readMs)
        if readMs > 2_000 {
            Metrics.shared.countSlowRead()
            log.warning("Медленное чтение буфера: \(Int(readMs), privacy: .public) мс")
        }
        let after = source.changeCount
        if after != changeCount {
            // Буфер сменился во время чтения — снимок выбрасываем, читаем новое содержимое.
            Metrics.shared.countSkipped("changedDuringRead")
            if depth < timing.readAttempts { handleChange(after, depth: depth + 1) }
            return
        }
        Metrics.shared.countCaptured()
        onSnapshot(Snapshot(representations: reps, changeCount: changeCount, source: app, date: Date()))
    }
}
