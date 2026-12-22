// App.swift: the NoteTaker menu bar app.

import AppKit
import AVFoundation
import ServiceManagement
import UserNotifications

@main
@MainActor
final class NoteTakerApp: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private static var shared: NoteTakerApp?
    private static var terminationSignal: DispatchSourceSignal?

    static func main() {
        // `NoteTaker process|pending|set …`: command-line work, no menu bar app.
        if CLI.handles(CommandLine.arguments) {
            exit(CLI.run(CommandLine.arguments))
        }
        let app = NSApplication.shared
        let delegate = NoteTakerApp()
        shared = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        // Quit cleanly on SIGTERM (kill, updates, logout scripts) so a recording is saved.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        terminationSignal = source
        app.run()
    }

    private enum Defaults {
        static let hotKey = "HotKey"
        static let offerToRecordCalls = "OfferToRecordCalls"
        static let microphone = "MicrophoneUID"        // "" = automatic
        static let microphoneName = "MicrophoneName"   // shown while it's unplugged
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
    private var infoLoaded = false
    private var selfTestProcessPending = false
    private var setupShownForRecording = false
    private lazy var setupModel: SetupModel = {
        let model = SetupModel()
        model.onChange = { NoteTakerApp.shared?.refreshInfo(force: true) }
        model.changeServer = { NoteTakerApp.shared?.changeOllamaServer() }
        return model
    }()
    private var phase: Phase = .idle
    private var queue: [URL] = []
    private var currentJob: PipelineJob?
    private var lastFailure: String?
    private var uiTimer: Timer?

    // Call detection and the global shortcut.
    private let calls = MeetingDetector()
    private var callOffer: MeetingApp?           // a call we're offering to record
    private var declinedCalls = Set<String>()    // "Not Now", until that call ends
    private var recordingCall: MeetingApp?       // the call app in use when recording started
    private var hotKey: HotKey?
    private var hotKeyUnavailable = false
    private let prompt = PromptPanel()
    private var notificationsMuted = false

    // When a full menu bar hides the icon (see MenuBarPlacement).
    private let indicator = RecordingIndicator()
    private var menuBarIconHidden = false
    private var menuBarCheckDisagreements = 0   // ticks in a row the icon looked otherwise
    private var lastMenuOpen = Date.distantPast

    /// Starts a recording; `--selftest-call-flow` swaps in a silent one.
    private var startCapture: (URL, String?, @escaping (Result<CaptureSession, Error>) -> Void) -> Void
        = CaptureSession.start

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

        menu.delegate = self
        menu.autoenablesItems = false
        // A self-test keeps its icon's remembered position apart from the real app's.
        statusItem = makeStatusItem(autosaveName: isSelfTest ? "selftest-main" : nil)

        try? FileManager.default.createDirectory(at: paths.notesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: paths.recordingsDir, withIntermediateDirectories: true)
        Log.write("Engines: whisper.cpp \(EngineInfo.whisperBuild), sherpa-onnx \(EngineInfo.sherpaVersion) (bundled)")
        refreshInfo(force: true)

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { NoteTakerApp.shared?.checkNotificationSettings() } }
        }

        UserDefaults.standard.register(defaults: [
            Defaults.hotKey: HotKeyPreset.defaultID,
            Defaults.offerToRecordCalls: true,
        ])
        setUpHotKey()
        calls.onCallStarted = { app in MainActor.assumeIsolated { NoteTakerApp.shared?.callStarted(app) } }
        calls.onCallEnded = { app in MainActor.assumeIsolated { NoteTakerApp.shared?.callEnded(app) } }
        calls.onCallMicrophoneChanged = { app, device in
            MainActor.assumeIsolated { NoteTakerApp.shared?.callMicrophoneChanged(app, device) }
        }
        if UserDefaults.standard.bool(forKey: Defaults.offerToRecordCalls) { calls.start() }

        // Developer check: `--selftest-call-flow` clicks through the call pop-ups with a
        // silent recording (no devices, no permission prompts). Run it with NOTETAKER_HOME,
        // NOTETAKER_NOTES_DIR and NOTETAKER_RECORDINGS_DIR pointing at a temporary folder.
        if CommandLine.arguments.contains("--selftest-call-flow") {
            startCapture = { folder, _, done in done(CaptureSession.silent(in: folder)) }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await NoteTakerApp.shared?.runCallFlowSelfTest()
            }
        }
        // Developer check: `--selftest-prompt` shows the call prompt without a call.
        if CommandLine.arguments.contains("--selftest-prompt") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                MainActor.assumeIsolated {
                    NoteTakerApp.shared?.callStarted(MeetingApp(name: "Microsoft Teams", family: "selftest", isBrowser: false))
                }
            }
        }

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
        // Developer check: `--selftest-process` processes every unprocessed recording
        // once settings have loaded (see refreshInfo).
        selfTestProcessPending = CommandLine.arguments.contains("--selftest-process")
        // Developer check: `--selftest-library` drives the Library on invented notes in a
        // temporary folder, renders it to PNGs next to the log, then quits.
        if CommandLine.arguments.contains("--selftest-library") {
            Task { @MainActor in
                var result = await LibraryWindowController.runSelfTest(logDir: self.paths.logFile.deletingLastPathComponent())
                let wiring = await self.runLibraryWiringSelfTest()
                result.passed += wiring.passed
                result.total += wiring.total
                Log.write("selftest-library: done \(result.passed)/\(result.total)")
                NSApp.terminate(nil)
            }
        }
        // Developer check: `--selftest-setup` renders the Setup window to a PNG next to the log.
        if CommandLine.arguments.contains("--selftest-setup") {
            Task { @MainActor in
                let model = SetupModel()
                await model.refresh()
                let png = self.paths.logFile.deletingLastPathComponent().appendingPathComponent("selftest-setup.png")
                for row in SetupWindowController.renderForSelfTest(model: model, to: png) {
                    Log.write("selftest-setup: \(row)")
                }
                Log.write("selftest-setup: wrote \(png.lastPathComponent)")
            }
        }
    }

    private var isSelfTest: Bool {
        CommandLine.arguments.contains { $0.hasPrefix("--selftest-") }
    }

    private func makeStatusItem(autosaveName: String? = nil) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let autosaveName { item.autosaveName = autosaveName }
        item.button?.imagePosition = .imageLeading
        item.menu = menu
        return item
    }

    /// Opening NoteTaker again (from Finder, Spotlight or Launchpad) shows its menu:
    /// the way back in when a full menu bar hides the icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMenu()
        return false
    }

    private func showMenu() {
        if !menuBarIconHidden, let button = statusItem.button {
            button.performClick(nil)
            return
        }
        Log.write("Showing the menu at the pointer (the menu bar icon is hidden)")
        NSApp.activate(ignoringOtherApps: true)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func showSetup() {
        SetupWindowController.show(model: setupModel)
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

    // MARK: - Self-test: the call flow, clicked through

    /// `--selftest-call-flow`: clicks the call pop-ups' buttons the way a person would
    /// (mouse events into the real panels), with silent recordings, then crowds the menu
    /// bar until the icon is hidden and stops a recording from the floating panel.
    /// Logs one "selftest-flow:" line per check.
    private func runCallFlowSelfTest() async {
        var passed = 0, failed = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            if ok { passed += 1 } else { failed += 1 }
            Log.write("selftest-flow: \(ok ? "PASS" : "FAIL") \(name)\(ok || detail.isEmpty ? "" : " (\(detail))")")
        }
        func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return condition()
        }
        func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func noteCount() -> Int {
            ((try? FileManager.default.contentsOfDirectory(atPath: paths.notesDir.path)) ?? [])
                .filter { $0.hasSuffix(".md") }.count
        }
        func recording() -> Bool { if case .recording = phase { return true } else { return false } }
        func idleAndDone(after notes: Int) -> Bool {
            if case .idle = phase { return currentJob == nil && queue.isEmpty && noteCount() > notes }
            return false
        }
        let teams = MeetingApp(name: "Microsoft Teams", family: "selftest-teams", isBrowser: false)

        // 1. A call starts: the offer pop-up appears, and clicking Record starts recording.
        var notes = noteCount()
        callStarted(teams)
        check("offer pop-up appears", prompt.kind == "call-offer", "showing \(prompt.kind ?? "nothing")")
        check("offer names the app", prompt.title == "Microsoft Teams call detected", prompt.title ?? "no title")
        check("Record clicked", click(prompt.button(titled: "Record")), "no Record button")
        check("recording starts", await waitFor(5) { recording() })
        check("offer pop-up closes", !prompt.isShowing)
        check("menu bar shows the timer", statusItem.button?.attributedTitle.string.hasPrefix("●") == true)

        // 2. The call ends: the pop-up offers Stop & Summarize, and clicking it makes the note.
        callEnded(teams)
        check("call-ended pop-up appears", prompt.kind == "call-ended", "showing \(prompt.kind ?? "nothing")")
        check("Stop & Summarize clicked", click(prompt.button(titled: "Stop & Summarize")), "no button")
        check("note written", await waitFor(60) { idleAndDone(after: notes) }, "\(noteCount()) notes")

        // 3. Not Now: nothing records, and that call isn't offered again until it ends.
        callStarted(teams)
        check("Not Now clicked", click(prompt.button(titled: "Not Now")), "no Not Now button")
        await pause(0.5)
        check("Not Now doesn't record", !recording() && callOffer == nil && !prompt.isShowing)
        callStarted(teams)
        check("declined call isn't offered again", !prompt.isShowing)
        callEnded(teams)
        check("the decline ends with the call", !declinedCalls.contains(teams.family))

        // 4. Keep Recording: the call ends, the recording goes on.
        notes = noteCount()
        callStarted(teams)
        _ = click(prompt.button(titled: "Record"))
        _ = await waitFor(5) { recording() }
        callEnded(teams)
        check("Keep Recording clicked", click(prompt.button(titled: "Keep Recording")), "no button")
        await pause(0.5)
        check("Keep Recording keeps recording", recording())
        stopAndSummarize()
        check("note written after stopping from the menu", await waitFor(60) { idleAndDone(after: notes) })

        // 5. A full menu bar hides the icon: the floating panel takes over.
        var crowd: [NSStatusItem] = []
        for i in 0..<40 {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.autosaveName = "selftest-crowd-\(i)"
            item.button?.title = "selftest \(i)"
            crowd.append(item)
        }
        NSStatusBar.system.removeStatusItem(statusItem)
        statusItem = makeStatusItem(autosaveName: "selftest-hidden")  // the newest icon is hidden first
        updateStatusButton()
        check("hidden icon noticed", await waitFor(5) { menuBarIconHidden },
              "icon window at \(statusItem.button?.window?.frame ?? .zero)")
        notes = noteCount()
        toggleRecordingFromShortcut()
        check("shortcut starts recording", await waitFor(5) { recording() })
        check("floating panel appears", await waitFor(3) { indicator.isShowing })
        check("panel's Stop & Summarize clicked", click(indicator.stopButton), "no button")
        check("note written from the panel", await waitFor(60) { idleAndDone(after: notes) })
        check("panel closes when done", await waitFor(3) { !indicator.isShowing })

        // 6. Opening NoteTaker again shows the menu at the pointer.
        let before = lastMenuOpen
        let cancel = Timer(timeInterval: 1, repeats: false) { _ in
            MainActor.assumeIsolated { NoteTakerApp.shared?.menu.cancelTracking() }
        }
        RunLoop.main.add(cancel, forMode: .common)
        _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        check("opening again shows the menu", lastMenuOpen > before)

        // Clean up the crowd, the test icon and their remembered positions.
        crowd.forEach { NSStatusBar.system.removeStatusItem($0) }
        NSStatusBar.system.removeStatusItem(statusItem)
        statusItem = makeStatusItem(autosaveName: "selftest-main")
        updateStatusButton()
        check("icon shown again", await waitFor(5) { !menuBarIconHidden })
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains("selftest-") {
            UserDefaults.standard.removeObject(forKey: key)
        }
        Log.write("selftest-flow: done, \(passed) passed, \(failed) failed")
    }

    /// Clicks a button the way the mouse does: a mouse-down event into its window, with
    /// the mouse-up queued for the button's tracking loop.
    private func click(_ button: NSButton?) -> Bool {
        guard let button, let window = button.window else { return false }
        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return false }
        NSApp.postEvent(up, atStart: false)
        window.sendEvent(down)
        return true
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
            case "toggle": toggleRecordingFromShortcut()
            default: break
            }
        }
    }

    private func refreshInfo(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastInfoRefresh) > 60 else { return }
        lastInfoRefresh = Date()
        Task { @MainActor in
            let info = await PipelineInfo.load()
            guard let app = NoteTakerApp.shared else { return }
            if let settings = info.settings { app.paths = AppPaths(settings: settings) }
            try? FileManager.default.createDirectory(at: app.paths.notesDir, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: app.paths.recordingsDir, withIntermediateDirectories: true)
            app.info = info
            LibraryWindowController.current?.model.organizerReady = app.organizerReady
            if !info.problems.isEmpty { Log.write("Setup problems: \(info.problems.joined(separator: " | "))") }
            let firstLoad = !app.infoLoaded
            app.infoLoaded = true
            if firstLoad, info.report?.blocking ?? true, !app.isSelfTest {
                app.showSetup()  // first launch, or something required went missing
            }
            app.rebuildMenuIfOpen()
            app.updateStatusButton()
            if app.selfTestProcessPending {
                app.selfTestProcessPending = false
                app.processAllRecordings()
            }
        }
    }

    // MARK: - Recording

    @objc private func startRecording() {
        beginRecording(sound: false)
    }

    private func beginRecording(sound: Bool) {
        guard case .idle = phase else { return }
        phase = .starting
        lastFailure = nil
        recordingCall = callOffer ?? calls.activeCalls.first  // the call the user chose to record
        clearCallOffer()
        if sound { NSSound(named: "Tink")?.play() }
        updateStatusButton()

        // No speech model yet: record anyway, and show Setup (once) so it can download meanwhile.
        if info.check("speech-model")?.state == .missing, !setupShownForRecording {
            setupShownForRecording = true
            showSetup()
        }

        let folder = paths.recordingsDir.appendingPathComponent(Format.sessionFolder.string(from: Date()), isDirectory: true)
        startCapture(folder, microphoneToRecord()) { result in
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
        endRecording(sound: false)
    }

    private func endRecording(sound: Bool) {
        guard case .recording(let session) = phase else { return }
        if sound { NSSound(named: "Pop")?.play() }
        finishRecording(session) { app in app.enqueue(session.directory) }
    }

    private func toggleRecordingFromShortcut() {
        switch phase {
        case .idle: beginRecording(sound: true)
        case .recording: endRecording(sound: true)
        case .starting, .saving: NSSound.beep()
        }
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
        recordingCall = nil
        prompt.close(kind: "call-ended")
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

    // MARK: - Calls

    private func callStarted(_ app: MeetingApp) {
        Log.write("Call detected: \(app.name)")
        if case .recording(let session) = phase, recordingCall == nil {
            recordingCall = app // started recording just before the call was detected
            if automaticMicrophone, let device = calls.microphone(for: app) {
                Log.write("Microphone: matching \(app.name)")
                session.microphone?.use(device.uid)
            }
            return
        }
        guard case .idle = phase, !declinedCalls.contains(app.family) else { return }
        callOffer = app
        let title = app.isBrowser ? "Call detected in \(app.name)" : "\(app.name) call detected"
        var message = "Record it and get notes when it ends?"
        if let preset = hotKeyPreset, hotKey != nil { message += " (\(preset.label))" }
        prompt.show(kind: "call-offer", title: title, message: message,
                    primary: .init(title: "Record") { NoteTakerApp.shared?.beginRecording(sound: true) },
                    secondary: .init(title: "Not Now") { NoteTakerApp.shared?.declineCallOffer() },
                    dismissAfter: 120, screen: statusItem.button?.window?.screen)
        updateStatusButton()
        rebuildMenuIfOpen()
    }

    private func callEnded(_ app: MeetingApp) {
        Log.write("Call ended: \(app.name)")
        declinedCalls.remove(app.family)
        if callOffer?.family == app.family { clearCallOffer() }
        if case .recording = phase, recordingCall?.family == app.family {
            prompt.show(kind: "call-ended", title: "\(app.name) call ended",
                        message: "Stop recording and make notes now?",
                        primary: .init(title: "Stop & Summarize") { NoteTakerApp.shared?.endRecording(sound: true) },
                        secondary: .init(title: "Keep Recording") {},
                        screen: statusItem.button?.window?.screen)
        }
        updateStatusButton()
        rebuildMenuIfOpen()
    }

    @objc private func declineCallOffer() {
        if let app = callOffer { declinedCalls.insert(app.family) }
        clearCallOffer()
        updateStatusButton()
    }

    private func clearCallOffer() {
        callOffer = nil
        prompt.close(kind: "call-offer")
    }

    /// In automatic mode, follow the call app when it switches microphones.
    private func callMicrophoneChanged(_ app: MeetingApp, _ device: InputDevice) {
        guard case .recording(let session) = phase, automaticMicrophone, recordingCall?.family == app.family else { return }
        Log.write("Microphone: \(app.name) switched microphones; following it")
        session.microphone?.use(device.uid)
    }

    // MARK: - Microphone

    private var chosenMicrophone: String { UserDefaults.standard.string(forKey: Defaults.microphone) ?? "" }
    private var automaticMicrophone: Bool { chosenMicrophone.isEmpty }

    /// The device to record: the one chosen in the menu; in automatic mode, the one
    /// the call is using, else the system default (nil).
    private func microphoneToRecord() -> String? {
        if !automaticMicrophone { return chosenMicrophone }
        guard let call = recordingCall else { return nil }
        if let device = calls.microphone(for: call) {
            Log.write("Microphone: matching \(call.name)")
            return device.uid
        }
        Log.write("Microphone: couldn't tell which microphone \(call.name) uses; using the system default")
        return nil
    }

    @objc private func chooseMicrophone(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        UserDefaults.standard.set(uid, forKey: Defaults.microphone)
        UserDefaults.standard.set(uid.isEmpty ? "" : sender.title, forKey: Defaults.microphoneName)
        if case .recording(let session) = phase {
            session.microphone?.use(uid.isEmpty ? recordingCall.flatMap { calls.microphone(for: $0)?.uid } : uid)
        }
    }

    private func microphoneMenuItem() -> NSMenuItem {
        let devices = AudioDevices.inputs()
        let defaultDevice = AudioDevices.defaultInput()
        let chosen = chosenMicrophone
        let recordingDevice: InputDevice? = {
            if case .recording(let session) = phase { return session.microphone?.device }
            return nil
        }()

        let label: String
        if let recordingDevice {
            label = recordingDevice.name
        } else if chosen.isEmpty {
            label = "Automatic"
        } else {
            label = devices.first { $0.uid == chosen }?.name
                ?? (UserDefaults.standard.string(forKey: Defaults.microphoneName) ?? "Unplugged") + " (not connected)"
        }
        let parent = NSMenuItem(title: "Microphone: \(label)", action: nil, keyEquivalent: "")
        parent.image = symbol("mic")
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let automatic = actionItem("Automatic", #selector(chooseMicrophone(_:)))
        automatic.representedObject = ""
        automatic.state = chosen.isEmpty ? .on : .off
        submenu.addItem(automatic)
        submenu.addItem(disabledItem("Same microphone as your call app, otherwise the system default"
            + (defaultDevice.map { " (\($0.name))" } ?? ""), indent: 1))
        submenu.addItem(.separator())
        for device in devices {
            let item = actionItem(device.name, #selector(chooseMicrophone(_:)))
            item.representedObject = device.uid
            item.state = device.uid == chosen ? .on : .off
            if device.uid == defaultDevice?.uid { item.toolTip = "The system default microphone" }
            submenu.addItem(item)
        }
        if !chosen.isEmpty && !devices.contains(where: { $0.uid == chosen }) {
            let missing = disabledItem((UserDefaults.standard.string(forKey: Defaults.microphoneName) ?? "Chosen microphone")
                + " · not connected")
            missing.state = .on
            submenu.addItem(missing)
            submenu.addItem(disabledItem("Recording uses the system default until it's back", indent: 1))
        }
        parent.submenu = submenu
        return parent
    }

    // MARK: - Notification settings

    /// macOS can leave an app's notifications set to "None"; then note-ready alerts
    /// never show. Call prompts don't depend on this, but the menu says so.
    private func checkNotificationSettings() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let muted = settings.authorizationStatus == .denied || settings.alertStyle == .none
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let app = NoteTakerApp.shared, app.notificationsMuted != muted else { return }
                    app.notificationsMuted = muted
                    if muted { Log.write("Notifications are turned off for NoteTaker in System Settings") }
                    app.rebuildMenuIfOpen()
                }
            }
        }
    }

    @objc private func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")!
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleOfferToRecordCalls() {
        let enabled = !UserDefaults.standard.bool(forKey: Defaults.offerToRecordCalls)
        UserDefaults.standard.set(enabled, forKey: Defaults.offerToRecordCalls)
        if enabled {
            calls.start()
        } else {
            calls.stop()
            clearCallOffer()
            updateStatusButton()
        }
    }

    // MARK: - Shortcut

    private var hotKeyPreset: HotKeyPreset? {
        HotKeyPreset.with(id: UserDefaults.standard.string(forKey: Defaults.hotKey) ?? HotKeyPreset.defaultID)
    }

    private func setUpHotKey() {
        hotKey = nil
        hotKeyUnavailable = false
        guard let preset = hotKeyPreset else { return }
        hotKey = HotKey(preset) { MainActor.assumeIsolated { NoteTakerApp.shared?.toggleRecordingFromShortcut() } }
        if hotKey == nil {
            hotKeyUnavailable = true
            Log.write("Shortcut \(preset.label) is already used by another app")
        }
    }

    @objc private func chooseHotKey(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        UserDefaults.standard.set(id, forKey: Defaults.hotKey)
        setUpHotKey()
    }

    /// Shows the shortcut next to Start Recording / Stop & Summarize.
    private func applyShortcut(to item: NSMenuItem) {
        guard let preset = hotKeyPreset, hotKey != nil else { return }
        item.keyEquivalent = preset.key
        item.keyEquivalentModifierMask = preset.modifiers
    }

    // MARK: - Processing queue

    private func enqueue(_ folder: URL) {
        guard !queue.contains(folder), currentJob?.session != folder else { return }
        queue.append(folder)
        startNextJob()
    }

    private func startNextJob() {
        guard currentJob == nil, !queue.isEmpty else { return }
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
                    app.notify("Notes ready", body, open: note.path, inLibrary: true)
                    if let library = LibraryWindowController.current { Task { await library.model.reload() } }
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

    /// A note under Recent Notes: opens it in the Library.
    @objc private func openNote(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        openLibrary(select: FileManager.default.fileExists(atPath: url.path) ? url : nil)
    }

    /// The same note with Option held: opens the Markdown file in its editor.
    @objc private func openNoteInEditor(_ sender: NSMenuItem) {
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

    // MARK: - Settings (saved to settings.toml)

    @objc private func chooseOllamaModel(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? String else { return }
        saveSetting("ollama_model", model)
    }

    @objc private func chooseWhisperModel(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? String else { return }
        saveSetting("whisper_model", model)
        if !info.whisperInstalled.contains(model) { showSetup() }  // offer the download right away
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
        do {
            try Settings.write(key, value)
            Log.write("Setting changed: \(key) = \(value)")
            refreshInfo(force: true)
        } catch {
            showAlert("Couldn't save the setting", error.localizedDescription)
        }
    }

    private func showAlert(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    // MARK: - Library

    /// Opens the Library window, optionally with a note selected.
    func openLibrary(select note: URL? = nil) {
        guard let settings = info.settings ?? (try? Settings.load()) else {
            let alert = NSAlert()
            alert.messageText = "The Library couldn't open"
            alert.informativeText = "NoteTaker's settings file can't be read. Check Setup explains what's wrong."
            alert.runModal()
            return
        }
        LibraryWindowController.show(
            settings: settings,
            organizer: Extractor(client: OllamaClient(baseURL: settings.ollamaURL), settings: settings),
            organizerReady: organizerReady, select: note?.path,
            onCheckSetup: { NoteTakerApp.shared?.showSetup() },
            onClose: {})
    }

    @objc private func openLibraryFromMenu() { openLibrary() }

    /// Organizing needs the summary model: the setup check for it is ready.
    private var organizerReady: Bool {
        info.report?.checks.first { $0.id == "chat-model" }?.state == .ready
    }

    /// `--selftest-library`, checks 9 and 10: the app's way into the Library. Check 9
    /// opens it through the app's own settings, so it runs only when NOTETAKER_HOME and
    /// NOTETAKER_NOTES_DIR point at a temporary folder (never the real notes).
    func runLibraryWiringSelfTest() async -> (passed: Int, total: Int) {
        var passed = 0, total = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            total += 1
            if ok { passed += 1 }
            Log.write("selftest-library: \(ok ? "PASS" : "FAIL") \(name)\(ok || detail.isEmpty ? "" : " (\(detail))")")
        }
        func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
            for _ in 0..<Int(seconds * 10) {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return condition()
        }

        // 9. A "Notes ready" notification click opens the Library on that note, with a
        //    Dock icon while it's open; closing it puts the app back in the menu bar only.
        let environment = ProcessInfo.processInfo.environment
        if environment["NOTETAKER_HOME"] == nil || environment["NOTETAKER_NOTES_DIR"] == nil {
            check("open from notification", false, "run with NOTETAKER_HOME and NOTETAKER_NOTES_DIR set to a temporary folder")
        } else {
            _ = await waitFor(10) { infoLoaded }
            let note = paths.notesDir.appendingPathComponent("2026-12-11 1500 Selftest open.md")
            let text = NoteWriter.noteText(title: "Selftest open", recorded: NoteWriter.recordedLine(Date()), duration: "1:00",
                                           speechModel: "selftest", summaryBy: "selftest", warnings: [],
                                           body: "## Summary\nOpened from a notification.", transcript: "[00:01] You: hi")
            try? FileManager.default.createDirectory(at: paths.notesDir, withIntermediateDirectories: true)
            try? text.write(to: note, atomically: true, encoding: .utf8)
            handleNotificationClick(["path": note.path, "library": true])
            let key = NoteIndex.key(note.path)
            let opened = await waitFor(5) {
                NSApp.activationPolicy() == .regular && LibraryWindowController.current?.model.detail?.summary.path == key
            }
            let policyOpen = NSApp.activationPolicy()
            LibraryWindowController.current?.window?.close()
            let closed = await waitFor(3) { NSApp.activationPolicy() == .accessory && LibraryWindowController.current == nil }
            check("open from notification", opened && closed,
                  "opened \(opened) (policy \(policyOpen.rawValue), selected \(LibraryWindowController.current?.model.selection ?? "none")), closed \(closed)")
            try? FileManager.default.removeItem(at: note)
        }

        // 10. The menu has Open Library on ⌘L, above Recent Notes.
        rebuildMenu()
        let titles = menu.items.map(\.title)
        let item = menu.items.first { $0.title == "Open Library" }
        let above = (titles.firstIndex(of: "Open Library") ?? .max) < (titles.firstIndex(of: "Recent Notes") ?? .min)
        check("menu item", item?.keyEquivalent == "l" && item?.keyEquivalentModifierMask == .command && above,
              item.map { "key \($0.keyEquivalent), above Recent Notes \(above)" } ?? "no Open Library item")

        // 11. A note under Recent Notes opens in the Library; holding Option offers the file instead.
        if environment["NOTETAKER_NOTES_DIR"] != nil {
            let note = paths.notesDir.appendingPathComponent("2026-12-11 1600 Selftest recent.md")
            let text = NoteWriter.noteText(title: "Selftest recent", recorded: NoteWriter.recordedLine(Date()), duration: "1:00",
                                           speechModel: "selftest", summaryBy: "selftest", warnings: [],
                                           body: "## Summary\nOpened from Recent Notes.", transcript: "[00:01] You: hi")
            try? text.write(to: note, atomically: true, encoding: .utf8)
            rebuildMenu()
            let recent = menu.items.first { $0.title == "Recent Notes" }?.submenu
            let entries = recent?.items.filter { ($0.representedObject as? URL)?.path == note.path } ?? []
            let plain = entries.first { !$0.isAlternate }
            let alternate = entries.first { $0.isAlternate }
            if let plain, let index = recent?.index(of: plain) { recent?.performActionForItem(at: index) }
            let key = NoteIndex.key(note.path)
            let opened = await waitFor(5) { LibraryWindowController.current?.model.detail?.summary.path == key }
            LibraryWindowController.current?.window?.close()
            _ = await waitFor(3) { LibraryWindowController.current == nil }
            let offersFile = alternate?.keyEquivalentModifierMask == .option && alternate?.title.hasPrefix("Open in Editor") == true
            check("recent note opens in Library", plain != nil && opened && offersFile,
                  "item \(plain != nil), opened \(opened), option item \(alternate?.title ?? "none")")
            try? FileManager.default.removeItem(at: note)
        }
        return (passed, total)
    }

    // MARK: - Notifications

    /// What clicking a notification does: "Notes ready" opens the note in the Library;
    /// other notifications that name a file (and those from 0.4) open the file.
    func handleNotificationClick(_ userInfo: [AnyHashable: Any]) {
        guard let path = userInfo["path"] as? String else { return }
        let url = URL(fileURLWithPath: path)
        if userInfo["library"] as? Bool == true, FileManager.default.fileExists(atPath: path) {
            openLibrary(select: url)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    private func notify(_ title: String, _ body: String, open path: URL? = nil, inLibrary: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let path { content.userInfo = inLibrary ? ["path": path.path, "library": true] : ["path": path.path] }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        if let path = userInfo["path"] as? String {
            let library = userInfo["library"] as? Bool ?? false
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NoteTakerApp.shared?.handleNotificationClick(["path": path, "library": library])
                }
            }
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
        checkMenuBarIcon()
        updateIndicator()
    }

    /// Notices when macOS hides the icon because the menu bar is full.
    private func checkMenuBarIcon() {
        let shown = MenuBarPlacement.isShown(itemFrame: statusItem?.button?.window?.frame,
                                             screens: NSScreen.screens.map { ScreenGeometry($0) })
        guard shown == menuBarIconHidden else {
            menuBarCheckDisagreements = 0
            return
        }
        menuBarCheckDisagreements += 1
        guard menuBarCheckDisagreements >= 2 else { return }  // not a layout pass in between
        menuBarCheckDisagreements = 0
        menuBarIconHidden = !shown
        Log.write(menuBarIconHidden
                  ? "Menu bar icon hidden: the menu bar is full (recordings show a floating panel instead)"
                  : "Menu bar icon visible again")
    }

    /// While the icon is hidden, a floating panel shows the recording (with Stop) and
    /// the processing after it. Gives way to the call pop-ups, which sit in the same spot.
    private func updateIndicator() {
        guard menuBarIconHidden, !prompt.isShowing else {
            indicator.close()
            return
        }
        let screen = statusItem.button?.window?.screen
        let stop: () -> Void = { NoteTakerApp.shared?.endRecording(sound: true) }
        switch phase {
        case .recording(let session):
            indicator.show(.recording(elapsed: Format.clock(session.elapsed)), screen: screen, onStop: stop)
        case .starting:
            indicator.show(.working("Starting to record…"), screen: screen, onStop: stop)
        case .saving:
            indicator.show(.working("Saving the recording…"), screen: screen, onStop: stop)
        case .idle:
            if let job = currentJob {
                let percent = job.progress.map { " · \(Int($0 * 100))%" } ?? ""
                indicator.show(.working("Making notes\(percent)"), screen: screen, onStop: stop)
            } else {
                indicator.close()
            }
        }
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
            } else if let offer = callOffer {
                button.image = symbol("record.circle")
                button.title = ""  // the pop-up says it; a wider icon is the first to be hidden
                button.toolTip = "NoteTaker: \(offer.name) call detected"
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

    func menuWillOpen(_ menu: NSMenu) {
        lastMenuOpen = Date()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshInfo()
        checkNotificationSettings()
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
            if let offer = callOffer {
                let record = actionItem("Record This \(offer.name) Call", #selector(startRecording), symbol: "record.circle.fill")
                applyShortcut(to: record)
                menu.addItem(record)
                menu.addItem(actionItem("Not Now", #selector(declineCallOffer), indent: 1))
            } else {
                let start = actionItem("Start Recording", #selector(startRecording), symbol: "record.circle")
                applyShortcut(to: start)
                menu.addItem(start)
            }
        case .starting:
            menu.addItem(disabledItem("Waiting for audio permissions…", indent: 1))
        case .recording(let session):
            othersLevelItem = disabledItem(levelTitle("Others", session.system?.meter, session: session), indent: 1)
            micLevelItem = disabledItem(levelTitle(youLabel(session), session.microphone?.meter, session: session), indent: 1)
            menu.addItem(othersLevelItem!)
            menu.addItem(micLevelItem!)
            menu.addItem(.separator())
            let stop = actionItem("Stop & Summarize", #selector(stopAndSummarize), symbol: "stop.circle")
            applyShortcut(to: stop)
            menu.addItem(stop)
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
            if !problems.isEmpty { menu.addItem(actionItem("Check Setup…", #selector(showSetup), indent: 1)) }
            menu.addItem(actionItem("Privacy & Security Settings…", #selector(openPrivacySettings), indent: 1))
            menu.addItem(actionItem("Show Log", #selector(openLog), indent: 1))
        }

        if notificationsMuted {
            menu.addItem(.separator())
            menu.addItem(wrappedItem("Notifications are off for NoteTaker, so you won't see when notes are ready.",
                                     symbol: "bell.slash"))
            menu.addItem(actionItem("Notification Settings…", #selector(openNotificationSettings), indent: 1))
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
        let library = actionItem("Open Library", #selector(openLibraryFromMenu), symbol: "books.vertical")
        library.keyEquivalent = "l"
        library.keyEquivalentModifierMask = .command
        menu.addItem(library)
        let notes = recentNotes()
        let recent = NSMenuItem(title: "Recent Notes", action: nil, keyEquivalent: "")
        recent.image = symbol("doc.text")
        let recentMenu = NSMenu()
        if notes.isEmpty {
            recentMenu.addItem(disabledItem("No notes yet"))
        } else {
            for url in notes {
                let name = url.deletingPathExtension().lastPathComponent
                let item = actionItem(name, #selector(openNote(_:)))
                item.representedObject = url
                item.keyEquivalentModifierMask = []
                recentMenu.addItem(item)
                let editor = actionItem("Open in Editor: \(name)", #selector(openNoteInEditor(_:)))
                editor.representedObject = url
                editor.keyEquivalentModifierMask = .option
                editor.isAlternate = true
                recentMenu.addItem(editor)
            }
        }
        recent.submenu = recentMenu
        menu.addItem(recent)
        menu.addItem(actionItem("Open Notes Folder", #selector(openNotesFolder), symbol: "folder"))

        menu.addItem(.separator())
        menu.addItem(microphoneMenuItem())
        menu.addItem(summariesMenuItem())
        menu.addItem(transcriptionMenuItem())
        menu.addItem(shortcutMenuItem())
        menu.addItem(actionItem("Check Setup…", #selector(showSetup), symbol: "checkmark.seal"))
        let offer = actionItem("Offer to Record Calls", #selector(toggleOfferToRecordCalls))
        offer.state = UserDefaults.standard.bool(forKey: Defaults.offerToRecordCalls) ? .on : .off
        offer.toolTip = "When Zoom, Teams, Meet, FaceTime and other call apps start using the microphone"
        menu.addItem(offer)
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
        let current = ModelCatalog.speechModel(id: info.whisperModel)
        let currentName = current.map { $0.label.components(separatedBy: " (").first ?? $0.label }
            ?? (info.whisperModel.isEmpty ? "…" : info.whisperModel)
        let parent = NSMenuItem(title: "Transcription: Whisper \(currentName)", action: nil, keyEquivalent: "")
        parent.image = symbol("text.bubble")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for model in ModelCatalog.speechModels {
            var title = "\(model.label) · \(Doctor.size(model.file.bytes))"
            if model.englishOnly { title += " · English" }
            if infoLoaded, !info.whisperInstalled.contains(model.id) { title += " · not downloaded" }
            let item = actionItem(title, #selector(chooseWhisperModel(_:)))
            item.representedObject = model.id
            item.state = model.id == info.whisperModel ? .on : .off
            submenu.addItem(item)
        }
        if current == nil, !info.whisperModel.isEmpty {
            let unknown = disabledItem("\(info.whisperModel) (unknown model)")
            unknown.state = .on
            submenu.addItem(unknown)
        }
        submenu.addItem(.separator())
        let speakers = actionItem("Separate Speakers on the Call", #selector(toggleSeparateSpeakers))
        speakers.state = info.separateSpeakers ? .on : .off
        speakers.toolTip = "Labels each voice on the call as Speaker 1, Speaker 2… instead of \"Them\""
        submenu.addItem(speakers)
        submenu.addItem(.separator())
        submenu.addItem(actionItem("Edit Settings File…", #selector(editSettingsFile)))
        parent.submenu = submenu
        return parent
    }

    private func shortcutMenuItem() -> NSMenuItem {
        let current = UserDefaults.standard.string(forKey: Defaults.hotKey) ?? HotKeyPreset.defaultID
        let label = hotKeyPreset.map { hotKeyUnavailable ? "\($0.label) (unavailable)" : $0.label } ?? "Off"
        let parent = NSMenuItem(title: "Recording Shortcut: \(label)", action: nil, keyEquivalent: "")
        parent.image = symbol("keyboard")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        if hotKeyUnavailable {
            submenu.addItem(disabledItem("Another app uses this shortcut; pick another"))
            submenu.addItem(.separator())
        }
        for preset in HotKeyPreset.all {
            let item = actionItem(preset.label, #selector(chooseHotKey(_:)))
            item.representedObject = preset.id
            item.state = preset.id == current ? .on : .off
            submenu.addItem(item)
        }
        let off = actionItem("Off", #selector(chooseHotKey(_:)))
        off.representedObject = HotKeyPreset.offID
        off.state = current == HotKeyPreset.offID ? .on : .off
        submenu.addItem(off)
        submenu.addItem(.separator())
        submenu.addItem(disabledItem("Starts or stops a recording from any app"))
        parent.submenu = submenu
        return parent
    }

    @objc private func toggleSeparateSpeakers() {
        saveSetting("separate_speakers", info.separateSpeakers ? "false" : "true")
    }

    private func rebuildMenuIfOpen() {
        if headerItem != nil { rebuildMenu() } // headerItem is only set while the menu is open
    }

    private func updateLiveMenuItems() {
        headerItem?.title = headerTitle()
        if case .recording(let session) = phase {
            othersLevelItem?.title = levelTitle("Others", session.system?.meter, session: session)
            micLevelItem?.title = levelTitle(youLabel(session), session.microphone?.meter, session: session)
        }
        if let job = currentJob { jobItem?.title = jobTitle(job) }
    }

    private func headerTitle() -> String {
        switch phase {
        case .idle:
            if let offer = callOffer { return "\(offer.name) call in progress" }
            return currentJob == nil ? "NoteTaker · Ready" : "NoteTaker"
        case .starting: return "Starting…"
        case .recording(let session): return "Recording · \(Format.clock(session.elapsed))"
        case .saving: return "Saving recording…"
        }
    }

    /// "You (MacBook Pro Microphone)", shortened so the menu stays narrow.
    private func youLabel(_ session: CaptureSession) -> String {
        guard let name = session.microphone?.device?.name else { return "You" }
        return "You (\(name.count > 28 ? name.prefix(27) + "…" : name))"
    }

    private func levelTitle(_ label: String, _ meter: LevelMeter?, session: CaptureSession) -> String {
        guard let meter else { return "\(label)  not recorded" }
        var title = "\(label)  \(Format.meter(meter.level))"
        if !meter.hasHeardSound && session.elapsed > 15 { title += "  silent so far" }
        return title
    }

    private func jobTitle(_ job: PipelineJob) -> String {
        guard let progress = job.progress else { return job.status }
        let stage = job.status.hasSuffix("…") ? String(job.status.dropLast()) : job.status
        return "\(stage)… \(Int(progress * 100))%"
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

extension ScreenGeometry {
    init(_ screen: NSScreen) {
        var notch: ClosedRange<CGFloat>?
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            // Make the areas global if they come in the screen's own coordinates.
            let dx = screen.frame.contains(CGPoint(x: right.midX, y: right.midY)) ? 0 : screen.frame.minX
            if right.minX > left.maxX { notch = (left.maxX + dx)...(right.minX + dx) }
        }
        self.init(frame: screen.frame, notch: notch)
    }
}
