// App.swift: the NoteTaker menu bar app.

import AppKit
import AVFoundation
import ServiceManagement
import UserNotifications

@main
@MainActor
final class NoteTakerApp: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private static var shared: NoteTakerApp?

    static func main() {
        let app = NSApplication.shared
        let delegate = NoteTakerApp()
        shared = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private enum Phase {
        case idle
        case starting
        case recording(CaptureSession)
        case saving
    }

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var paths = AppPaths.resolve()
    private var info = PipelineInfo()
    private var problems: [String] { info.problems }
    private var lastInfoRefresh = Date.distantPast
    private var pythonLocated = false
    private var phase: Phase = .idle
    private var queue: [URL] = []
    private var currentJob: PipelineJob?
    private var lastFailure: String?
    private var uiTimer: Timer?

    // Menu items updated live while the menu is open.
    private var headerItem: NSMenuItem?
    private var othersLevelItem: NSMenuItem?
    private var micLevelItem: NSMenuItem?
    private var jobItem: NSMenuItem?

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.open(paths.logFile)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        Log.write("NoteTaker \(version) started")
        let micStatus: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micStatus = "granted"
        case .denied, .restricted: micStatus = "denied"
        default: micStatus = "not asked yet"
        }
        Log.write("Permissions: microphone \(micStatus), system audio \(SystemAudioPermission.status.rawValue)")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        try? FileManager.default.createDirectory(at: paths.notesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: paths.recordingsDir, withIntermediateDirectories: true)
        DispatchQueue.global(qos: .userInitiated).async {
            let python = PythonLocator.find()
            onMain {
                guard let app = NoteTakerApp.shared else { return }
                app.paths.python = python
                app.pythonLocated = true
                app.startNextJob()
                Log.write("Python pipeline: \(python?.path ?? "no python3 found") · code in \(app.paths.pipelineDir.path)")
                app.refreshInfo(force: true)
            }
        }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { NoteTakerApp.shared?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common) // keep ticking while the menu is open
        uiTimer = timer
        updateStatusButton()

        // Developer check: `open NoteTaker.app --args --selftest-menu` logs the menu's items.
        if CommandLine.arguments.contains("--selftest-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                MainActor.assumeIsolated { NoteTakerApp.shared?.logMenuForSelfTest() }
            }
        }
        // Developer check: `--selftest-process` processes every unprocessed recording.
        if CommandLine.arguments.contains("--selftest-process") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                MainActor.assumeIsolated { NoteTakerApp.shared?.processAllRecordings() }
            }
        }
    }

    private func logMenuForSelfTest() {
        rebuildMenu()
        func dump(_ menu: NSMenu, depth: Int) {
            for item in menu.items {
                let pad = String(repeating: "    ", count: depth)
                let text = item.isSeparatorItem ? "────" : (item.view != nil ? "[view] " : "") + item.title
                Log.write("selftest-menu: \(pad)\(text)\(item.isEnabled ? "" : "  (disabled)")\(item.state == .on ? "  ✓" : "")")
                if let submenu = item.submenu { dump(submenu, depth: depth + 1) }
            }
        }
        dump(menu, depth: 0)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if case .recording(let session) = phase {
            session.stop() // finalize the WAV files; the recording shows up under "Unprocessed"
            Log.write("Quit while recording; saved \(session.directory.lastPathComponent) for later")
        }
        currentJob?.cancel()
        return .terminateNow
    }

    /// notetaker://start, notetaker://stop, notetaker://toggle (for Shortcuts, Raycast, hotkeys…)
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "notetaker" {
            switch url.host {
            case "start": startRecording()
            case "stop": stopAndSummarize()
            case "toggle":
                if case .recording = phase { stopAndSummarize() } else { startRecording() }
            default: break
            }
        }
    }

    private func refreshInfo(force: Bool = false) {
        guard pythonLocated, force || Date().timeIntervalSince(lastInfoRefresh) > 60 else { return }
        lastInfoRefresh = Date()
        PipelineJob.fetchInfo(paths: paths) { info in
            MainActor.assumeIsolated {
                guard let app = NoteTakerApp.shared else { return }
                if let notes = info.notesDir { app.paths.notesDir = notes }
                if let recordings = info.recordingsDir { app.paths.recordingsDir = recordings }
                if let settings = info.settingsFile { app.paths.settingsFile = settings }
                try? FileManager.default.createDirectory(at: app.paths.notesDir, withIntermediateDirectories: true)
                try? FileManager.default.createDirectory(at: app.paths.recordingsDir, withIntermediateDirectories: true)
                app.info = info
                if !info.problems.isEmpty { Log.write("Setup problems: \(info.problems.joined(separator: " | "))") }
                app.rebuildMenuIfOpen()
            }
        }
    }

    // MARK: - Recording

    @objc private func startRecording() {
        guard case .idle = phase else { return }
        phase = .starting
        lastFailure = nil
        updateStatusButton()

        let folder = paths.recordingsDir.appendingPathComponent(Format.sessionFolder.string(from: Date()), isDirectory: true)
        CaptureSession.start(in: folder) { result in
            onMain {
                guard let app = NoteTakerApp.shared else { return }
                switch result {
                case .success(let session):
                    app.phase = .recording(session)
                    Log.write("Recording started: \(folder.lastPathComponent)")
                    if !session.issues.isEmpty {
                        app.notify("Recording, with a problem", session.issues.joined(separator: " "))
                    }
                case .failure(let error):
                    app.phase = .idle
                    try? FileManager.default.removeItem(at: folder)
                    Log.write("Couldn't start recording: \(error.localizedDescription)")
                    app.lastFailure = "Couldn't start recording: \(error.localizedDescription)"
                    app.notify("Couldn't start recording", error.localizedDescription)
                }
                app.updateStatusButton()
            }
        }
    }

    @objc private func stopAndSummarize() {
        guard case .recording(let session) = phase else { return }
        finishRecording(session) { app in app.enqueue(session.directory) }
    }

    @objc private func discardRecording() {
        guard case .recording(let session) = phase else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Discard this recording?"
        alert.informativeText = "The audio will be deleted and no note will be made."
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Keep Recording")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        finishRecording(session) { _ in
            try? FileManager.default.removeItem(at: session.directory)
            Log.write("Discarded \(session.directory.lastPathComponent)")
        }
    }

    private func finishRecording(_ session: CaptureSession, then: @escaping @MainActor (NoteTakerApp) -> Void) {
        phase = .saving
        updateStatusButton()
        DispatchQueue.global(qos: .userInitiated).async {
            session.stop()
            Log.write("Recording stopped after \(Format.clock(session.elapsed))")
            onMain {
                guard let app = NoteTakerApp.shared else { return }
                app.phase = .idle
                then(app)
                app.updateStatusButton()
            }
        }
    }

    // MARK: - Processing queue

    private func enqueue(_ folder: URL) {
        guard !queue.contains(folder), currentJob?.session != folder else { return }
        queue.append(folder)
        startNextJob()
    }

    private func startNextJob() {
        guard pythonLocated, currentJob == nil, !queue.isEmpty else { return }
        let folder = queue.removeFirst()
        let job = PipelineJob(session: folder)
        currentJob = job
        lastFailure = nil
        updateStatusButton()
        job.run(paths: paths, onUpdate: { NoteTakerApp.shared?.updateStatusButton() }) { result in
            MainActor.assumeIsolated {
                guard let app = NoteTakerApp.shared else { return }
                app.currentJob = nil
                switch result {
                case .success(let note):
                    Log.write("Note written: \(note.path.lastPathComponent)")
                    let body = note.warnings.isEmpty ? note.title : "\(note.title) (has warnings; see the note)"
                    app.notify("Notes ready", body, open: note.path)
                case .failure(.cancelled):
                    Log.write("Processing cancelled: \(folder.lastPathComponent)")
                case .failure(let error):
                    let message = error.localizedDescription
                    Log.write("Processing failed: \(message)")
                    app.lastFailure = "Couldn't make notes: \(message)"
                    app.notify("Couldn't make notes",
                               "\(message) The recording was kept; retry it from Unprocessed Recordings.")
                }
                app.startNextJob()
                app.updateStatusButton()
            }
        }
    }

    @objc private func cancelProcessing() {
        currentJob?.cancel()
    }

    @objc private func processRecording(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? URL else { return }
        enqueue(folder)
    }

    @objc private func processAllRecordings() {
        unprocessedRecordings().forEach { enqueue($0.folder) }
    }

    /// Recording folders with audio that never became a note (failed, cancelled, or quit mid-way).
    private func unprocessedRecordings() -> [(folder: URL, date: Date, seconds: TimeInterval)] {
        let fm = FileManager.default
        var busy = Set(queue.map(\.standardizedFileURL))
        if let job = currentJob { busy.insert(job.session.standardizedFileURL) }
        if case .recording(let session) = phase { busy.insert(session.directory.standardizedFileURL) }
        let folders = (try? fm.contentsOfDirectory(at: paths.recordingsDir, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard !busy.contains(folder.standardizedFileURL),
                  !fm.fileExists(atPath: folder.appendingPathComponent("processed.json").path) else { return nil }
            let sizes = ["system.wav", "mic.wav"].compactMap {
                (try? fm.attributesOfItem(atPath: folder.appendingPathComponent($0).path))?[.size] as? Int
            }
            guard let largest = sizes.max(), largest > 4096 else { return nil }
            let date = Format.sessionFolder.date(from: folder.lastPathComponent) ?? Date.distantPast
            return (folder, date, Double(largest - 44) / (captureSampleRate * 2))
        }
        .sorted { $0.date > $1.date }
    }

    // MARK: - Notes

    private func recentNotes(limit: Int = 8) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: paths.notesDir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
        }
        return files.filter { $0.pathExtension == "md" }
            .sorted { modified($0) > modified($1) }
            .prefix(limit)
            .map { $0 }
    }

    @objc private func openNote(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    @objc private func openNotesFolder() {
        try? FileManager.default.createDirectory(at: paths.notesDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(paths.notesDir)
    }

    @objc private func showRecordingsInFinder() {
        NSWorkspace.shared.open(paths.recordingsDir)
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(paths.logFile)
    }

    @objc private func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleOpenAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Couldn't change Open at Login"
            alert.informativeText = "\(error.localizedDescription)\n\nYou can add NoteTaker yourself in "
                + "System Settings → General → Login Items."
            alert.runModal()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Settings (saved to settings.toml by the pipeline)

    @objc private func chooseOllamaModel(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? String else { return }
        saveSetting("ollama_model", model)
    }

    @objc private func chooseWhisperModel(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? String else { return }
        saveSetting("whisper_model", model)
    }

    @objc private func changeOllamaServer() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Ollama Server"
        alert.informativeText = "The address of the Ollama server that writes summaries. "
            + "Use another Mac on your network by entering its address, e.g. http://192.168.1.20:11434. "
            + "(That Mac must run Ollama with OLLAMA_HOST=0.0.0.0.)"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = info.ollamaURL.isEmpty ? "http://localhost:11434" : info.ollamaURL
        field.placeholderString = "http://localhost:11434"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Use This Mac")
        alert.window.initialFirstResponder = field
        let response = alert.runModal()
        var value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch response {
        case .alertFirstButtonReturn: break
        case .alertThirdButtonReturn: value = "http://localhost:11434"
        default: return
        }
        if !value.isEmpty, !value.contains("://") { value = "http://" + value }
        guard let url = URL(string: value), url.host != nil else {
            showAlert("That isn't a valid address", "Enter something like http://localhost:11434.")
            return
        }
        saveSetting("ollama_url", value)
    }

    @objc private func editSettingsFile() {
        let file = paths.settingsFile
        let fm = FileManager.default
        if !fm.fileExists(atPath: file.path),
           let example = Bundle.main.url(forResource: "settings.example", withExtension: "toml") {
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: example, to: file)
        }
        // .toml has no default app on a fresh Mac, so open it as plain text.
        NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func refreshModels() {
        refreshInfo(force: true)
    }

    private func saveSetting(_ key: String, _ value: String) {
        if info.envOverrides.contains(key) {
            showAlert("This setting is set by an environment variable",
                      "NOTETAKER_\(key.uppercased()) overrides settings.toml. Remove it to change this here.")
            return
        }
        PipelineJob.setSetting(key, value, paths: paths) { error in
            MainActor.assumeIsolated {
                guard let app = NoteTakerApp.shared else { return }
                if let error {
                    app.showAlert("Couldn't save the setting", error)
                } else {
                    Log.write("Setting changed: \(key) = \(value)")
                    app.refreshInfo(force: true)
                }
            }
        }
    }

    private func showAlert(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    // MARK: - Notifications

    private func notify(_ title: String, _ body: String, open path: URL? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let path { content.userInfo = ["path": path.path] }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String {
            DispatchQueue.main.async { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler:
                                            @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // MARK: - Status item

    private func tick() {
        updateStatusButton()
        updateLiveMenuItems()
    }

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }
        switch phase {
        case .recording(let session):
            button.image = nil
            let title = NSMutableAttributedString(
                string: "● ", attributes: [.foregroundColor: NSColor.systemRed,
                                           .font: NSFont.systemFont(ofSize: 12)])
            title.append(NSAttributedString(
                string: Format.clock(session.elapsed),
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)]))
            button.attributedTitle = title
            button.toolTip = "NoteTaker: recording"
        case .starting, .saving:
            button.image = symbol("waveform")
            button.title = " …"
            button.toolTip = "NoteTaker"
        case .idle:
            if let job = currentJob {
                button.image = symbol("hourglass")
                button.title = job.progress.map { " \(Int($0 * 100))%" } ?? ""
                button.toolTip = "NoteTaker: \(job.status)"
            } else {
                button.image = symbol(lastFailure == nil ? "waveform" : "exclamationmark.triangle")
                button.title = ""
                button.toolTip = "NoteTaker"
            }
        }
    }

    private func symbol(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "NoteTaker")
        image?.isTemplate = true
        return image
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshInfo()
        rebuildMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        headerItem = nil
        othersLevelItem = nil
        micLevelItem = nil
        jobItem = nil
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let header = disabledItem(headerTitle())
        headerItem = header
        menu.addItem(header)

        switch phase {
        case .idle:
            menu.addItem(.separator())
            menu.addItem(actionItem("Start Recording", #selector(startRecording), symbol: "record.circle"))
        case .starting:
            menu.addItem(disabledItem("Waiting for audio permissions…", indent: 1))
        case .recording(let session):
            othersLevelItem = disabledItem(levelTitle("Others", session.system?.meter, session: session), indent: 1)
            micLevelItem = disabledItem(levelTitle("You", session.microphone?.meter, session: session), indent: 1)
            menu.addItem(othersLevelItem!)
            menu.addItem(micLevelItem!)
            menu.addItem(.separator())
            menu.addItem(actionItem("Stop & Summarize", #selector(stopAndSummarize), symbol: "stop.circle"))
            menu.addItem(actionItem("Discard Recording…", #selector(discardRecording), symbol: "trash"))
        case .saving:
            break
        }

        if let job = currentJob {
            menu.addItem(.separator())
            let item = disabledItem(jobTitle(job))
            jobItem = item
            menu.addItem(item)
            if !queue.isEmpty { menu.addItem(disabledItem("\(queue.count) more waiting", indent: 1)) }
            menu.addItem(actionItem("Cancel Processing", #selector(cancelProcessing), indent: 1))
        }

        if !problems.isEmpty || lastFailure != nil {
            menu.addItem(.separator())
            for text in [lastFailure].compactMap({ $0 }) + problems {
                menu.addItem(wrappedItem(text, symbol: "exclamationmark.triangle"))
            }
            menu.addItem(actionItem("Privacy & Security Settings…", #selector(openPrivacySettings), indent: 1))
            menu.addItem(actionItem("Show Log", #selector(openLog), indent: 1))
        }

        let pending = unprocessedRecordings()
        if !pending.isEmpty {
            menu.addItem(.separator())
            let parent = NSMenuItem(title: "Unprocessed Recordings (\(pending.count))", action: nil, keyEquivalent: "")
            parent.image = symbol("tray.full")
            let submenu = NSMenu()
            for recording in pending {
                let item = actionItem(
                    "\(Format.friendlyDate.string(from: recording.date)) · \(Format.minutes(recording.seconds))",
                    #selector(processRecording(_:)))
                item.representedObject = recording.folder
                item.toolTip = "Make notes from this recording"
                submenu.addItem(item)
            }
            submenu.addItem(.separator())
            if pending.count > 1 { submenu.addItem(actionItem("Process All", #selector(processAllRecordings))) }
            submenu.addItem(actionItem("Show in Finder", #selector(showRecordingsInFinder)))
            parent.submenu = submenu
            menu.addItem(parent)
        }

        menu.addItem(.separator())
        let notes = recentNotes()
        let recent = NSMenuItem(title: "Recent Notes", action: nil, keyEquivalent: "")
        recent.image = symbol("doc.text")
        let recentMenu = NSMenu()
        if notes.isEmpty {
            recentMenu.addItem(disabledItem("No notes yet"))
        } else {
            for url in notes {
                let item = actionItem(url.deletingPathExtension().lastPathComponent, #selector(openNote(_:)))
                item.representedObject = url
                recentMenu.addItem(item)
            }
        }
        recent.submenu = recentMenu
        menu.addItem(recent)
        menu.addItem(actionItem("Open Notes Folder", #selector(openNotesFolder), symbol: "folder"))

        menu.addItem(.separator())
        menu.addItem(summariesMenuItem())
        menu.addItem(transcriptionMenuItem())
        let login = actionItem("Open at Login", #selector(toggleOpenAtLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        let quit = actionItem("Quit NoteTaker", #selector(quit))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    private func summariesMenuItem() -> NSMenuItem {
        let current = info.ollamaModel.isEmpty
            ? (info.ollamaModelEffective.isEmpty ? "automatic" : "\(info.ollamaModelEffective) (auto)")
            : info.ollamaModel
        let parent = NSMenuItem(title: "Summaries: \(current)", action: nil, keyEquivalent: "")
        parent.image = symbol("sparkles")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.addItem(disabledItem("Ollama at \(info.ollamaURL.isEmpty ? "…" : info.ollamaURL)"))
        submenu.addItem(.separator())
        if let models = info.ollamaModels {
            let automatic = actionItem("Automatic (newest installed model)", #selector(chooseOllamaModel(_:)))
            automatic.representedObject = ""
            automatic.state = info.ollamaModel.isEmpty ? .on : .off
            submenu.addItem(automatic)
            if models.isEmpty {
                submenu.addItem(disabledItem("No models installed (ollama pull <model>)"))
            }
            for model in models {
                let item = actionItem(model, #selector(chooseOllamaModel(_:)))
                item.representedObject = model
                item.state = model == info.ollamaModel || model == info.ollamaModel + ":latest" ? .on : .off
                submenu.addItem(item)
            }
            if !info.ollamaModel.isEmpty, !models.contains(info.ollamaModel),
               !models.contains(info.ollamaModel + ":latest") {
                let missing = disabledItem("\(info.ollamaModel) (not installed)")
                missing.state = .on
                submenu.addItem(missing)
            }
        } else if !info.ollamaURL.isEmpty {
            submenu.addItem(disabledItem("Server not reachable"))
        }
        submenu.addItem(.separator())
        submenu.addItem(actionItem("Change Server…", #selector(changeOllamaServer)))
        submenu.addItem(actionItem("Refresh Models", #selector(refreshModels)))
        submenu.addItem(actionItem("Edit Settings File…", #selector(editSettingsFile)))
        parent.submenu = submenu
        return parent
    }

    private func transcriptionMenuItem() -> NSMenuItem {
        let current = info.whisperModel.isEmpty ? "…" : info.whisperModel
        let parent = NSMenuItem(title: "Transcription: Whisper \(current)", action: nil, keyEquivalent: "")
        parent.image = symbol("text.bubble")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let hints = ["tiny.en": "fastest", "base.en": "fast", "small.en": "balanced",
                     "medium.en": "accurate", "turbo": "accurate, any language", "large-v3": "most accurate, slowest"]
        var models = info.whisperModels
        if !info.whisperModel.isEmpty, !models.contains(info.whisperModel) { models.append(info.whisperModel) }
        for model in models {
            var title = model
            if let hint = hints[model] { title += " · \(hint)" }
            if !info.whisperCached.contains(model) { title += " · downloads on first use" }
            let item = actionItem(title, #selector(chooseWhisperModel(_:)))
            item.representedObject = model
            item.state = model == info.whisperModel ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        submenu.addItem(actionItem("Edit Settings File…", #selector(editSettingsFile)))
        parent.submenu = submenu
        return parent
    }

    private func rebuildMenuIfOpen() {
        if headerItem != nil { rebuildMenu() } // headerItem is only set while the menu is open
    }

    private func updateLiveMenuItems() {
        headerItem?.title = headerTitle()
        if case .recording(let session) = phase {
            othersLevelItem?.title = levelTitle("Others", session.system?.meter, session: session)
            micLevelItem?.title = levelTitle("You", session.microphone?.meter, session: session)
        }
        if let job = currentJob { jobItem?.title = jobTitle(job) }
    }

    private func headerTitle() -> String {
        switch phase {
        case .idle: return currentJob == nil ? "NoteTaker · Ready" : "NoteTaker"
        case .starting: return "Starting…"
        case .recording(let session): return "Recording · \(Format.clock(session.elapsed))"
        case .saving: return "Saving recording…"
        }
    }

    private func levelTitle(_ label: String, _ meter: LevelMeter?, session: CaptureSession) -> String {
        guard let meter else { return "\(label)  not recorded" }
        var title = "\(label)  \(Format.meter(meter.level))"
        if !meter.hasHeardSound && session.elapsed > 15 { title += "  silent so far" }
        return title
    }

    private func jobTitle(_ job: PipelineJob) -> String {
        if job.status.hasPrefix("Transcribing"), let progress = job.progress {
            return "Transcribing… \(Int(progress * 100))%"
        }
        return job.status
    }

    private func actionItem(_ title: String, _ action: Selector, symbol name: String? = nil,
                            indent: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.indentationLevel = indent
        if let name { item.image = symbol(name) }
        return item
    }

    private func disabledItem(_ title: String, indent: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.indentationLevel = indent
        return item
    }

    /// A disabled item whose long text wraps instead of making the menu very wide.
    private func wrappedItem(_ text: String, symbol name: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.image = symbol(name)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        let attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style,
        ])
        let field = NSTextField(wrappingLabelWithString: "")
        field.attributedStringValue = attributed
        field.preferredMaxLayoutWidth = 300
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 10)
        let size = field.sizeThatFits(NSSize(width: 300, height: CGFloat.greatestFiniteMagnitude))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: size.height + 8))
        let icon = NSImageView(frame: NSRect(x: 14, y: container.frame.height - 20, width: 16, height: 16))
        icon.image = symbol(name)
        icon.contentTintColor = .systemOrange
        field.frame = NSRect(x: 36, y: 4, width: 300, height: size.height)
        container.addSubview(icon)
        container.addSubview(field)
        item.view = container
        return item
    }
}
