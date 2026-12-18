// Pipeline.swift: turns recordings into notes in a child process, and gathers
// the settings and setup state the menu shows.
//
// Processing runs in a second copy of this executable (`NoteTaker process
// <folder>`, see CLI.swift), so a crash in an engine can't take the menu bar app
// down and model memory is freed when it exits. It reports progress as lines on
// stdout: STATUS <text>, PROGRESS <0..1>, RESULT <json>, ERROR <text>.

import Foundation

struct FinishedNote {
    let path: URL
    let title: String
    let warnings: [String]
}

struct PipelineInfo {
    var settings: Settings?
    var report: SetupReport?
    var ollamaURL = ""
    var ollamaModel = ""            // "" means automatic
    var ollamaModelEffective = ""
    var ollamaModels: [String]?   // nil when the server can't be reached
    var whisperModel = ""
    var whisperInstalled: Set<String> = []
    var separateSpeakers = true
    var envOverrides: [String] = []
    var problems: [String] = []

    /// Settings, then the setup checks (which also list the Ollama models).
    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) async -> PipelineInfo {
        var info = PipelineInfo()
        let settings: Settings
        do {
            settings = try Settings.load(environment: environment)
        } catch {
            info.problems = ["Settings error: \(error.localizedDescription)"]
            return info
        }
        let store = ModelStore(directory: settings.modelsDir)
        let report = await Doctor.run(settings: settings, store: store,
                                      client: OllamaClient(baseURL: settings.ollamaURL))
        info.settings = settings
        info.report = report
        info.ollamaURL = settings.ollamaURL
        info.ollamaModel = settings.ollamaModel
        info.ollamaModelEffective = report.chatModel ?? ""
        info.ollamaModels = report.ollamaModels
        info.whisperModel = settings.whisperModel
        info.whisperInstalled = Set(ModelCatalog.speechModels.filter { store.isInstalled($0.file) }.map(\.id))
        info.separateSpeakers = settings.separateSpeakers
        info.envOverrides = settings.envOverrides
        info.problems = report.problems
        return info
    }

    func check(_ id: String) -> SetupCheck? {
        report?.checks.first { $0.id == id }
    }
}

enum PipelineError: LocalizedError {
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Cancelled."
        case .failed(let message): return message
        }
    }
}

/// Turns one recording folder into a note.
final class PipelineJob {
    let session: URL
    private(set) var status = "Waiting…"
    private(set) var progress: Double?
    private var process: Process?
    private var cancelled = false

    init(session: URL) {
        self.session = session
    }

    func run(paths: AppPaths, onUpdate: @escaping () -> Void,
             completion: @escaping (Result<FinishedNote, PipelineError>) -> Void) {
        guard let executable = Bundle.main.executableURL else {
            completion(.failure(.failed("NoteTaker couldn't find its own program file.")))
            return
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["process", session.path]
        process.environment = ProcessInfo.processInfo.environment  // NOTETAKER_* pass through
        let stdout = Pipe()
        process.standardOutput = stdout
        let logHandle = Log.appendingHandle(paths.logFile)
        process.standardError = logHandle ?? FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        var result: FinishedNote?
        var errorMessage: String?
        var buffer = Data()
        let finished = DispatchGroup()

        func handle(line: String) {
            let (kind, payload) = line.split(separator: " ", maxSplits: 1).map(String.init).pair
            switch kind {
            case "STATUS":
                onMain { self.status = payload; self.progress = nil; onUpdate() }
            case "PROGRESS":
                if let value = Double(payload) { onMain { self.progress = value; onUpdate() } }
            case "RESULT":
                if let data = payload.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let path = json["note_path"] as? String {
                    result = FinishedNote(path: URL(fileURLWithPath: path),
                                        title: json["title"] as? String ?? "Meeting",
                                        warnings: json["warnings"] as? [String] ?? [])
                }
            case "ERROR":
                errorMessage = payload
            default:
                break
            }
        }

        finished.enter() // stdout reaches EOF
        stdout.fileHandleForReading.readabilityHandler = { handleOut in
            let data = handleOut.availableData
            if data.isEmpty {
                handleOut.readabilityHandler = nil
                if !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8) { handle(line: line) }
                finished.leave()
                return
            }
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if let line = String(data: lineData, encoding: .utf8) { handle(line: line) }
            }
        }

        finished.enter() // process exits
        process.terminationHandler = { _ in finished.leave() }

        finished.notify(queue: .main) {
            try? logHandle?.close()
            let exitCode = process.terminationStatus
            if let result {
                completion(.success(result))
            } else if self.cancelled {
                completion(.failure(.cancelled))
            } else if let errorMessage {
                completion(.failure(.failed(errorMessage)))
            } else {
                completion(.failure(.failed("Processing stopped unexpectedly (exit code \(exitCode)). "
                    + "Details are in notetaker.log.")))
            }
        }

        do {
            try process.run()
            self.process = process
            Log.write("Processing \(session.lastPathComponent) (pid \(process.processIdentifier))")
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            try? logHandle?.close()
            completion(.failure(.failed("Couldn't start processing: \(error.localizedDescription)")))
        }
    }

    func cancel() {
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }
}

private extension Array where Element == String {
    var pair: (String, String) { (first ?? "", count > 1 ? self[1] : "") }
}
