// Pipeline.swift: runs the Python pipeline (Whisper + Ollama) as a child process.
//
// `python3 -m notetaker process <folder>` reports progress as lines on stdout:
// STATUS <text>, PROGRESS <0..1>, RESULT <json>, ERROR <text>.

import Foundation

struct FinishedNote {
    let path: URL
    let title: String
    let warnings: [String]
}

struct PipelineInfo {
    var settingsFile: URL?
    var notesDir: URL?
    var recordingsDir: URL?
    var ollamaURL = ""
    var ollamaModel = ""            // "" means automatic
    var ollamaModelEffective = ""
    var ollamaModels: [String]?   // nil when the server can't be reached
    var whisperModel = ""
    var whisperModels: [String] = []
    var whisperCached: [String] = []
    var separateSpeakers = true
    var speakerSeparation = ""     // off, not installed, downloads on first use, ready
    var envOverrides: [String] = []
    var problems: [String] = []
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
        guard let python = paths.python else {
            completion(.failure(.failed("python3 wasn't found.")))
            return
        }
        let process = Process()
        process.executableURL = python
        process.arguments = ["-m", "notetaker", "process", session.path]
        process.currentDirectoryURL = paths.supportDir
        process.environment = paths.pythonEnvironment()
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
                completion(.failure(.failed("The pipeline stopped unexpectedly (exit code \(exitCode)). "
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
            completion(.failure(.failed("Couldn't start python3: \(error.localizedDescription)")))
        }
    }

    func cancel() {
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }

    /// Asks the pipeline for its settings and any environment problems.
    static func fetchInfo(paths: AppPaths, completion: @escaping (PipelineInfo) -> Void) {
        guard let python = paths.python else {
            completion(PipelineInfo(problems: [
                "No Python 3 with Whisper was found. Install Python 3, then run: "
                + "python3 -m pip install openai-whisper",
            ]))
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = python
            process.arguments = ["-m", "notetaker", "info"]
            process.currentDirectoryURL = paths.supportDir
            process.environment = paths.pythonEnvironment()
            let stdout = Pipe()
            process.standardOutput = stdout
            let logHandle = Log.appendingHandle(paths.logFile)
            defer { try? logHandle?.close() }
            process.standardError = logHandle ?? FileHandle.nullDevice
            var info = PipelineInfo()
            do {
                try process.run()
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    info.notesDir = (json["notes_dir"] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
                    info.recordingsDir = (json["recordings_dir"] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
                    info.ollamaURL = json["ollama_url"] as? String ?? ""
                    info.settingsFile = (json["settings_file"] as? String).map { URL(fileURLWithPath: $0) }
                    info.ollamaModel = json["ollama_model"] as? String ?? ""
                    info.ollamaModelEffective = json["ollama_model_effective"] as? String ?? ""
                    info.ollamaModels = json["ollama_models"] as? [String]
                    info.whisperModel = json["whisper_model"] as? String ?? ""
                    info.whisperModels = json["whisper_models"] as? [String] ?? []
                    info.whisperCached = json["whisper_cached"] as? [String] ?? []
                    info.separateSpeakers = json["separate_speakers"] as? Bool ?? true
                    info.speakerSeparation = json["speaker_separation"] as? String ?? ""
                    info.envOverrides = json["env_overrides"] as? [String] ?? []
                    info.problems = json["problems"] as? [String] ?? []
                } else {
                    info.problems = ["The Python pipeline couldn't start. Details are in notetaker.log."]
                }
            } catch {
                info.problems = ["Couldn't run python3: \(error.localizedDescription)"]
            }
            DispatchQueue.main.async { completion(info) }
        }
    }

    /// Changes one value in settings.toml. Completion gets an error message, or nil.
    static func setSetting(_ key: String, _ value: String, paths: AppPaths,
                           completion: @escaping (String?) -> Void) {
        guard let python = paths.python else {
            completion("python3 wasn't found.")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = python
            process.arguments = ["-m", "notetaker", "set", key, value]
            process.currentDirectoryURL = paths.supportDir
            process.environment = paths.pythonEnvironment()
            let stdout = Pipe()
            process.standardOutput = stdout
            let logHandle = Log.appendingHandle(paths.logFile)
            defer { try? logHandle?.close() }
            process.standardError = logHandle ?? FileHandle.nullDevice
            var failure: String?
            do {
                try process.run()
                let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    failure = output.hasPrefix("ERROR ") ? String(output.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                        : "Couldn't save the setting."
                }
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async { completion(failure) }
        }
    }
}

private extension Array where Element == String {
    var pair: (String, String) { (first ?? "", count > 1 ? self[1] : "") }
}
