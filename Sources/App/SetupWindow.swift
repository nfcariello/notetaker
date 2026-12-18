// SetupWindow.swift: the "NoteTaker Setup" window. One row per setup check
// (see Doctor), each with a plain explanation and buttons that fix it: model
// downloads with progress, getting or starting Ollama, choosing a model.

import AppKit
import SwiftUI

@MainActor
final class SetupModel: ObservableObject {
    @Published var report: SetupReport?
    /// Check id → download progress (nil inside = working, no percentage).
    @Published var busy: [String: Double?] = [:]
    /// Check id → the last error from a fix.
    @Published var errors: [String: String] = [:]
    @Published var refreshing = false

    /// Called after anything changes, so the menu can refresh too.
    var onChange: () -> Void = {}
    /// Shows the Ollama server dialog (owned by the app).
    var changeServer: () -> Void = {}

    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    private func settings() throws -> Settings { try Settings.load(environment: environment) }

    func refresh() async {
        refreshing = true
        defer { refreshing = false }
        do {
            let settings = try settings()
            report = await Doctor.run(settings: settings, store: ModelStore(directory: settings.modelsDir),
                                      client: OllamaClient(baseURL: settings.ollamaURL))
            errors["settings"] = nil
        } catch {
            errors["settings"] = "Settings error: \(error.localizedDescription)"
        }
    }

    func perform(_ fix: SetupFix, for checkID: String) async {
        errors[checkID] = nil
        do {
            switch fix {
            case .downloadSpeechModel(let id):
                guard let model = ModelCatalog.speechModel(id: id) else {
                    throw ProcessingError.unknownSpeechModel(id)
                }
                let settings = try settings()
                try await download([model.file], for: checkID, into: ModelStore(directory: settings.modelsDir))
                if settings.whisperModel != id { try Settings.write("whisper_model", id, environment: environment) }
            case .downloadSpeakerModels:
                let settings = try settings()
                try await download(Doctor.speakerFiles, for: checkID, into: ModelStore(directory: settings.modelsDir))
            case .getOllama:
                NSWorkspace.shared.open(URL(string: "https://ollama.com/download")!)
                return
            case .startOllama:
                busy[checkID] = .some(nil)
                defer { busy[checkID] = nil }
                OllamaEnvironment.live.start()
                let client = OllamaClient(baseURL: try settings().ollamaURL)
                for _ in 0..<20 {
                    if (try? await client.version()) != nil { break }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            case .changeServer:
                changeServer()
            case .pullChatModel(let name):
                busy[checkID] = .some(nil)
                defer { busy[checkID] = nil }
                try await OllamaClient(baseURL: try settings().ollamaURL).pull(name) { fraction, _ in
                    guard let fraction else { return }
                    Task { @MainActor in self.busy[checkID] = .some(fraction) }
                }
            case .chooseChatModel:
                return  // the row shows a menu of installed models instead (see choose(chatModel:))
            case .rebuildIndex:
                busy[checkID] = .some(nil)
                defer { busy[checkID] = nil }
                try Doctor.rebuildIndex(settings: try settings())
            }
        } catch {
            errors[checkID] = error.localizedDescription
        }
        await refresh()
        onChange()
    }

    func choose(chatModel: String) async {
        do {
            try Settings.write("ollama_model", chatModel, environment: environment)
        } catch {
            errors["chat-model"] = error.localizedDescription
        }
        await refresh()
        onChange()
    }

    /// Downloads `files` one after another, with one progress bar for all of them.
    private func download(_ files: [ModelFile], for checkID: String, into store: ModelStore) async throws {
        let total = Double(files.reduce(Int64(0)) { $0 + $1.bytes })
        var done = 0.0
        busy[checkID] = .some(0)
        defer { busy[checkID] = nil }
        for file in files where !store.isInstalled(file) {
            let before = done
            try await store.install(file) { fraction in
                let overall = (before + fraction * Double(file.bytes)) / max(total, 1)
                Task { @MainActor in self.busy[checkID] = .some(overall) }
            }
            done += Double(file.bytes)
        }
    }
}

// MARK: - View

struct SetupView: View {
    @ObservedObject var model: SetupModel
    var onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("NoteTaker Setup").font(.title2.weight(.semibold))
                Text(summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.errors["settings"] {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            ScrollView {
                VStack(spacing: 8) {
                    if let report = model.report {
                        ForEach(report.checks) { check in
                            CheckRow(check: check, report: report, model: model)
                        }
                    } else {
                        ProgressView("Checking…").frame(maxWidth: .infinity, minHeight: 200)
                    }
                }
            }
            HStack {
                Text("Everything runs on this Mac. Recordings never leave it.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("Recheck") { Task { await model.refresh() } }
                    .disabled(model.refreshing)
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var summary: String {
        guard let report = model.report else { return "Checking what NoteTaker needs…" }
        if report.blocking { return "A few things are needed before NoteTaker can make notes." }
        return "NoteTaker is ready. Start a recording from the menu bar."
    }
}

private struct CheckRow: View {
    let check: SetupCheck
    let report: SetupReport
    @ObservedObject var model: SetupModel

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundStyle(color).frame(width: 22)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(check.title).font(.headline)
                    Text(check.neededFor).font(.caption).foregroundStyle(.secondary)
                }
                Text(check.detail).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let error = model.errors[check.id] {
                    Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if let progress = model.busy[check.id] {
                    if let progress {
                        ProgressView(value: progress).progressViewStyle(.linear)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                } else if !check.fixes.isEmpty, check.state == .missing || check.state == .degraded {
                    HStack(spacing: 8) {
                        ForEach(Array(check.fixes.enumerated()), id: \.offset) { _, fix in
                            button(for: fix)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
    }

    @ViewBuilder
    private func button(for fix: SetupFix) -> some View {
        switch fix {
        case .chooseChatModel:
            let models = (report.ollamaModels ?? []).filter { !$0.contains("embed") }
            if !models.isEmpty {
                Menu("Choose Model") {
                    ForEach(models, id: \.self) { name in
                        Button(name) { Task { await model.choose(chatModel: name) } }
                    }
                }
                .fixedSize()
            }
        default:
            Button(title(for: fix)) { Task { await model.perform(fix, for: check.id) } }
        }
    }

    private func title(for fix: SetupFix) -> String {
        switch fix {
        case .downloadSpeechModel, .downloadSpeakerModels: return "Download"
        case .getOllama: return "Get Ollama"
        case .startOllama: return "Start Ollama"
        case .changeServer: return "Change Server…"
        case .pullChatModel(let name):
            let size = ModelCatalog.chatRecommendations.first { $0.name == name }.map { " (\(Doctor.size($0.downloadBytes)))" }
            return "Download \(name)\(size ?? "")"
        case .chooseChatModel: return "Choose Model"
        case .rebuildIndex: return "Rebuild Index"
        }
    }

    private var icon: String {
        switch check.state {
        case .ready: return "checkmark.circle.fill"
        case .degraded: return "exclamationmark.triangle.fill"
        case .missing: return "xmark.circle.fill"
        case .off: return "minus.circle"
        }
    }

    private var color: Color {
        switch check.state {
        case .ready: return .green
        case .degraded: return .orange
        case .missing: return .red
        case .off: return .secondary
        }
    }
}

// MARK: - Window

@MainActor
final class SetupWindowController: NSWindowController, NSWindowDelegate {
    private static var current: SetupWindowController?

    /// Shows the window (or brings it forward) and rechecks.
    static func show(model: SetupModel) {
        if let current {
            current.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task { await model.refresh() }
            return
        }
        let window = makeWindow(model: model)
        let controller = SetupWindowController(window: window)
        window.delegate = controller
        current = controller
        installMainMenu()
        NSApp.setActivationPolicy(.regular)  // a Dock icon while the window is open
        controller.showWindow(nil)
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        Task { await model.refresh() }
    }

    static func makeWindow(model: SetupModel) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "NoteTaker Setup"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SetupView(model: model, onDone: { [weak window] in
            window?.close()
        }))
        return window
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Self.current = nil
    }

    /// ⌘W and ⌘Q while the app has a Dock icon.
    private static func installMainMenu() {
        guard NSApp.mainMenu == nil else { return }
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit NoteTaker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        NSApp.mainMenu = main
    }

    /// Developer check: renders the window off-screen to a PNG and returns each row's state.
    static func renderForSelfTest(model: SetupModel, to url: URL) -> [String] {
        let window = makeWindow(model: model)
        guard let view = window.contentView else { return [] }
        view.layoutSubtreeIfNeeded()
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
        }
        return (model.report?.checks ?? []).map { check in
            let fixes = check.fixes.map { "\($0)" }.joined(separator: ", ")
            return "\(check.id) \(check.state.rawValue): \(check.detail)\(fixes.isEmpty ? "" : " [\(fixes)]")"
        }
    }
}
