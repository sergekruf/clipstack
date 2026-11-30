import AppKit
import ClipCore
import ClipSystem
import KeyboardShortcuts
import SwiftUI

/// Обёртка над SettingsStore для SwiftUI: изменения применяются сразу, без перезапуска.
@MainActor @Observable
final class SettingsModel {
    private let store: SettingsStore
    var value: ClipCore.Settings {
        didSet { if value != oldValue { let v = value; store.update { $0 = v } } }
    }

    init(store: SettingsStore) {
        self.store = store
        value = store.current
    }

    func refresh() { value = store.current }
}

@MainActor
enum SettingsWindowFactory {
    static func make(app: AppDelegate, store: Store) -> NSWindow {
        let model = SettingsModel(store: app.settings)
        let view = SettingsView(model: model, app: app, store: store)
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: host)
        window.title = "Настройки ClipStack"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 520))
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}

struct SettingsView: View {
    @State var model: SettingsModel
    let app: AppDelegate
    let store: Store

    var body: some View {
        TabView {
            GeneralTab(model: model).tabItem { Label("Основные", systemImage: "gearshape") }
            SoundTab(model: model).tabItem { Label("Звук", systemImage: "speaker.wave.2") }
            PasteTab(model: model).tabItem { Label("Вставка", systemImage: "doc.on.clipboard") }
            StorageTab(model: model, app: app).tabItem { Label("Хранение", systemImage: "internaldrive") }
            ExclusionsTab(model: model).tabItem { Label("Исключения", systemImage: "hand.raised") }
            DiagnosticsTab(app: app, store: store).tabItem { Label("Диагностика", systemImage: "stethoscope") }
        }
        .padding(20)
        .frame(width: 620, height: 520)
    }
}

struct GeneralTab: View {
    @Bindable var model: SettingsModel
    @State private var loginEnabled = LoginItem.isEnabled
    @State private var restartEnabled = LoginItem.restartAfterCrashEnabled
    @State private var loginError: String?

    var body: some View {
        Form {
            KeyboardShortcuts.Recorder("Открыть историю:", name: .togglePanel)
            if Permissions.isRunning(bundleIDContaining: "pastenow") {
                Text("Запущен PasteNow — он занимает ⇧⌘V. Закройте его, чтобы назначить это сочетание ClipStack.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Toggle("Пауза захвата", isOn: $model.value.paused)
            Toggle("Запускать при входе в систему", isOn: $loginEnabled)
                .onChange(of: loginEnabled) { _, on in applyLogin(on: on, restart: restartEnabled) }
            Toggle("Перезапускать после сбоя", isOn: $restartEnabled)
                .disabled(!loginEnabled)
                .onChange(of: restartEnabled) { _, on in applyLogin(on: loginEnabled, restart: on) }
            Text("Автозапуск: \(LoginItem.statusDescription)").font(.caption).foregroundStyle(.secondary)
            if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
    }

    private func applyLogin(on: Bool, restart: Bool) {
        do {
            try LoginItem.configure(launchAtLogin: on, restartAfterCrash: restart)
            loginError = nil
        } catch {
            loginError = "Не удалось изменить автозапуск: \(error.localizedDescription)"
        }
        loginEnabled = LoginItem.isEnabled
        restartEnabled = LoginItem.restartAfterCrashEnabled
    }
}

struct SoundTab: View {
    @Bindable var model: SettingsModel
    private let names = SoundPlayer.systemSoundNames()

    var body: some View {
        Form {
            Toggle("Звук при копировании", isOn: $model.value.captureSoundEnabled)
            Picker("Звук", selection: $model.value.captureSoundName) {
                ForEach(names, id: \.self) { Text($0).tag($0) }
            }
            .disabled(model.value.customSoundPath != nil)
            // Выбранный звук сразу проигрывается — слышно, каким он будет.
            .onChange(of: model.value.captureSoundName) { _, name in
                SoundPlayer.preview(name: name, customPath: nil, volume: model.value.soundVolume)
            }
            HStack {
                Text(model.value.customSoundPath.map { "Свой файл: " + ($0 as NSString).lastPathComponent } ?? "Свой файл не выбран")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Выбрать…") { chooseFile() }
                if model.value.customSoundPath != nil {
                    Button("Сбросить") { model.value.customSoundPath = nil }
                }
            }
            Slider(value: $model.value.soundVolume, in: 0...1) { Text("Громкость") } onEditingChanged: { editing in
                if !editing { playCapture() }
            }
            Button("Прослушать") { playCapture() }
            Divider()
            Toggle("Звук при вставке", isOn: $model.value.pasteSoundEnabled)
            Picker("Звук вставки", selection: $model.value.pasteSoundName) {
                ForEach(names, id: \.self) { Text($0).tag($0) }
            }
            .disabled(!model.value.pasteSoundEnabled)
            .onChange(of: model.value.pasteSoundName) { _, name in
                SoundPlayer.preview(name: name, customPath: nil, volume: model.value.soundVolume)
            }
        }
        .formStyle(.grouped)
    }

    private func playCapture() {
        SoundPlayer.preview(name: model.value.captureSoundName, customPath: model.value.customSoundPath,
                            volume: model.value.soundVolume)
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            model.value.customSoundPath = url.path
            playCapture()
        }
    }
}

struct PasteTab: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Picker("Разделитель при склейке текстов", selection: $model.value.joinSeparator) {
                ForEach(JoinSeparator.allCases) { Text($0.title).tag($0) }
            }
            Stepper("Пауза перед ⌘V: \(model.value.pasteDelayMs) мс", value: $model.value.pasteDelayMs, in: 0...300, step: 5)
            Stepper("Пауза между элементами «по одному»: \(model.value.sequentialPauseMs) мс",
                    value: $model.value.sequentialPauseMs, in: 50...1000, step: 25)
            Text("Тексты и ссылки склеиваются в одну вставку, файлы вставляются одной записью, картинки и смешанный набор — по одному. ⌥↩ — всегда по одному.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("Универсальный доступ: \(Permissions.isAccessibilityTrusted ? "выдан" : "не выдан — элементы только кладутся в буфер")")
                Spacer()
                if !Permissions.isAccessibilityTrusted {
                    Button("Открыть настройки") { Permissions.requestAccessibility(); Permissions.openAccessibilitySettings() }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct StorageTab: View {
    @Bindable var model: SettingsModel
    let app: AppDelegate

    var body: some View {
        Form {
            Picker("Хранить историю", selection: $model.value.retention) {
                ForEach(Retention.allCases) { Text($0.title).tag($0) }
            }
            .onChange(of: model.value.retention) { _, _ in app.runCleanup() }
            Picker("Не больше", selection: $model.value.maxStorageGB) {
                Text("1 ГБ").tag(1.0)
                Text("5 ГБ").tag(5.0)
                Text("10 ГБ").tag(10.0)
                Text("50 ГБ").tag(50.0)
                Text("Без ограничения").tag(0.0)
            }
            .onChange(of: model.value.maxStorageGB) { _, _ in app.runCleanup() }
            Stepper("Пропускать представления больше \(model.value.maxRepresentationMB) МБ",
                    value: $model.value.maxRepresentationMB, in: 10...2000, step: 10)
            Text("Закреплённые и добавленные в списки элементы не удаляются очисткой.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Очистить историю…", role: .destructive) { app.clearHistory() }
        }
        .formStyle(.grouped)
    }
}

struct ExclusionsTab: View {
    @Bindable var model: SettingsModel
    @State private var selection: String?

    var body: some View {
        Form {
            Toggle("Пропускать автоматически созданное содержимое (AutoGenerated)", isOn: $model.value.ignoreAutoGenerated)
            Text("Пароли (метка Concealed) и временное содержимое (Transient) не сохраняются никогда.")
                .font(.caption).foregroundStyle(.secondary)
            Section("Не сохранять копирования из приложений") {
                List(selection: $selection) {
                    ForEach(model.value.excludedBundleIDs, id: \.self) { id in
                        HStack {
                            if let icon = icon(id) { Image(nsImage: icon).resizable().frame(width: 16, height: 16) }
                            Text(name(id))
                            Spacer()
                            Text(id).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(id)
                    }
                }
                .frame(minHeight: 180)
                HStack {
                    Menu("Добавить запущенное") {
                        ForEach(runningApps(), id: \.0) { id, name in
                            Button(name) { if !model.value.excludedBundleIDs.contains(id) { model.value.excludedBundleIDs.append(id) } }
                        }
                    }
                    Button("Добавить из папки…") { addFromFile() }
                    Spacer()
                    Button("Удалить") {
                        if let s = selection { model.value.excludedBundleIDs.removeAll { $0 == s } }
                    }
                    .disabled(selection == nil)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func name(_ id: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    private func icon(_ id: String) -> NSImage? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    private func runningApps() -> [(String, String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { a in a.bundleIdentifier.map { ($0, a.localizedName ?? $0) } }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    private func addFromFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier,
           !model.value.excludedBundleIDs.contains(id) {
            model.value.excludedBundleIDs.append(id)
        }
    }
}

struct DiagnosticsTab: View {
    let app: AppDelegate
    let store: Store
    @State private var stats: StoreStats?
    @State private var metrics = Metrics.shared.snapshot
    @State private var tick = 0

    var body: some View {
        Form {
            Section("История") {
                LabeledContent("Элементов", value: stats.map { "\($0.itemCount)" } ?? "…")
                LabeledContent("База", value: stats.map { bytes($0.databaseBytes) } ?? "…")
                LabeledContent("Файлы данных", value: stats.map { bytes($0.blobBytes) } ?? "…")
                LabeledContent("Миниатюры", value: stats.map { bytes($0.thumbBytes) } ?? "…")
                LabeledContent("Папка", value: app.dataDirectory.path)
            }
            Section("Задержки (последние / медиана)") {
                row("⌘C → звук", "copy→sound")
                row("Обнаружение → звук", "detect→sound")
                row("Копирование → видно в панели", "copy→visible")
                row("Хоткей → панель", "hotkey→panel")
                row("Символ → результаты поиска", "search")
                row("Enter → ⌘V", "paste")
                LabeledContent("Захвачено за сеанс", value: "\(metrics.captured)")
                LabeledContent("Пропущено", value: metrics.skipped.isEmpty ? "—" : metrics.skipped.map { "\($0.key): \($0.value)" }.sorted().joined(separator: ", "))
                LabeledContent("Медленных чтений (> 2 с)", value: "\(metrics.slowReads)")
                LabeledContent("Память процесса", value: bytes(Int64(ProcessMemory.residentBytes())))
            }
            Section("Разрешения") {
                LabeledContent("Универсальный доступ", value: Permissions.isAccessibilityTrusted ? "выдан" : "не выдан")
                LabeledContent("Доступ к буферу (accessBehavior)", value: Permissions.pasteboardAccess)
                LabeledContent("Автозапуск", value: LoginItem.statusDescription)
                HStack {
                    Button("Универсальный доступ…") { Permissions.requestAccessibility(); Permissions.openAccessibilitySettings() }
                    Button("Вставка из других приложений…") { Permissions.openPasteboardSettings() }
                }
            }
            Button("Обновить") { refresh() }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
    }

    private func row(_ title: String, _ key: String) -> some View {
        let samples = metrics.samples[key] ?? []
        let last = samples.last.map { String(format: "%.1f мс", $0) } ?? "—"
        let med = samples.isEmpty ? "" : String(format: " / %.1f мс (n=%d)", samples.sorted()[samples.count / 2], samples.count)
        return LabeledContent(title, value: last + med)
    }

    private func bytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    private func refresh() {
        metrics = Metrics.shared.snapshot
        let store = self.store
        Task.detached {
            let s = try? store.stats()
            await MainActor.run { stats = s }
        }
    }
}

enum ProcessMemory {
    /// Физическая память процесса (phys_footprint, как в «Мониторинге системы»).
    static func residentBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
