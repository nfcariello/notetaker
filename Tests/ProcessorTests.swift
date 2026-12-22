import Foundation
import Testing

struct FakeTranscriber: Transcribing {
    var segments: [Segment]
    func transcribe(_ samples: [Float], language: String, wordTimestamps: Bool,
                    progress: @escaping (Double) -> Void) throws -> Transcript {
        progress(0.5); progress(1)
        return Transcript(segments: segments, seconds: 1.234)
    }
}

final class FakeDiarizer: Diarizing {
    var turns: [SpeakerTurn] = []
    var error: Error?
    private(set) var calls = 0
    func diarize(_ samples: [Float], threshold: Double, progress: @escaping (Double) -> Void) throws -> [SpeakerTurn] {
        calls += 1
        if let error { throw error }
        return turns
    }
}

struct Boom: LocalizedError { var errorDescription: String? { "boom" } }

final class FakeSummarizer: Summarizing {
    var markdown = "TITLE: Weekly Sync\n## Summary\nok"
    var error: Error?
    private(set) var calls = 0
    func summarize(_ transcript: String) async throws -> (markdown: String, model: String) {
        calls += 1
        if let error { throw error }
        return (markdown, "m:1b")
    }
}

final class FakeOrganizer: Organizing, @unchecked Sendable {
    var extraction = Extraction(type: "Team meeting", people: ["Alex Kim"], projects: [], tags: ["budget"],
                                summary: "Agreed to trim.", actions: [])
    var error: Error?
    private let lock = NSLock()
    private var _inputs: [ExtractionInput] = []
    var inputs: [ExtractionInput] { lock.lock(); defer { lock.unlock() }; return _inputs }
    var delayNanoseconds: UInt64 = 0
    /// Throws `error` only from this call on (1-based); nil means every call.
    var errorFromCall: Int?
    func extract(_ input: ExtractionInput) async throws -> Extraction {
        lock.lock(); _inputs.append(input); let call = _inputs.count; lock.unlock()
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        if let error, call >= (errorFromCall ?? 1) { throw error }
        return extraction
    }
}

final class RecordingReporter: ProgressReporting {
    private let lock = NSLock()
    private var _statuses: [String] = []
    func status(_ text: String) { lock.lock(); _statuses.append(text); lock.unlock() }
    func progress(_ fraction: Double) {}
    var statuses: [String] { lock.lock(); defer { lock.unlock() }; return _statuses }
}

/// A temp settings home with notes and recordings folders, and one session.
struct ProcessorFixture {
    let home: TempHome
    let settings: Settings
    let session: URL
    let store: ModelStore
    let transcriber = FakeTranscriber(segments: [
        Segment(start: 0, end: 1, text: "Hello everyone.", words: []),
        Segment(start: 1, end: 2, text: "Let's begin.", words: []),
    ])
    let diarizer = FakeDiarizer()
    let summarizer = FakeSummarizer()

    init(env: [String: String] = [:], mic: [Float]? = sine(1), system: [Float]? = sine(1),
         installModels: Bool = true) throws {
        var home = try TempHome()
        home.environment["NOTETAKER_NOTES_DIR"] = home.url.appendingPathComponent("Notes Folder").path
        home.environment["NOTETAKER_RECORDINGS_DIR"] = home.url.appendingPathComponent("recordings").path
        home.environment.merge(env) { $1 }
        self.home = home
        settings = try Settings.load(environment: home.environment)
        session = settings.recordingsDir.appendingPathComponent("2026-12-17_140000", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        if let mic { try AudioIO.writeWAV16k(mic, to: session.appendingPathComponent("mic.wav")) }
        if let system { try AudioIO.writeWAV16k(system, to: session.appendingPathComponent("system.wav")) }
        store = ModelStore(directory: settings.modelsDir, configuration: StubURLProtocol.configuration())
        if installModels {
            let speech = ModelCatalog.speechModel(id: settings.whisperModel)?.file
            for file in [ModelCatalog.speakerSegmentation, ModelCatalog.speakerEmbedding] + [speech].compactMap({ $0 }) {
                try fakeInstall(file)
            }
        }
    }

    /// A sparse file of the catalog size, which `ModelStore.isInstalled` accepts.
    func fakeInstall(_ file: ModelFile) throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let url = store.location(of: file)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(file.bytes))
        try handle.close()
    }

    let logged = LogLines()

    func processor(resolve: ((String) -> SpeechModel?)? = nil, organizer: Organizing? = nil) -> SessionProcessor {
        let transcriber = self.transcriber, diarizer = self.diarizer, logged = self.logged
        var processor = SessionProcessor(settings: settings, store: store,
                                         makeTranscriber: { _ in transcriber },
                                         makeDiarizer: { diarizer },
                                         summarizer: summarizer)
        if let resolve { processor.resolveSpeechModel = resolve }
        processor.organizer = organizer
        processor.log = { logged.append($0) }
        return processor
    }

    func run(_ reporter: RecordingReporter = RecordingReporter(), organizer: Organizing? = nil) async throws -> NoteResult {
        try await processor(organizer: organizer).process(sessionDir: session, reporter: reporter)
    }

    func note(_ result: NoteResult) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: result.notePath), encoding: .utf8)
    }
}

final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    func append(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
}

func sine(_ seconds: Double, amplitude: Float = 0.3) -> [Float] {
    (0..<Int(seconds * 16_000)).map { amplitude * sin(Float($0) * 2 * .pi * 440 / 16_000) }
}

@Suite struct ProcessorTests {
    @Test func writesFullNote() async throws {
        let f = try ProcessorFixture()
        let reporter = RecordingReporter()
        let result = try await f.run(reporter)
        #expect(result.title == "Weekly Sync")
        #expect(result.warnings.isEmpty)
        #expect(result.transcriptionSeconds == 1.2)
        let url = URL(fileURLWithPath: result.notePath)
        #expect(url.deletingLastPathComponent().standardizedFileURL == f.settings.notesDir.standardizedFileURL)
        #expect(url.lastPathComponent == "2026-12-17 1400 Weekly Sync.md")
        let note = try f.note(result)
        #expect(note.hasPrefix("# Weekly Sync\n\n- **Recorded:** Thursday, December 17, 2026 at 2:00 PM\n- **Duration:** 0:01\n"))
        #expect(note.contains("- **Transcription:** Whisper `\(f.settings.whisperModel)` · **Summary:** Ollama `m:1b`"))
        #expect(note.contains("## Summary\nok"))
        #expect(note.contains("<summary>Full transcript</summary>\n\n[00:00] "))
        #expect(note.contains("Hello everyone."))
        #expect(!FileManager.default.fileExists(atPath: f.session.path))
        #expect(reporter.statuses == ["Mixing audio…", "Checking audio levels…", "Transcribing…",
                                      "Separating speakers…", "Summarizing…", "Writing note…"])
        #expect(f.diarizer.calls == 1)
    }

    @Test func noAudioNote() async throws {
        let silent = [Float](repeating: 0, count: 16_000)
        let f = try ProcessorFixture(mic: silent, system: silent)
        let result = try await f.run()
        #expect(result.title == "Meeting (no audio)")
        #expect(result.transcriptionSeconds == nil)
        #expect(try f.note(result).contains("> ⚠️ The recording is silent."))
        #expect(f.summarizer.calls == 0)
        #expect(!FileManager.default.fileExists(atPath: f.session.path))
    }

    @Test func noTracksThrows() async throws {
        let f = try ProcessorFixture(mic: nil, system: nil)
        await #expect(throws: (any Error).self) { _ = try await f.run() }
        do { _ = try await f.run() } catch {
            #expect(error.localizedDescription == "No audio was recorded in this session.")
        }
        #expect(FileManager.default.fileExists(atPath: f.session.path))
    }

    @Test func summaryFailureKeepsTranscript() async throws {
        let f = try ProcessorFixture()
        f.summarizer.error = Boom()
        let result = try await f.run()
        #expect(result.title == "Meeting transcript")
        let note = try f.note(result)
        #expect(note.contains("> ⚠️ No summary: boom The full transcript is below."))
        #expect(note.contains("**Summary:** none"))
        #expect(note.contains("Let's begin."))
    }

    @Test func emptyTranscriptWarns() async throws {
        let f = try ProcessorFixture()
        let processor = SessionProcessor(settings: f.settings, store: f.store,
                                         makeTranscriber: { _ in FakeTranscriber(segments: []) },
                                         makeDiarizer: { f.diarizer }, summarizer: f.summarizer)
        let result = try await processor.process(sessionDir: f.session, reporter: RecordingReporter())
        #expect(result.warnings == ["Whisper found no speech in the recording."])
        #expect(f.summarizer.calls == 0)
        #expect(f.diarizer.calls == 0)
        #expect(result.title == "Meeting transcript")
    }

    @Test func keepRecordingsWritesMarker() async throws {
        let f = try ProcessorFixture(env: ["NOTETAKER_KEEP_RECORDINGS": "true"])
        let result = try await f.run()
        let marker = f.session.appendingPathComponent("processed.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? [String: String]
        #expect(json == ["note": result.notePath])
        #expect(FileManager.default.fileExists(atPath: f.session.appendingPathComponent("mic.wav").path))
        #expect(FileManager.default.fileExists(atPath: f.session.appendingPathComponent("system.wav").path))
    }

    @Test func diarizerFailureWarnsAndContinues() async throws {
        let f = try ProcessorFixture()
        f.diarizer.error = Boom()
        let result = try await f.run()
        #expect(result.warnings == ["Couldn't separate the speakers on the call: boom"])
        #expect(result.title == "Weekly Sync")
    }

    @Test func speakersOffSkipsDiarizer() async throws {
        let f = try ProcessorFixture(env: ["NOTETAKER_SEPARATE_SPEAKERS": "false"])
        _ = try await f.run()
        #expect(f.diarizer.calls == 0)
    }

    @Test func noSystemTrackSkipsDiarizer() async throws {
        let f = try ProcessorFixture(system: nil)
        let result = try await f.run()
        #expect(f.diarizer.calls == 0)
        #expect(result.warnings.first?.hasPrefix("Other participants (system audio) weren't recorded.") == true)
    }

    @Test func turnsBecomeSpeakerLabels() async throws {
        let f = try ProcessorFixture(mic: sine(4, amplitude: 0.001), system: sine(4))
        let words: [(String, Double, Double)] = [(" One", 0, 0.5), (" two", 0.5, 1), (" three.", 1, 1.5),
                                                 (" Four", 2, 2.5), (" five", 2.5, 3), (" six.", 3, 3.5)]
        f.diarizer.turns = [SpeakerTurn(start: 0, end: 1.8, speaker: 4), SpeakerTurn(start: 1.9, end: 4, speaker: 9)]
        let processor = SessionProcessor(settings: f.settings, store: f.store,
                                         makeTranscriber: { _ in FakeTranscriber(segments: [segment(words)]) },
                                         makeDiarizer: { f.diarizer }, summarizer: f.summarizer)
        let result = try await processor.process(sessionDir: f.session, reporter: RecordingReporter())
        let note = try f.note(result)
        #expect(note.contains("[00:00] Speaker 1: One two three.\n[00:02] Speaker 2: Four five six."))
    }

    @Test func missingSpeakerModelsDownloadFirst() async throws {
        let f = try ProcessorFixture(installModels: false)
        try f.fakeInstall(ModelCatalog.speechModel(id: f.settings.whisperModel)!.file)
        // Speaker models are missing and the network refuses: warn and carry on.
        let processor = SessionProcessor(settings: f.settings,
                                         store: ModelStore(directory: f.settings.modelsDir,
                                                           configuration: refusingConfiguration()),
                                         makeTranscriber: { _ in f.transcriber }, makeDiarizer: { f.diarizer },
                                         summarizer: f.summarizer)
        let reporter = RecordingReporter()
        let result = try await processor.process(sessionDir: f.session, reporter: reporter)
        #expect(reporter.statuses.contains("Downloading speaker models (one time)…"))
        #expect(result.warnings.count == 1)
        #expect(result.warnings[0].hasPrefix("Couldn't separate the speakers on the call: "))
        #expect(f.diarizer.calls == 0)
    }

    @Test func missingModelDownloadsThenTranscribes() async throws {
        let payload = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(chunks: [payload.prefix(100_000), payload.suffix(100_000)], chunkDelay: 0.005) }
        let fake = SpeechModel(id: "fake", label: "Fake", file: ModelFile(
            fileName: "ggml-fake.bin", url: URL(string: "\(base)/ggml-fake.bin")!,
            bytes: Int64(payload.count), sha256: sha256Hex(payload)), englishOnly: true)
        let f = try ProcessorFixture(env: ["NOTETAKER_WHISPER_MODEL": "fake"])
        let reporter = RecordingReporter()
        let result = try await f.processor(resolve: { $0 == "fake" ? fake : nil })
            .process(sessionDir: f.session, reporter: reporter)
        #expect(reporter.statuses.contains { $0.hasPrefix("Downloading speech model…") })
        #expect(f.store.isInstalled(fake.file))
        #expect(try f.note(result).contains("Whisper `fake`"))
    }

    @Test func offlineModelFailureKeepsRecording() async throws {
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(error: URLError(.notConnectedToInternet)) }
        let fake = SpeechModel(id: "fake", label: "Fake", file: ModelFile(
            fileName: "ggml-fake.bin", url: URL(string: "\(base)/ggml-fake.bin")!, bytes: 10, sha256: ""), englishOnly: true)
        let f = try ProcessorFixture(env: ["NOTETAKER_WHISPER_MODEL": "fake"])
        do {
            _ = try await f.processor(resolve: { _ in fake }).process(sessionDir: f.session, reporter: RecordingReporter())
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription.contains("speech model"))
        }
        #expect(FileManager.default.fileExists(atPath: f.session.appendingPathComponent("mic.wav").path))
        #expect(!FileManager.default.fileExists(atPath: f.session.appendingPathComponent("processed.json").path))
        let notes = (try? FileManager.default.contentsOfDirectory(atPath: f.settings.notesDir.path)) ?? []
        #expect(notes.isEmpty)
    }

    @Test func unknownSpeechModelFails() async throws {
        let f = try ProcessorFixture(env: ["NOTETAKER_WHISPER_MODEL": "nope"])
        do {
            _ = try await f.run()
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription.contains("nope"))
        }
        #expect(FileManager.default.fileExists(atPath: f.session.path))
    }

    // MARK: Organizing (0.5)

    static let summaryWithActions = "TITLE: Weekly sync\n## Summary\nWe agreed.\n\n## Action Items\n- [ ] Send the budget — You\n- [ ] Draft the req"

    @Test func newNoteGetsPropertiesAndAnnotatedActions() async throws {
        let f = try ProcessorFixture()
        f.summarizer.markdown = Self.summaryWithActions
        let organizer = FakeOrganizer()
        organizer.extraction.actions = [ActionDetail(index: 1, owner: "Sam Ortiz", due: "2026-12-19")]
        let reporter = RecordingReporter()
        let result = try await f.run(reporter, organizer: organizer)
        let note = try f.note(result)
        #expect(note.hasPrefix("---\ntitle: Weekly sync\ndate: 2026-12-17T14:00\nduration_min: 1\ntype: Team meeting\n"))
        #expect(note.contains("people:\n  - Alex Kim\n"))
        #expect(note.contains("tags:\n  - budget\n"))
        #expect(note.contains("summary: Agreed to trim.\n"))
        #expect(note.contains("status: review\nnotetaker: 1\n---\n# Weekly sync\n"))
        #expect(note.contains("- [ ] Send the budget — You\n"))
        #expect(note.contains("- [ ] Draft the req — Sam Ortiz · due 2026-12-19"))
        #expect(result.organized)
        #expect(reporter.statuses.suffix(3) == ["Summarizing…", "Organizing…", "Writing note…"])
        let input = try #require(organizer.inputs.first)
        #expect(input.actionLines == ["Send the budget", "Draft the req"])
        #expect(input.model == "m:1b")
        #expect(input.notes.hasPrefix("## Summary\nWe agreed."))
        #expect(!input.notes.contains("Hello everyone."))
    }

    @Test func bodyMatchesVersion04ApartFromProperties() async throws {
        let plain = try ProcessorFixture()
        plain.summarizer.markdown = Self.summaryWithActions
        let version04 = try plain.note(try await plain.run())
        let f = try ProcessorFixture()
        f.summarizer.markdown = Self.summaryWithActions
        let organized = try f.note(try await f.run(organizer: FakeOrganizer()))
        #expect(organized.hasPrefix("---\n"))
        #expect(Frontmatter.parse(organized).body == version04)
    }

    @Test func organizerFailureWritesPlainNote() async throws {
        let plain = try ProcessorFixture()
        let version04 = try plain.note(try await plain.run())
        let f = try ProcessorFixture()
        let organizer = FakeOrganizer()
        organizer.error = Boom()
        let reporter = RecordingReporter()
        let result = try await f.run(reporter, organizer: organizer)
        #expect(try f.note(result) == version04)
        #expect(!result.organized)
        #expect(reporter.statuses.contains("Organizing…"))
        #expect(f.logged.lines.contains("Couldn't organize the note: boom"))
    }

    @Test func noOrganizerLeavesNoteUnchanged() async throws {
        let f = try ProcessorFixture()
        let result = try await f.run()
        let note = try f.note(result)
        #expect(note.hasPrefix("# Weekly Sync\n"))
        #expect(NoteDocument(text: note, fileName: "n.md").block == .absent)
        #expect(!result.organized)
    }

    @Test func summaryFailureSkipsOrganizer() async throws {
        let f = try ProcessorFixture()
        f.summarizer.error = Boom()
        let organizer = FakeOrganizer()
        let result = try await f.run(organizer: organizer)
        #expect(organizer.inputs.isEmpty)
        #expect(!result.organized)
    }

    @Test func noAudioNoteIsNotOrganized() async throws {
        let silent = [Float](repeating: 0, count: 16_000)
        let f = try ProcessorFixture(mic: silent, system: silent)
        let organizer = FakeOrganizer()
        _ = try await f.run(organizer: organizer)
        #expect(organizer.inputs.isEmpty)
    }

    @Test func newNoteIsIndexed() async throws {
        let f = try ProcessorFixture()
        let result = try await f.run(organizer: FakeOrganizer())
        let notes = try NoteIndex(url: f.settings.indexFile).notes(.all)
        #expect(notes.map(\.path) == [result.notePath])
        #expect(notes.first?.type == "Team meeting")
    }

    @Test func organizerSeesKnownValues() async throws {
        let f = try ProcessorFixture()
        try FileManager.default.createDirectory(at: f.settings.notesDir, withIntermediateDirectories: true)
        try writeNote(organizedNote(title: "Earlier", date: daysBefore(7), tags: ["budget"]), "earlier.md", in: f.settings.notesDir)
        let organizer = FakeOrganizer()
        _ = try await f.run(organizer: organizer)
        #expect(organizer.inputs.first?.known.tags == [ValueCount("budget", 1)])
    }

    @Test func resultDecodesWithoutOrganized() throws {
        let result = try JSONDecoder().decode(NoteResult.self, from: Data(#"{"note_path":"/a","title":"t","warnings":[]}"#.utf8))
        #expect(!result.organized)
        #expect(result.notePath == "/a")
    }

    @Test func cliEmitsProtocol() throws {
        let f = try ProcessorFixture()
        var lines: [String] = []
        let code = CLI.run(["NoteTaker", "process", f.session.path], environment: f.home.environment,
                           out: { lines.append($0) }, makeProcessor: { _ in f.processor() })
        #expect(code == 0)
        #expect(lines.first == "STATUS Mixing audio…")
        #expect(lines.contains("PROGRESS 0.500"))
        let results = lines.filter { $0.hasPrefix("RESULT ") }
        #expect(results.count == 1)
        #expect(lines.last == results.first)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(results[0].dropFirst(7).utf8)) as? [String: Any])
        #expect((json["note_path"] as? String)?.hasSuffix("Weekly Sync.md") == true)
        #expect(json["title"] as? String == "Weekly Sync")
        #expect(json["transcription_seconds"] as? Double == 1.2)
    }

    @Test func cliErrorLine() throws {
        let f = try ProcessorFixture(mic: nil, system: nil)
        var lines: [String] = []
        let code = CLI.run(["NoteTaker", "process", f.session.path], environment: f.home.environment,
                           out: { lines.append($0) }, makeProcessor: { _ in f.processor() })
        #expect(code == 1)
        #expect(lines.last == "ERROR No audio was recorded in this session.")
    }

    @Test func cliPendingAndSet() throws {
        let f = try ProcessorFixture()
        let done = f.settings.recordingsDir.appendingPathComponent("2026-12-16_090000", isDirectory: true)
        try FileManager.default.createDirectory(at: done, withIntermediateDirectories: true)
        try AudioIO.writeWAV16k(sine(1), to: done.appendingPathComponent("mic.wav"))
        try Data("{}".utf8).write(to: done.appendingPathComponent("processed.json"))
        let empty = f.settings.recordingsDir.appendingPathComponent("2026-12-15_090000", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        var lines: [String] = []
        #expect(CLI.run(["NoteTaker", "pending"], environment: f.home.environment, out: { lines.append($0) }) == 0)
        #expect(lines.map { URL(fileURLWithPath: $0).lastPathComponent } == ["2026-12-17_140000"])

        lines = []
        #expect(CLI.run(["NoteTaker", "set", "language", "fr"], environment: f.home.environment, out: { lines.append($0) }) == 0)
        #expect(lines == ["OK language"])
        #expect(try Settings.load(environment: f.home.environment).language == "fr")
        lines = []
        #expect(CLI.run(["NoteTaker", "set", "bogus", "1"], environment: f.home.environment, out: { lines.append($0) }) == 1)
        #expect(lines.first?.hasPrefix("ERROR ") == true)
    }

    @Test func cliReindexAndSearch() throws {
        let f = try ProcessorFixture()
        try FileManager.default.createDirectory(at: f.settings.notesDir, withIntermediateDirectories: true)
        try writeNote(organizedNote(title: "Budget review", body: "## Summary\nNumbers.", transcript: "x"), "budget.md", in: f.settings.notesDir)
        try writeNote(organizedNote(title: "Weekly sync", body: "## Summary\nPlans.", transcript: "y"), "weekly.md", in: f.settings.notesDir)
        var lines: [String] = []
        #expect(CLI.run(["NoteTaker", "reindex"], environment: f.home.environment, out: { lines.append($0) }) == 0)
        #expect(lines == ["Indexed 2 notes (2 added, 0 updated, 0 removed)"])
        lines = []
        #expect(CLI.run(["NoteTaker", "search", "budget"], environment: f.home.environment, out: { lines.append($0) }) == 0)
        #expect(lines.count == 1)
        #expect(lines.first?.hasPrefix("Budget review\t") == true && lines.first?.hasSuffix("budget.md") == true)
        lines = []
        #expect(CLI.run(["NoteTaker", "search", "zebra"], environment: f.home.environment, out: { lines.append($0) }) == 0)
        #expect(lines == ["No matches"])
    }

    @Test func cliOrganizeAllUsesOrganizer() throws {
        let f = try ProcessorFixture()
        try FileManager.default.createDirectory(at: f.settings.notesDir, withIntermediateDirectories: true)
        let note = try writeNote(version04Note(), "one.md", in: f.settings.notesDir)
        let organizer = FakeOrganizer()
        var lines: [String] = []
        #expect(CLI.run(["NoteTaker", "organize", "--all"], environment: f.home.environment, out: { lines.append($0) },
                        makeOrganizer: { _ in organizer }) == 0)
        #expect(lines.count == 1)
        #expect(lines.first?.hasPrefix("Organized 1 of 1 notes; backup in ") == true)
        #expect(try String(contentsOf: note, encoding: .utf8).hasPrefix("---\n"))
    }

    @Test func cliUsageListsNewCommands() {
        var lines: [String] = []
        #expect(CLI.run(["NoteTaker", "nope"], environment: [:], out: { lines.append($0) }) == 64)
        for command in ["reindex", "search", "organize"] {
            #expect(lines.first?.contains(command) == true)
            #expect(CLI.handles(["NoteTaker", command]))
        }
    }

    @Test func handlesOnlyCommands() {
        #expect(CLI.handles(["NoteTaker", "process", "/x"]))
        #expect(CLI.handles(["NoteTaker", "pending"]))
        #expect(CLI.handles(["NoteTaker", "set", "a", "b"]))
        #expect(!CLI.handles(["NoteTaker"]))
        #expect(!CLI.handles(["NoteTaker", "-NSDocumentRevisionsDebugMode", "YES"]))
        #expect(!CLI.handles(["NoteTaker", "--selftest-menu"]))
    }
}

/// Network that refuses every request (for "download failed" paths).
func refusingConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RefusingURLProtocol.self]
    return configuration
}

final class RefusingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
