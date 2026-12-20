import AppKit
import ClipCore
import os

/// Выполнение вставки (раздел 9): запись в буфер → скрыть панель → пауза → ⌘V; проверка целевого приложения.
@MainActor
public final class PasteExecutor {
    public enum Outcome: Equatable, Sendable {
        case pasted(count: Int)
        /// Только положили в буфер: нет «Универсального доступа» или запрошено ⌘C.
        case copiedOnly(needsPermission: Bool)
        /// Пользователь переключился на другое приложение — последовательность прервана.
        case aborted(pastedBefore: Int)
        case failed
    }

    public struct Request: Sendable {
        public var items: [PasteCandidate]
        public var plainText: Bool
        public var forceSequential: Bool
        public var copyOnly: Bool
        /// Отметка времени нажатия Enter (наносекунды uptime) — для замера бюджета.
        public var startedAt: UInt64

        public init(items: [PasteCandidate], plainText: Bool = false, forceSequential: Bool = false,
                    copyOnly: Bool = false, startedAt: UInt64 = Metrics.now()) {
            self.items = items
            self.plainText = plainText
            self.forceSequential = forceSequential
            self.copyOnly = copyOnly
            self.startedAt = startedAt
        }
    }

    /// «Общий экран»: буфер передаётся на другой Mac не мгновенно, ⌘V раньше времени вставит старое содержимое.
    public nonisolated static func needsRemoteSync(bundleID: String?) -> Bool {
        bundleID == "com.apple.ScreenSharing"
    }

    private let store: Store
    private let writer: PasteboardWriter
    private let injector: any KeystrokeInjecting
    private let settings: SettingsStore
    private let frontmostPID: @Sendable () -> pid_t
    private let markOwnWrite: @Sendable (Int) -> Void
    private let isTrusted: @Sendable () -> Bool
    private let isRemoteTarget: @Sendable () -> Bool
    private let remoteSyncMs: Int
    private let refocusTarget: @MainActor () async -> Void
    private let sound: SoundPlayer?
    private let log = Logger(subsystem: "local.clipstack", category: "paste")
    public private(set) var isRunning = false

    public init(store: Store, writer: PasteboardWriter, injector: any KeystrokeInjecting, settings: SettingsStore,
                frontmostPID: @escaping @Sendable () -> pid_t, markOwnWrite: @escaping @Sendable (Int) -> Void,
                isTrusted: @escaping @Sendable () -> Bool = { Permissions.isAccessibilityTrusted },
                isRemoteTarget: @escaping @Sendable () -> Bool = { false }, remoteSyncMs: Int = 700,
                refocusTarget: @escaping @MainActor () async -> Void = {}, sound: SoundPlayer? = nil) {
        self.store = store
        self.writer = writer
        self.injector = injector
        self.settings = settings
        self.frontmostPID = frontmostPID
        self.markOwnWrite = markOwnWrite
        self.isTrusted = isTrusted
        self.isRemoteTarget = isRemoteTarget
        self.remoteSyncMs = remoteSyncMs
        self.refocusTarget = refocusTarget
        self.sound = sound
    }

    /// `hide` вызывается перед первым ⌘V (скрыть панель — фокус возвращается в целевое приложение).
    public func execute(_ request: Request, hide: @MainActor () -> Void) async -> Outcome {
        guard !isRunning, let strategy = PastePlanner.plan(request.items, forceSequential: request.forceSequential) else {
            return .failed
        }
        isRunning = true
        defer { isRunning = false }
        let target = frontmostPID()
        let remote = isRemoteTarget()
        let s = settings.current
        let delayMs = remote ? max(s.pasteDelayMs, remoteSyncMs) : s.pasteDelayMs
        let signpost = Metrics.signposter.beginInterval("paste")
        defer { Metrics.signposter.endInterval("paste", signpost) }

        let canPaste = !request.copyOnly && isTrusted()

        switch strategy {
        case .single(let id):
            guard let reps = await load(id) else { return .failed }
            commit(writer.write(reps, plainTextOnly: request.plainText))
            return await finish(ids: [id], canPaste: canPaste, request: request, hide: hide, target: target, delayMs: delayMs)

        case .joinedText(let ids):
            var texts: [String] = []
            for id in ids {
                guard let reps = await load(id) else { continue }
                if let t = PasteboardWriter.plainText(from: reps) { texts.append(t) }
            }
            commit(writer.writeText(PastePlanner.join(texts, separator: s.joinSeparator)))
            return await finish(ids: ids, canPaste: canPaste, request: request, hide: hide, target: target, delayMs: delayMs)

        case .files(let ids):
            var urls: [URL] = []
            for id in ids {
                guard let reps = await load(id) else { continue }
                urls += reps.filter { $0.uti == UTI.fileURL }.compactMap { Classifier.filePath(from: $0.data) }
                    .map { URL(fileURLWithPath: $0) }
            }
            if request.plainText {
                commit(writer.writeText(urls.map(\.path).joined(separator: s.joinSeparator.string)))
            } else {
                commit(writer.writeFiles(urls))
            }
            return await finish(ids: ids, canPaste: canPaste, request: request, hide: hide, target: target, delayMs: delayMs)

        case .sequential(let ids):
            guard canPaste else {
                // Без разрешения вставить по одному нельзя — кладём в буфер первый.
                if let first = ids.first, let reps = await load(first) {
                    commit(writer.write(reps, plainTextOnly: request.plainText))
                }
                hide()
                return .copiedOnly(needsPermission: !request.copyOnly)
            }
            hide()
            var pasted: [Int64] = []
            for (i, id) in ids.enumerated() {
                guard let reps = await load(id) else { continue }
                if i == 0 {
                    try? await Task.sleep(for: .milliseconds(s.pasteDelayMs))
                }
                guard frontmostPID() == target else {
                    log.notice("Активное приложение сменилось — вставка прервана после \(pasted.count, privacy: .public)")
                    markPasted(pasted)
                    return .aborted(pastedBefore: pasted.count)
                }
                commit(writer.write(reps, plainTextOnly: request.plainText))
                if remote {
                    // Панель уже скрыта: чтобы «Общий экран» заметил новую запись, его окно должно снова получить фокус.
                    await refocusTarget()
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard frontmostPID() == target else {
                        markPasted(pasted)
                        return .aborted(pastedBefore: pasted.count)
                    }
                }
                _ = injector.pressCommandV()
                if i == 0 { Metrics.shared.record("paste", Metrics.ms(since: request.startedAt)) }
                pasted.append(id)
                if i < ids.count - 1 {
                    // Другой Mac может запросить данные только при вставке — не заменяем буфер, пока он их забирает.
                    try? await Task.sleep(for: .milliseconds(remote ? max(s.sequentialPauseMs, remoteSyncMs) : s.sequentialPauseMs))
                }
            }
            sound?.playPaste()
            markPasted(pasted)
            return .pasted(count: pasted.count)
        }
    }

    private func finish(ids: [Int64], canPaste: Bool, request: Request, hide: @MainActor () -> Void,
                        target: pid_t, delayMs: Int) async -> Outcome {
        hide()
        guard canPaste else {
            return .copiedOnly(needsPermission: !request.copyOnly)
        }
        try? await Task.sleep(for: .milliseconds(delayMs))
        guard frontmostPID() == target else { return .aborted(pastedBefore: 0) }
        guard injector.pressCommandV() else { return .failed }
        Metrics.shared.record("paste", Metrics.ms(since: request.startedAt))
        sound?.playPaste()
        markPasted(ids)
        return .pasted(count: ids.count)
    }

    private func commit(_ changeCount: Int) {
        markOwnWrite(changeCount)
    }

    private func load(_ id: Int64) async -> [Representation]? {
        let store = self.store
        return await Task.detached(priority: .userInitiated) { try? store.representations(id: id) }.value
    }

    private func markPasted(_ ids: [Int64]) {
        guard !ids.isEmpty else { return }
        let store = self.store
        Task.detached(priority: .utility) { try? store.markPasted(ids) }
    }
}
