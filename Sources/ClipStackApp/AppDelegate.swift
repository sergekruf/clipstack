import AppKit
import ClipCore
import ClipSystem
import KeyboardShortcuts
import os
import UserNotifications

extension KeyboardShortcuts.Name {
    static var togglePanel: Self { Self("togglePanel") }
}

/// Отметка обнаружения последнего копирования — для бюджета «копирование → виден в панели».
final class CaptureClock: @unchecked Sendable {
    static let shared = CaptureClock()
    private let lock = NSLock()
    private var detectedAt: UInt64?

    func recordDetected(_ t: UInt64) {
        lock.lock(); detectedAt = t; lock.unlock()
    }

    func recordVisible() {
        lock.lock()
        let t = detectedAt
        detectedAt = nil
        lock.unlock()
        guard let t else { return }
        let ms = Metrics.ms(since: t)
        if ms < 5_000 { Metrics.shared.record("copy→visible", ms) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let showNotification = Notification.Name("local.clipstack.show")
    let log = Logger(subsystem: "local.clipstack", category: "app")

    private(set) var store: Store?
    let settings: SettingsStore
    let sound: SoundPlayer
    let frontmost = FrontmostAppTracker()
    private(set) var monitor: PasteboardMonitor?
    private(set) var processor: CaptureProcessor?
    private(set) var executor: PasteExecutor?
    private(set) var model: HistoryModel?
    private(set) var panel: PanelController?
    private var hintMonitor: CopyHintMonitor?
    private var statusItem: NSStatusItem?
    private var pauseItem: NSMenuItem?
    private var cleanupTimer: Timer?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var wasTrusted = Permissions.isAccessibilityTrusted
    private var trustTimer: Timer?
    private var appNapActivity: (any NSObjectProtocol)?
    let dataDirectory: URL
    var recoveredDatabase: URL?

    override init() {
        let env = ProcessInfo.processInfo.environment
        if let custom = env["CLIPSTACK_DATA_DIR"], !custom.isEmpty {
            dataDirectory = URL(fileURLWithPath: custom, isDirectory: true)
        } else {
            dataDirectory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/ClipStack", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        settings = SettingsStore(url: dataDirectory.appendingPathComponent("settings.json"))
        sound = SoundPlayer(cacheDirectory: dataDirectory.appendingPathComponent("sounds", isDirectory: true))
        super.init()
    }

    // MARK: - Запуск

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !Bench.isActive, handOffToRunningInstance() { return }
        installMainMenu()

        do {
            let (store, recovered) = try Store.open(directory: dataDirectory)
            self.store = store
            recoveredDatabase = recovered
        } catch {
            log.fault("Не удалось открыть базу: \(error.localizedDescription, privacy: .public)")
            showFatal("Не удалось открыть базу истории", error.localizedDescription)
            return
        }
        guard let store else { return }

        sound.configure(settings.current)
        frontmost.start()
        // App Nap растягивает таймеры фонового агента — опрос буфера начинает пропускать копирования.
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep], reason: "Отслеживание буфера обмена")

        let model = HistoryModel(store: store)
        self.model = model
        let panel = PanelController(store: store, model: model)
        self.panel = panel
        panel.onPaste = { [weak self] req in self?.paste(req) }
        panel.onOpenSettings = { [weak self] in self?.openSettings() }

        let processor = CaptureProcessor(store: store, settings: settings, richText: RichText.extractor,
                                         timing: { name, ms in Metrics.shared.record(name, ms) })
        self.processor = processor
        processor.reclassifyBrowserImages()
        store.observe { change in model.storeChanged(change) }

        let sound = self.sound
        let frontmost = self.frontmost
        var timing = PasteboardMonitor.Timing()
        if Bench.isActive { timing.idleAfter = .infinity }
        let monitor = PasteboardMonitor(
            source: SystemPasteboard(.general), settings: settings, timing: timing,
            frontmost: { frontmost.app },
            onAccepted: { event in
                let soundStart = Metrics.now()
                sound.playCapture()
                Metrics.shared.record("sound.play", Metrics.ms(since: soundStart))
                if Bench.isActive { Bench.EventLog.shared.add("accept \(Metrics.now()) \(event.changeCount)") }
                let detectToSound = Metrics.ms(since: event.detectedAt)
                Metrics.shared.record("detect→sound", detectToSound)
                if let hint = event.hintAt {
                    Metrics.shared.record("copy→sound", (ProcessInfo.processInfo.systemUptime - hint) * 1000)
                }
                CaptureClock.shared.recordDetected(event.detectedAt)
            },
            onSnapshot: { snapshot in processor.submit(snapshot) })
        self.monitor = monitor
        Task { await monitor.start() }

        panel.statusItemFrame = { [weak self] in
            guard let button = self?.statusItem?.button, let window = button.window else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }
        panel.onVisibilityChanged = { [weak self] visible in
            monitor.setPanelVisible(visible)
            self?.scheduleIdleTrim(panelVisible: visible)
        }
        let hint = CopyHintMonitor { ts in monitor.hint(at: ts) }
        hint.start()
        hintMonitor = hint

        let bouncer = FocusBouncer()
        executor = PasteExecutor(store: store, writer: PasteboardWriter(.general), injector: KeystrokeInjector(),
                                 settings: settings, frontmostPID: { frontmost.pid },
                                 markOwnWrite: { cc in monitor.markOwnWrite(changeCount: cc) },
                                 isRemoteTarget: { PasteExecutor.needsRemoteSync(bundleID: frontmost.app?.bundleID) },
                                 refocusTarget: { await bouncer.bounce() },
                                 sound: sound)

        settings.observe { [weak self] s in
            Task { @MainActor in self?.settingsChanged(s) }
        }

        setupHotkey()
        setupStatusItem()
        model.bootstrap()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated { if self?.panel?.isVisible == false { self?.panel?.prewarm() } }
        }
        scheduleCleanup()
        watchAccessibility()

        DistributedNotificationCenter.default().addObserver(forName: Self.showNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel?.show() }
        }

        if let recovered = recoveredDatabase {
            if Bench.isActive { Bench.EventLog.shared.add("recovered \(recovered.lastPathComponent)") }
            notifyUser("База истории была повреждена",
                       "Создана новая база. Старая сохранена как \(recovered.lastPathComponent).")
        }
        if !Bench.isActive, !settings.current.onboardingDone || ProcessInfo.processInfo.environment["CLIPSTACK_ONBOARDING"] == "1" {
            showOnboarding()
        }
        scheduleIdleTrim(panelVisible: false)
        Bench.runIfRequested(app: self)
    }

    func applicationWillTerminate(_ notification: Notification) {
        processor?.drain()
    }

    /// Второй экземпляр активирует первый и выходит.
    private func handOffToRunningInstance() -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        guard !others.isEmpty else { return false }
        DistributedNotificationCenter.default().postNotificationName(Self.showNotification, object: nil,
                                                                      userInfo: nil, deliverImmediately: true)
        NSApp.terminate(nil)
        return true
    }

    /// Скрытое главное меню — чтобы в полях работали ⌘A/⌘V/⌘X/⌘Z.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Настройки…", action: #selector(openSettings), keyEquivalent: ",")
        appMenu.addItem(withTitle: "Выйти из ClipStack", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Правка")
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Скопировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать все", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    // MARK: - Горячая клавиша

    private func setupHotkey() {
        guard !Bench.isActive else { return }
        let key = "hotkeyInitialized"
        if !UserDefaults.standard.bool(forKey: key) {
            // PasteNow держит ⇧⌘V — пока он запущен, по умолчанию ⌥⌘V (раздел 11, онбординг предупреждает).
            let pasteNowRunning = Permissions.isRunning(bundleIDContaining: "pastenow")
            let shortcut = pasteNowRunning ? KeyboardShortcuts.Shortcut(.v, modifiers: [.command, .option])
                                           : KeyboardShortcuts.Shortcut(.v, modifiers: [.command, .shift])
            KeyboardShortcuts.setShortcut(shortcut, for: .togglePanel)
            UserDefaults.standard.set(true, forKey: key)
        }
        KeyboardShortcuts.onKeyDown(for: .togglePanel) { [weak self] in
            let start = Metrics.now()
            MainActor.assumeIsolated { self?.panel?.toggle(startedAt: start) }
        }
    }

    var hotkeyDescription: String {
        KeyboardShortcuts.getShortcut(for: .togglePanel)?.description ?? "не задана"
    }

    // MARK: - Строка меню

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        let paused = settings.current.paused
        statusItem?.button?.image = NSImage(systemSymbolName: paused ? "pause.circle" : "doc.on.clipboard",
                                            accessibilityDescription: "ClipStack")
    }

    @objc func showHistory() {
        panel?.show()
    }

    @objc func togglePause() {
        settings.update { $0.paused.toggle() }
    }

    @objc func clearHistory() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Очистить историю?"
        alert.informativeText = "Будут удалены все элементы, кроме закреплённых и добавленных в списки. Отменить нельзя."
        alert.addButton(withTitle: "Очистить")
        alert.addButton(withTitle: "Отмена")
        alert.alertStyle = .warning
        if alert.runModal() == .alertFirstButtonReturn, let store {
            Task.detached { try? store.clearHistory() }
        }
    }

    @objc func openSettings() {
        guard let store else { return }
        if settingsWindow == nil {
            settingsWindow = SettingsWindowFactory.make(app: self, store: store)
        }
        showAsRegularApp(settingsWindow)
    }

    func showOnboarding() {
        if onboardingWindow == nil {
            onboardingWindow = OnboardingWindowFactory.make(app: self)
        }
        onboardingWindow?.center()
        showAsRegularApp(onboardingWindow)
    }

    /// Пока открыты «Настройки» или окно первого запуска, ClipStack — обычное приложение: есть в ⌘Tab и в Dock.
    /// Когда такие окна закрыты, снова только значок в строке меню.
    private func showAsRegularApp(_ window: NSWindow?) {
        guard let window else { return }
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        window.delegate = self
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func finishOnboarding() {
        settings.update { $0.onboardingDone = true }
        onboardingWindow?.close()
    }

    // MARK: - Вставка

    private func paste(_ req: PasteExecutor.Request) {
        guard let executor, let panel else { return }
        Task { @MainActor in
            let outcome = await executor.execute(req) { panel.hide() }
            switch outcome {
            case .copiedOnly(let needsPermission):
                Toast.show(needsPermission ? "Скопировано, нажмите ⌘V\n(для автовставки нужен «Универсальный доступ»)" : "Скопировано")
            case .aborted(let n):
                Toast.show(n > 0 ? "Вставка прервана после \(n): сменилось приложение" : "Вставка отменена: сменилось приложение")
            case .failed:
                Toast.show("Не удалось вставить")
            case .pasted:
                break
            }
        }
    }

    // MARK: - Настройки и разрешения

    private func settingsChanged(_ s: Settings) {
        sound.configure(s)
        updateStatusIcon()
    }

    /// После выдачи «Универсального доступа» перезапускаем глобальный монитор ⌘C — без перезапуска приложения.
    private func watchAccessibility() {
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = Permissions.isAccessibilityTrusted
                if now != self.wasTrusted {
                    self.wasTrusted = now
                    if now { self.hintMonitor?.restart() }
                }
            }
        }
        trustTimer?.tolerance = 1
    }

    private func scheduleCleanup() {
        runCleanup()
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.runCleanup() }
        }
        cleanupTimer?.tolerance = 300
    }

    private var idleTrim: DispatchWorkItem?

    /// Через 30 с после закрытия панели отдаём кэши: в простое процесс должен укладываться в 50 МБ.
    private func scheduleIdleTrim(panelVisible: Bool) {
        idleTrim?.cancel()
        guard !panelVisible, let store else { return }
        let work = DispatchWorkItem {
            MainActor.assumeIsolated { ImageCache.shared.trim() }
            DispatchQueue.global(qos: .utility).async {
                store.releaseMemory()
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        idleTrim = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: work)
    }

    func runCleanup() {
        guard let store else { return }
        let policy = settings.current.retentionPolicy
        let log = self.log
        DispatchQueue.global(qos: .utility).async {
            do {
                let r = try store.cleanup(policy: policy)
                if r.deletedItems > 0 || r.deletedBlobs > 0 {
                    log.info("Очистка: элементов \(r.deletedItems, privacy: .public), файлов \(r.deletedBlobs, privacy: .public)")
                }
            } catch {
                log.error("Очистка не удалась: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func notifyUser(_ title: String, _ body: String) {
        log.notice("\(title, privacy: .public): \(body, privacy: .public)")
        Toast.show("\(title). \(body)", duration: 4)
        guard !Bench.isActive else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func showFatal(_ title: String, _ text: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let open = menu.addItem(withTitle: "Открыть историю (\(hotkeyDescription))", action: #selector(showHistory), keyEquivalent: "")
        open.target = self
        let pause = menu.addItem(withTitle: "Пауза захвата", action: #selector(togglePause), keyEquivalent: "")
        pause.target = self
        pause.state = settings.current.paused ? .on : .off
        pauseItem = pause
        let clear = menu.addItem(withTitle: "Очистить историю…", action: #selector(clearHistory), keyEquivalent: "")
        clear.target = self
        menu.addItem(.separator())
        if !Permissions.isAccessibilityTrusted {
            let perm = menu.addItem(withTitle: "Разрешения…", action: #selector(openOnboarding), keyEquivalent: "")
            perm.target = self
        }
        let s = menu.addItem(withTitle: "Настройки…", action: #selector(openSettings), keyEquivalent: ",")
        s.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Выйти из ClipStack", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc func openOnboarding() { showOnboarding() }
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        let stillOpen = [settingsWindow, onboardingWindow].contains { w in
            guard let w else { return false }
            return w !== closing && w.isVisible
        }
        if !stillOpen {
            // Отложенно: окно должно успеть закрыться, иначе фокус прыгает.
            DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) }
        }
    }
}
