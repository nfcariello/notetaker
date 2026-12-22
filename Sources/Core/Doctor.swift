import AppKit
import Foundation
import Metal

enum CheckState: String, Codable {
    case ready, degraded, missing, off
}

/// Something the Setup window (or `doctor --install`) can do about a check.
enum SetupFix: Codable, Equatable {
    case downloadSpeechModel(String)
    case downloadSpeakerModels
    case getOllama
    case startOllama
    case changeServer
    case pullChatModel(String)
    case chooseChatModel
    case rebuildIndex

    var hint: String {
        switch self {
        case .downloadSpeechModel: return "download it: NoteTaker doctor --install (or Setup in the menu)"
        case .downloadSpeakerModels: return "download them now: NoteTaker doctor --install"
        case .getOllama: return "install Ollama from https://ollama.com/download"
        case .startOllama: return "open the Ollama app"
        case .changeServer: return "point NoteTaker at another server: Summaries ▸ Change Server… (ollama_url)"
        case .pullChatModel(let name): return "download \(name): ollama pull \(name) (or NoteTaker doctor --install)"
        case .chooseChatModel: return "choose an installed model under Summaries (ollama_model)"
        case .rebuildIndex: return "rebuild it: NoteTaker reindex (or Rebuild Index in Setup)"
        }
    }
}

struct SetupCheck: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var neededFor: String
    var state: CheckState
    var detail: String
    var fixes: [SetupFix]
    var required: Bool
}

struct SetupReport: Codable, Equatable {
    var checks: [SetupCheck]
    var ollamaModels: [String]?
    var chatModel: String?
    /// Any required check is missing.
    var blocking: Bool
    /// What to show in the menu: the detail of each required check that's missing.
    var problems: [String]
}

/// How Ollama is installed on this Mac, and how to start it.
struct OllamaEnvironment {
    var appInstalled: () -> Bool
    var start: () -> Void

    static let live = OllamaEnvironment(
        appInstalled: { appURL() != nil || commandURL() != nil },
        start: {
            if let app = appURL() {
                NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            } else if let command = commandURL() {
                let process = Process()
                process.executableURL = command
                process.arguments = ["serve"]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try? process.run()
            }
        })

    private static func appURL() -> URL? {
        let candidates = ["/Applications/Ollama.app",
                          NSHomeDirectory() + "/Applications/Ollama.app"].map { URL(fileURLWithPath: $0) }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.electron.ollama")
    }

    private static func commandURL() -> URL? {
        ["/usr/local/bin/ollama", "/opt/homebrew/bin/ollama"].map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Whether `url` points at this Mac (so NoteTaker can offer to install or start Ollama).
    static func isLocal(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }
}

/// Checks everything NoteTaker needs, says what's wrong in plain words, and
/// fixes what it can (model downloads). Used by the Setup window, the menu
/// and `NoteTaker doctor`.
enum Doctor {
    static let speakerFiles = [ModelCatalog.speakerSegmentation, ModelCatalog.speakerEmbedding]

    static func size(_ bytes: Int64) -> String {
        bytes >= 1_000_000_000 ? String(format: "%.1f GB", Double(bytes) / 1e9)
                               : "\(Int((Double(bytes) / 1e6).rounded())) MB"
    }

    /// "Medium (recommended)" → "Medium".
    private static func shortName(_ model: SpeechModel) -> String {
        model.label.components(separatedBy: " (").first ?? model.label
    }

    static func run(settings: Settings, store: ModelStore, client: OllamaClient,
                    environment: OllamaEnvironment = .live,
                    memoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
                    speechModel: (String) -> SpeechModel? = ModelCatalog.speechModel(id:),
                    legacyWhisperCache: URL = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".cache/whisper", isDirectory: true)) async -> SetupReport {
        var checks: [SetupCheck] = []

        // Engines: bundled, so only the GPU can be missing.
        let engines = "whisper.cpp \(EngineInfo.whisperBuild) · sherpa-onnx \(EngineInfo.sherpaVersion)"
        if let gpu = MTLCreateSystemDefaultDevice() {
            checks.append(SetupCheck(id: "engines", title: "Speech engines", neededFor: "Transcription",
                                     state: .ready, detail: "\(engines) · \(gpu.name)", fixes: [], required: false))
        } else {
            checks.append(SetupCheck(id: "engines", title: "Speech engines", neededFor: "Transcription",
                                     state: .degraded,
                                     detail: "No GPU found; transcription will use the CPU and be slower (\(engines))",
                                     fixes: [], required: false))
        }

        // Speech model.
        var speech = SetupCheck(id: "speech-model", title: "Speech model", neededFor: "Transcription",
                                state: .ready, detail: "", fixes: [], required: true)
        if let model = speechModel(settings.whisperModel) {
            if store.isInstalled(model.file) {
                speech.detail = "\(shortName(model)) (\(model.id))"
            } else {
                speech.state = .missing
                speech.detail = "The \(shortName(model)) speech model (\(size(model.file.bytes))) isn't downloaded yet"
                speech.fixes = [.downloadSpeechModel(model.id)]
            }
        } else {
            speech.state = .missing
            speech.detail = "Unknown speech model '\(settings.whisperModel)'"
            speech.fixes = [.downloadSpeechModel(ModelCatalog.defaultSpeechModelID)]
        }
        if speech.state == .missing, hasLegacyModels(legacyWhisperCache) {
            speech.detail += ". Models downloaded by NoteTaker 0.3 can't be reused by the new engine."
        }
        checks.append(speech)

        // Speaker models: optional, fetched on first use.
        var speakers = SetupCheck(id: "speaker-models", title: "Speaker models",
                                  neededFor: "Telling voices on the call apart",
                                  state: .ready, detail: "pyannote 3.0 + WeSpeaker ResNet34", fixes: [], required: false)
        if !settings.separateSpeakers {
            speakers.state = .off
            speakers.detail = "Off (separate_speakers = false)"
        } else if !speakerFiles.allSatisfy(store.isInstalled) {
            let missing = speakerFiles.filter { !store.isInstalled($0) }.reduce(Int64(0)) { $0 + $1.bytes }
            speakers.state = .degraded
            speakers.detail = "Downloads on first use (\(size(missing)))"
            speakers.fixes = [.downloadSpeakerModels]
        }
        checks.append(speakers)

        // Ollama server.
        let url = client.baseURL
        var ollama = SetupCheck(id: "ollama", title: "Ollama", neededFor: "Summaries",
                                state: .ready, detail: "", fixes: [], required: true)
        var models: [OllamaModel]?
        do {
            let version = try await client.version()
            ollama.detail = "Ollama \(version) at \(url)"
            models = try? await client.models()
        } catch {
            ollama.state = .missing
            if !OllamaEnvironment.isLocal(url) {
                ollama.detail = "Can't reach the Ollama server at \(url)"
                ollama.fixes = [.changeServer]
            } else if environment.appInstalled() {
                ollama.detail = "Ollama is installed but not running"
                ollama.fixes = [.startOllama, .changeServer]
            } else {
                ollama.detail = "Ollama isn't installed. NoteTaker uses it to write summaries."
                ollama.fixes = [.getOllama, .changeServer]
            }
        }
        checks.append(ollama)

        // Chat model.
        var chat = SetupCheck(id: "chat-model", title: "Summary model", neededFor: "Summaries",
                              state: .missing, detail: "Needs Ollama first", fixes: [], required: true)
        var chatModel: String?
        if ollama.state == .ready, let models {
            let names = Set(models.map(\.name))
            let chatModels = models.filter { !$0.name.contains("embed") }
            let configured = settings.ollamaModel
            if !configured.isEmpty {
                if names.contains(configured) || names.contains("\(configured):latest") {
                    chat.state = .ready
                    chat.detail = "Using \(configured)"
                    chatModel = configured
                } else {
                    chat.detail = "The model '\(configured)' isn't installed on \(url)"
                    chat.fixes = [.chooseChatModel, .pullChatModel(configured)]
                }
            } else if let newest = chatModels.sorted(by: { $0.modifiedAt > $1.modifiedAt }).first {
                chat.state = .ready
                chat.detail = "Using \(newest.name)"
                chatModel = newest.name
            } else {
                let recommended = ModelCatalog.recommendedChatModel(memoryBytes: memoryBytes)
                chat.detail = "No chat model is installed on \(url). \(recommended.name) "
                    + "(\(size(recommended.downloadBytes))) suits this Mac."
                chat.fixes = [.pullChatModel(recommended.name), .chooseChatModel]
            }
        } else if ollama.state == .ready {
            chat.detail = "Couldn't list the models on \(url)"
            chat.fixes = [.chooseChatModel]
        }
        checks.append(chat)

        // Notes folder.
        var notes = SetupCheck(id: "notes-folder", title: "Notes folder", neededFor: "Saving notes",
                               state: .ready, detail: abbreviate(settings.notesDir.path), fixes: [], required: true)
        if !isWritable(settings.notesDir) {
            notes.state = .missing
            notes.detail = "Can't save notes in \(abbreviate(settings.notesDir.path))"
        } else {
            do {
                let index = try NoteIndex(url: settings.indexFile)
                _ = try index.sync(notesDir: settings.notesDir)
                notes.detail += " · \(try index.count(.all)) notes indexed"
            } catch {
                notes.state = .degraded
                notes.detail += " · the search index can't be opened"
                notes.fixes = [.rebuildIndex]
            }
        }
        checks.append(notes)

        let missingRequired = checks.filter { $0.required && $0.state == .missing }
        // "Needs Ollama first" would only repeat the Ollama problem in the menu.
        let problems = missingRequired.filter { !($0.id == "chat-model" && ollama.state != .ready) }.map(\.detail)
        return SetupReport(checks: checks, ollamaModels: models.map { $0.map(\.name).sorted() },
                           chatModel: chatModel, blocking: !missingRequired.isEmpty, problems: problems)
    }

    /// One row per check ("✓ Title: detail"), with a "fix:" line under each problem.
    static func text(_ report: SetupReport) -> String {
        report.checks.map { check in
            let mark: String
            switch check.state {
            case .ready: mark = "✓"
            case .degraded: mark = "⚠"
            case .missing: mark = "✗"
            case .off: mark = "–"
            }
            var row = "\(mark) \(check.title): \(check.detail)"
            if check.state == .missing || check.state == .degraded {
                for fix in check.fixes { row += "\n   fix: \(fix.hint)" }
            }
            return row
        }.joined(separator: "\n")
    }

    /// Downloads what the report says is missing: the speech model, the speaker
    /// models, and a chat model only when the Ollama server has none at all.
    static func install(_ report: SetupReport, settings: Settings, store: ModelStore, client: OllamaClient,
                        speechModel: (String) -> SpeechModel? = ModelCatalog.speechModel(id:),
                        log: @escaping (String) -> Void) async throws {
        for check in report.checks {
            for fix in check.fixes {
                switch fix {
                case .downloadSpeechModel(let id):
                    guard let model = speechModel(id) else { throw ProcessingError.unknownSpeechModel(id) }
                    try await download(model.file, name: "the \(shortName(model)) speech model", store: store, log: log)
                    if settings.whisperModel != id {
                        try Settings.write("whisper_model", id, environment: settingsEnvironment(settings))
                    }
                case .downloadSpeakerModels:
                    for file in speakerFiles {
                        try await download(file, name: file.fileName, store: store, log: log)
                    }
                case .pullChatModel(let name) where check.id == "chat-model":
                    guard let installed = report.ollamaModels else {
                        log("Ollama isn't running; start it, then run doctor --install again.")
                        continue
                    }
                    guard installed.allSatisfy({ $0.contains("embed") }) else { continue }
                    log("Downloading \(name) with Ollama…")
                    let steps = Counter()
                    try await client.pull(name) { fraction, status in
                        guard let fraction else { return }
                        let step = Int(fraction * 10)
                        if steps.exchange(step) != step { log("  \(status) \(step * 10)%") }
                    }
                    log("  done")
                case .rebuildIndex:
                    log("Rebuilt the search index: \(try rebuildIndex(settings: settings)) notes")
                default:
                    continue
                }
            }
        }
    }

    /// Builds the search index again from the notes. Returns how many notes it holds. The
    /// index is emptied in place, so an open Library keeps a working connection; only an
    /// index that can't be opened at all is deleted and made anew.
    @discardableResult
    static func rebuildIndex(settings: Settings) throws -> Int {
        let index: NoteIndex
        if let existing = try? NoteIndex(url: settings.indexFile), (try? existing.reset()) != nil {
            index = existing
        } else {
            for suffix in ["", "-wal", "-shm"] {
                let url = URL(fileURLWithPath: settings.indexFile.path + suffix)
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            }
            index = try NoteIndex(url: settings.indexFile)
        }
        _ = try index.sync(notesDir: settings.notesDir)
        return try index.count(.all)
    }

    private static func download(_ file: ModelFile, name: String, store: ModelStore,
                                 log: @escaping (String) -> Void) async throws {
        guard !store.isInstalled(file) else { return }
        log("Downloading \(name) (\(size(file.bytes)))…")
        let steps = Counter()
        try await store.install(file) { fraction in
            let step = Int(fraction * 10)
            if steps.exchange(step) != step, step < 10 { log("  \(step * 10)%") }
        }
        log("  done")
    }

    /// The environment that loads `settings` again (its home folder), for writing a setting.
    private static func settingsEnvironment(_ settings: Settings) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["NOTETAKER_HOME"] = settings.homeDir.path
        return environment
    }

    private static func hasLegacyModels(_ dir: URL) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return files.contains { $0.hasSuffix(".pt") }
    }

    private static func isWritable(_ dir: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let probe = dir.appendingPathComponent(".notetaker-write-test-\(UUID().uuidString)")
            try Data().write(to: probe)
            try FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    private static func abbreviate(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

/// A lock-protected Int, for progress callbacks that arrive on other threads.
final class Counter {
    private let lock = NSLock()
    private var value = -1
    func exchange(_ new: Int) -> Int { lock.lock(); defer { lock.unlock() }; let old = value; value = new; return old }
}
