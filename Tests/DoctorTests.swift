import Foundation
import Testing

/// A fake Ollama setup on this Mac.
final class FakeOllamaEnvironment {
    var installed = false
    private(set) var started = 0
    var environment: OllamaEnvironment {
        OllamaEnvironment(appInstalled: { self.installed }, start: { self.started += 1 })
    }
}

struct DoctorFixture {
    let home: TempHome
    let settings: Settings
    let store: ModelStore
    let ollama = FakeOllamaEnvironment()
    let speech: SpeechModel
    let legacyCache: URL

    init(env: [String: String] = [:], server: String? = nil, tags: String = #"{"models":[{"name":"chat:4b","modified_at":"2026-06-01T00:00:00Z"}]}"#,
         serverUp: Bool = true, speechInstalled: Bool = true) throws {
        let base = server ?? StubURLProtocol.host { request, _ in
            guard serverUp else { return StubURLProtocol.Response(error: URLError(.cannotConnectToHost)) }
            switch request.url?.path {
            case "/api/version": return .json(#"{"version":"0.13.4"}"#)
            case "/api/tags": return .json(tags)
            default: return StubURLProtocol.Response(status: 404)
            }
        }
        var home = try TempHome(["NOTETAKER_OLLAMA_URL": base, "NOTETAKER_WHISPER_MODEL": "tiny-test"])
        home.environment["NOTETAKER_NOTES_DIR"] = home.url.appendingPathComponent("Notes").path
        home.environment.merge(env) { $1 }
        self.home = home
        settings = try Settings.load(environment: home.environment)
        store = ModelStore(directory: settings.modelsDir, configuration: StubURLProtocol.configuration())
        speech = SpeechModel(id: "tiny-test", label: "Tiny (fastest)", file: ModelFile(
            fileName: "ggml-tiny-test.bin", url: URL(string: "\(base)/m.bin")!, bytes: 1_000_000, sha256: ""),
            englishOnly: true)
        legacyCache = home.url.appendingPathComponent("legacy-cache", isDirectory: true)
        if speechInstalled { try sparse(speech.file) }
    }

    func sparse(_ file: ModelFile) throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let url = store.location(of: file)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(file.bytes))
        try handle.close()
    }

    func run(memory: UInt64 = 48 << 30) async -> SetupReport {
        let speech = self.speech
        return await Doctor.run(settings: settings, store: store,
                                client: OllamaClient(baseURL: settings.ollamaURL, session: StubURLProtocol.session()),
                                environment: ollama.environment, memoryBytes: memory,
                                speechModel: { $0 == speech.id ? speech : ModelCatalog.speechModel(id: $0) },
                                legacyWhisperCache: legacyCache)
    }
}

extension SetupReport {
    func check(_ id: String) -> SetupCheck { checks.first { $0.id == id }! }
}

@Suite struct DoctorTests {
    @Test func allReady() async throws {
        let f = try DoctorFixture()
        try f.sparse(ModelCatalog.speakerSegmentation)
        try f.sparse(ModelCatalog.speakerEmbedding)
        let report = await f.run()
        #expect(report.checks.map(\.id) == ["engines", "speech-model", "speaker-models", "ollama", "chat-model", "notes-folder"])
        #expect(!report.blocking)
        #expect(report.problems.isEmpty)
        #expect(report.checks.allSatisfy { $0.state == .ready || $0.state == .degraded })
        #expect(report.check("ollama").detail == "Ollama 0.13.4 at \(f.settings.ollamaURL)")
        #expect(report.check("chat-model").detail == "Using chat:4b")
        #expect(report.check("engines").detail.contains("whisper.cpp b5907 · sherpa-onnx 2.0.4"))
        #expect(report.chatModel == "chat:4b")
        #expect(report.ollamaModels == ["chat:4b"])
    }

    @Test func missingSpeechModelBlocks() async throws {
        let f = try DoctorFixture(speechInstalled: false)
        let report = await f.run()
        let check = report.check("speech-model")
        #expect(check.state == .missing)
        #expect(check.required)
        #expect(check.fixes == [.downloadSpeechModel("tiny-test")])
        #expect(check.detail == "The Tiny speech model (1 MB) isn't downloaded yet")
        #expect(report.blocking)
        #expect(report.problems == [check.detail])
    }

    @Test func legacyCacheIsExplained() async throws {
        let f = try DoctorFixture(speechInstalled: false)
        try FileManager.default.createDirectory(at: f.legacyCache, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: f.legacyCache.appendingPathComponent("turbo.pt"))
        let report = await f.run()
        #expect(report.check("speech-model").detail.hasSuffix("Models downloaded by NoteTaker 0.3 can't be reused by the new engine."))
    }

    @Test func unknownSpeechModel() async throws {
        let f = try DoctorFixture(env: ["NOTETAKER_WHISPER_MODEL": "bogus"])
        let check = await f.run().check("speech-model")
        #expect(check.state == .missing)
        #expect(check.detail == "Unknown speech model 'bogus'")
        #expect(check.fixes == [.downloadSpeechModel(ModelCatalog.defaultSpeechModelID)])
    }

    @Test func speakerModelsStates() async throws {
        let f = try DoctorFixture()
        let pending = await f.run().check("speaker-models")
        #expect(pending.state == .degraded)
        #expect(pending.detail == "Downloads on first use (33 MB)")
        #expect(pending.fixes == [.downloadSpeakerModels])
        #expect(!pending.required)
        let off = try DoctorFixture(env: ["NOTETAKER_SEPARATE_SPEAKERS": "false"])
        #expect(await off.run().check("speaker-models").state == .off)
    }

    @Test func localNotInstalledOffersGetOllama() async throws {
        let f = try DoctorFixture(server: "http://localhost:1", serverUp: false)
        let report = await f.run()
        let check = report.check("ollama")
        #expect(check.state == .missing)
        #expect(check.detail == "Ollama isn't installed. NoteTaker uses it to write summaries.")
        #expect(check.fixes == [.getOllama, .changeServer])
        let chat = report.check("chat-model")
        #expect(chat.state == .missing)
        #expect(chat.detail == "Needs Ollama first")
        #expect(chat.fixes.isEmpty)
        #expect(report.blocking)
        #expect(report.ollamaModels == nil)
    }

    @Test func localInstalledNotRunningOffersStart() async throws {
        let f = try DoctorFixture(server: "http://127.0.0.1:1", serverUp: false)
        f.ollama.installed = true
        let check = await f.run().check("ollama")
        #expect(check.detail == "Ollama is installed but not running")
        #expect(check.fixes == [.startOllama, .changeServer])
    }

    @Test func remoteUnreachableOffersChangeServerOnly() async throws {
        let f = try DoctorFixture(server: "http://studio.local:11434", serverUp: false)
        f.ollama.installed = true
        let check = await f.run().check("ollama")
        #expect(check.detail == "Can't reach the Ollama server at http://studio.local:11434")
        #expect(check.fixes == [.changeServer])
    }

    @Test func isLocal() {
        #expect(OllamaEnvironment.isLocal("http://localhost:11434"))
        #expect(OllamaEnvironment.isLocal("http://127.0.0.1:11434"))
        #expect(OllamaEnvironment.isLocal("http://[::1]:11434"))
        #expect(!OllamaEnvironment.isLocal("http://studio.local:11434"))
        #expect(!OllamaEnvironment.isLocal("http://10.0.0.5:11434"))
    }

    @Test func emptyServerRecommendsByMemory() async throws {
        let f = try DoctorFixture(tags: #"{"models":[{"name":"nomic-embed-text:latest","modified_at":"x"}]}"#)
        let check = await f.run(memory: 16 << 30).check("chat-model")
        #expect(check.state == .missing)
        #expect(check.fixes == [.pullChatModel("qwen3.5:9b"), .chooseChatModel])
    }

    @Test func configuredModelMissing() async throws {
        let f = try DoctorFixture(env: ["NOTETAKER_OLLAMA_MODEL": "gone:7b"])
        let check = await f.run().check("chat-model")
        #expect(check.state == .missing)
        #expect(check.detail == "The model 'gone:7b' isn't installed on \(f.settings.ollamaURL)")
        #expect(check.fixes == [.chooseChatModel, .pullChatModel("gone:7b")])
    }

    @Test func configuredModelMatchesLatestTag() async throws {
        let f = try DoctorFixture(env: ["NOTETAKER_OLLAMA_MODEL": "chat"],
                                  tags: #"{"models":[{"name":"chat:latest","modified_at":"x"}]}"#)
        let check = await f.run().check("chat-model")
        #expect(check.state == .ready)
        #expect(check.detail == "Using chat")
    }

    @Test func unwritableNotesFolder() async throws {
        let f = try DoctorFixture(env: ["NOTETAKER_NOTES_DIR": "/System/NoteTakerProbe"])
        let report = await f.run()
        #expect(report.check("notes-folder").state == .missing)
        #expect(report.blocking)
    }

    @Test func doctorFlagsBrokenIndex() async throws {
        let f = try DoctorFixture()
        try FileManager.default.createDirectory(at: f.settings.indexFile, withIntermediateDirectories: true)
        let report = await f.run()
        #expect(report.check("notes-folder").state == .degraded)
        #expect(report.check("notes-folder").fixes == [.rebuildIndex])
        #expect(!report.blocking)
    }

    @Test func installRebuildsIndex() async throws {
        let f = try DoctorFixture()
        try FileManager.default.createDirectory(at: f.settings.notesDir, withIntermediateDirectories: true)
        try writeNote(organizedNote(title: "One"), "one.md", in: f.settings.notesDir)
        try FileManager.default.createDirectory(at: f.settings.indexFile, withIntermediateDirectories: true)
        let broken = await f.run()
        var log: [String] = []
        try await Doctor.install(broken, settings: f.settings, store: f.store,
                                 client: OllamaClient(baseURL: f.settings.ollamaURL, session: StubURLProtocol.session())) { log.append($0) }
        let fixed = await f.run()
        #expect(fixed.check("notes-folder").state == .ready)
        #expect(fixed.check("notes-folder").detail.hasSuffix(" · 1 notes indexed"))
        #expect(log.contains("Rebuilt the search index: 1 notes"))
    }

    @Test func textFormat() async throws {
        let f = try DoctorFixture(server: "http://localhost:1", serverUp: false, speechInstalled: false)
        let text = Doctor.text(await f.run())
        let rows = text.split(separator: "\n").map(String.init)
        let marks = rows.filter { !$0.hasPrefix(" ") }.compactMap(\.first)
        #expect(marks.allSatisfy { "✓⚠✗–".contains($0) })
        #expect(text.contains("✗ Speech model: The Tiny speech model (1 MB) isn't downloaded yet\n   fix: "))
        #expect(text.contains("✗ Ollama: Ollama isn't installed."))
        #expect(text.contains("https://ollama.com/download"))
    }

    @Test func jsonRoundTrips() async throws {
        let f = try DoctorFixture(speechInstalled: false)
        let report = await f.run()
        let decoded = try JSONDecoder().decode(SetupReport.self, from: JSONEncoder().encode(report))
        #expect(decoded == report)
    }

    @Test func installDownloadsMissingModels() async throws {
        let payload = Data(repeating: 7, count: 50_000)
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(chunks: [payload]) }
        let f = try DoctorFixture(speechInstalled: false)
        let speech = SpeechModel(id: "tiny-test", label: "Tiny", file: ModelFile(
            fileName: "ggml-tiny-test.bin", url: URL(string: "\(base)/m.bin")!, bytes: 50_000, sha256: sha256Hex(payload)),
            englishOnly: true)
        let report = SetupReport(checks: [SetupCheck(id: "speech-model", title: "Speech model", neededFor: "Transcription",
                                                     state: .missing, detail: "", fixes: [.downloadSpeechModel("tiny-test")],
                                                     required: true)],
                                 ollamaModels: nil, chatModel: nil, blocking: true, problems: [""])
        var log: [String] = []
        try await Doctor.install(report, settings: f.settings, store: f.store,
                                 client: OllamaClient(baseURL: f.settings.ollamaURL, session: StubURLProtocol.session()),
                                 speechModel: { $0 == "tiny-test" ? speech : nil }) { log.append($0) }
        #expect(f.store.isInstalled(speech.file))
        #expect(log.contains { $0.contains("Tiny") })
    }

    @Test func installPullsRecommendedOnlyWhenServerEmpty() async throws {
        var pulled: [String] = []
        let base = StubURLProtocol.host { request, body in
            if request.url?.path == "/api/pull" {
                pulled.append(jsonObject(body)["model"] as? String ?? "")
                return .json(#"{"status":"success"}"# + "\n")
            }
            return StubURLProtocol.Response(status: 404)
        }
        let f = try DoctorFixture(server: base)
        let client = OllamaClient(baseURL: base, session: StubURLProtocol.session())
        func report(_ models: [String], fixes: [SetupFix]) -> SetupReport {
            SetupReport(checks: [SetupCheck(id: "chat-model", title: "Summary model", neededFor: "Summaries",
                                            state: .missing, detail: "", fixes: fixes, required: true)],
                        ollamaModels: models, chatModel: nil, blocking: true, problems: [""])
        }
        try await Doctor.install(report([], fixes: [.pullChatModel("qwen3.5:9b"), .chooseChatModel]),
                                 settings: f.settings, store: f.store, client: client) { _ in }
        try await Doctor.install(report(["other:1b"], fixes: [.chooseChatModel, .pullChatModel("gone:7b")]),
                                 settings: f.settings, store: f.store, client: client) { _ in }
        #expect(pulled == ["qwen3.5:9b"])
    }

    @Test func cliDoctorExitCodes() throws {
        let f = try DoctorFixture(server: "http://localhost:1", serverUp: false)
        var lines: [String] = []
        let code = CLI.run(["NoteTaker", "doctor"], environment: f.home.environment, out: { lines.append($0) })
        #expect(code == 1)
        #expect(lines.joined(separator: "\n").contains("✗ Ollama"))
        lines = []
        _ = CLI.run(["NoteTaker", "doctor", "--json"], environment: f.home.environment, out: { lines.append($0) })
        let report = try JSONDecoder().decode(SetupReport.self, from: Data(lines.joined(separator: "\n").utf8))
        #expect(report.blocking)
        #expect(CLI.handles(["NoteTaker", "doctor"]))
    }
}
