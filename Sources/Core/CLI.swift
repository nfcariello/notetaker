import Foundation

/// Command-line entry points of the NoteTaker executable. The menu bar app runs
/// `NoteTaker process <session>` as a child process for each recording and reads
/// its STATUS / PROGRESS / RESULT / ERROR lines.
enum CLI {
    static let commands: Set<String> = ["process", "pending", "set", "doctor"]

    static func handles(_ args: [String]) -> Bool {
        args.count >= 2 && commands.contains(args[1])
    }

    static func run(_ args: [String]) -> Int32 {
        run(args, environment: ProcessInfo.processInfo.environment, out: { line in
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        })
    }

    static func run(_ args: [String], environment: [String: String], out: @escaping (String) -> Void,
                    makeProcessor: @escaping (Settings) -> SessionProcessor = productionProcessor) -> Int32 {
        let rest = Array(args.dropFirst(2))
        switch args.count >= 2 ? args[1] : "" {
        case "process" where rest.count == 1:
            return process(URL(fileURLWithPath: rest[0], isDirectory: true), environment: environment,
                           out: out, makeProcessor: makeProcessor)
        case "pending" where rest.isEmpty:
            do {
                let settings = try Settings.load(environment: environment)
                SessionProcessor.pendingSessions(in: settings.recordingsDir).forEach { out($0.path) }
                return 0
            } catch {
                out("ERROR \(oneLine(error))")
                return 1
            }
        case "set" where rest.count == 2:
            do {
                try Settings.write(rest[0], rest[1], environment: environment)
                out("OK \(rest[0])")
                return 0
            } catch {
                out("ERROR \(oneLine(error))")
                return 1
            }
        case "doctor" where rest.isEmpty || rest == ["--json"] || rest == ["--install"]:
            return doctor(json: rest == ["--json"], install: rest == ["--install"], environment: environment, out: out)
        default:
            out("usage: NoteTaker process <session-folder> | pending | set <key> <value> | doctor [--json | --install]")
            return 64
        }
    }

    static func productionProcessor(_ settings: Settings) -> SessionProcessor {
        let store = ModelStore(directory: settings.modelsDir)
        let client = OllamaClient(baseURL: settings.ollamaURL)
        var processor = SessionProcessor(
            settings: settings, store: store,
            makeTranscriber: { try WhisperTranscriber(modelURL: $0) },
            makeDiarizer: {
                SherpaDiarizer(segmentationModel: store.location(of: ModelCatalog.speakerSegmentation),
                               embeddingModel: store.location(of: ModelCatalog.speakerEmbedding))
            },
            summarizer: Summarizer(client: client, settings: settings))
        processor.organizer = Extractor(client: client, settings: settings)
        return processor
    }

    private static func process(_ dir: URL, environment: [String: String], out: @escaping (String) -> Void,
                                makeProcessor: @escaping (Settings) -> SessionProcessor) -> Int32 {
        let reporter = LineReporter(out: out)
        let outcome = waitFor {
            let settings = try Settings.load(environment: environment)
            return try await makeProcessor(settings).process(sessionDir: dir, reporter: reporter)
        }
        switch outcome {
        case .success(let result):
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let json = (try? encoder.encode(result)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            reporter.emit("RESULT \(json)")
            return 0
        case .failure(let error):
            reporter.emit("ERROR \(oneLine(error))")
            return 1
        }
    }

    /// Setup checks: prints them (or JSON); exits 1 while a required piece is missing.
    private static func doctor(json: Bool, install: Bool, environment: [String: String],
                               out: @escaping (String) -> Void) -> Int32 {
        let outcome: Result<SetupReport, Error> = waitFor {
            let settings = try Settings.load(environment: environment)
            let store = ModelStore(directory: settings.modelsDir)
            let client = OllamaClient(baseURL: settings.ollamaURL)
            var report = await Doctor.run(settings: settings, store: store, client: client)
            if install {
                try await Doctor.install(report, settings: settings, store: store, client: client) { out($0) }
                let updated = try Settings.load(environment: environment)
                report = await Doctor.run(settings: updated, store: store,
                                          client: OllamaClient(baseURL: updated.ollamaURL))
            }
            return report
        }
        switch outcome {
        case .success(let report):
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                out((try? encoder.encode(report)).map { String(decoding: $0, as: UTF8.self) } ?? "{}")
            } else {
                out(Doctor.text(report))
            }
            return report.blocking ? 1 : 0
        case .failure(let error):
            out("ERROR \(oneLine(error))")
            return 1
        }
    }

    private static func oneLine(_ error: Error) -> String {
        let text = error.localizedDescription.replacingOccurrences(of: "\n", with: " ")
        return text.isEmpty ? String(describing: type(of: error)) : text
    }

    /// Runs async work to completion from synchronous code (the CLI has no run loop).
    private static func waitFor<T>(_ work: @escaping () async throws -> T) -> Result<T, Error> {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task.detached {
            do { box.value = .success(try await work()) } catch { box.value = .failure(error) }
            semaphore.signal()
        }
        semaphore.wait()
        return box.value!
    }
}

private final class ResultBox<T> {
    var value: Result<T, Error>?
}

/// Writes protocol lines, one at a time, whatever thread they come from.
private final class LineReporter: ProgressReporting {
    private let out: (String) -> Void
    private let lock = NSLock()
    private var lastProgress = ""

    init(out: @escaping (String) -> Void) { self.out = out }

    func emit(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        out(line)
    }

    func status(_ text: String) { emit("STATUS \(text)") }

    func progress(_ fraction: Double) {
        let text = String(format: "%.3f", fraction)
        lock.lock()
        let repeated = text == lastProgress
        lastProgress = text
        lock.unlock()
        if !repeated { emit("PROGRESS \(text)") }
    }
}
