import Foundation
import Testing

/// A throwaway NoteTaker home folder, with an environment that points at it.
struct TempHome {
    let url: URL
    var environment: [String: String]

    init(_ extra: [String: String] = [:]) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notetaker-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        environment = ["NOTETAKER_HOME": url.path].merging(extra) { $1 }
    }

    var settingsFile: URL { url.appendingPathComponent("settings.toml") }

    func writeSettings(_ text: String) throws {
        try text.write(to: settingsFile, atomically: true, encoding: .utf8)
    }
}

@Suite struct SettingsTests {
    @Test func defaultsWithoutFile() throws {
        let home = try TempHome()
        let settings = try Settings.load(environment: home.environment)
        #expect(settings.ollamaURL == "http://localhost:11434")
        #expect(settings.ollamaModel == "")
        #expect(settings.numCtx == 32768)
        #expect(settings.chunkThreshold == 90000)
        #expect(settings.speakerThreshold == 0.5)
        #expect(settings.separateSpeakers)
        #expect(!settings.keepRecordings)
        #expect(settings.language == "en")
        #expect(settings.notesDir.path.hasSuffix("Documents/NoteTaker"))
        #expect(settings.recordingsDir == home.url.appendingPathComponent("recordings", isDirectory: true))
        #expect(settings.modelsDir == home.url.appendingPathComponent("models", isDirectory: true))
        #expect(settings.settingsFile == home.settingsFile)
        #expect(settings.whisperModel == ModelCatalog.defaultSpeechModelID)
        #expect(settings.envOverrides.isEmpty)
    }

    @Test func fileOverridesDefaults() throws {
        let home = try TempHome()
        try home.writeSettings("""
        # comment
        num_ctx = 8192
        ollama_url = "http://box:11434/"   # trailing slash is dropped
        keep_recordings = true
        speaker_threshold = 0.65
        notes_dir = "~/Notes Folder"
        """)
        let settings = try Settings.load(environment: home.environment)
        #expect(settings.numCtx == 8192)
        #expect(settings.ollamaURL == "http://box:11434")
        #expect(settings.keepRecordings)
        #expect(settings.speakerThreshold == 0.65)
        #expect(settings.notesDir.path == FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Notes Folder").path)
    }

    @Test func envBeatsFile() throws {
        let home = try TempHome(["NOTETAKER_NUM_CTX": "4096", "NOTETAKER_KEEP_RECORDINGS": "yes"])
        try home.writeSettings("num_ctx = 8192\n")
        let settings = try Settings.load(environment: home.environment)
        #expect(settings.numCtx == 4096)
        #expect(settings.keepRecordings)
        #expect(settings.envOverrides == ["keep_recordings", "num_ctx"])
    }

    @Test func unknownKeyFails() throws {
        let home = try TempHome()
        try home.writeSettings("colour = \"red\"\n")
        #expect(throws: SettingsError.unknownKeys(["colour"])) {
            try Settings.load(environment: home.environment)
        }
        #expect(SettingsError.unknownKeys(["colour"]).localizedDescription
            == "Unknown setting(s) in settings.toml: colour")
    }

    @Test func syntaxErrorNamesTheLine() throws {
        let home = try TempHome()
        try home.writeSettings("num_ctx = 1\nthis is not toml\n")
        #expect(throws: SettingsError.syntax(2, "this is not toml")) {
            try Settings.load(environment: home.environment)
        }
    }

    @Test func myNameDefaultsEmpty() throws {
        let home = try TempHome()
        #expect(try Settings.load(environment: home.environment).myName == "")
        try "my_name = \"Jordan Lee\"\n".write(to: home.settingsFile, atomically: true, encoding: .utf8)
        #expect(try Settings.load(environment: home.environment).myName == "Jordan Lee")
        try Settings.write("my_name", "Sam Ortiz", environment: home.environment)
        #expect(try Settings.load(environment: home.environment).myName == "Sam Ortiz")
    }

    @Test func mapsLegacyWhisperNames() throws {
        let home = try TempHome()
        try home.writeSettings("whisper_model = \"medium.en\"\n")
        #expect(try Settings.load(environment: home.environment).whisperModel == "medium.en-q5_0")
        try home.writeSettings("whisper_model = \"turbo\"\n")
        #expect(try Settings.load(environment: home.environment).whisperModel == "large-v3-turbo-q5_0")
    }

    @Test func writePreservesComments() throws {
        let home = try TempHome()
        let original = """
        # NoteTaker settings
        ollama_url = "http://localhost:11434"   # keep this comment

        # Transcription
        whisper_model = "small.en-q5_1"
        """
        try home.writeSettings(original + "\n")
        try Settings.write("ollama_model", "m", environment: home.environment)
        let text = try String(contentsOf: home.settingsFile, encoding: .utf8)
        #expect(text == original + "\nollama_model = \"m\"\n")

        try Settings.write("whisper_model", "base.en", environment: home.environment)
        let updated = try String(contentsOf: home.settingsFile, encoding: .utf8)
        #expect(updated.contains("ollama_url = \"http://localhost:11434\"   # keep this comment"))
        #expect(updated.contains("whisper_model = \"base.en\"\n"))
        #expect(!updated.contains("small.en-q5_1"))
    }

    @Test func writeCreatesTheFile() throws {
        let home = try TempHome()
        try Settings.write("num_ctx", "16384", environment: home.environment)
        #expect(try String(contentsOf: home.settingsFile, encoding: .utf8) == "num_ctx = 16384\n")
    }

    @Test func writeRejectsUnknownKey() throws {
        let home = try TempHome()
        #expect(throws: SettingsError.unknownKeys(["colour"])) {
            try Settings.write("colour", "red", environment: home.environment)
        }
    }

    @Test func writeCoercesTypes() throws {
        let home = try TempHome()
        try Settings.write("keep_recordings", "yes", environment: home.environment)
        try Settings.write("speaker_threshold", "0.6", environment: home.environment)
        try Settings.write("ollama_model", "say \"hi\"", environment: home.environment)
        let text = try String(contentsOf: home.settingsFile, encoding: .utf8)
        #expect(text.contains("keep_recordings = true\n"))
        #expect(text.contains("speaker_threshold = 0.6\n"))
        #expect(text.contains("ollama_model = \"say \\\"hi\\\"\"\n"))
        #expect(try Settings.load(environment: home.environment).ollamaModel == "say \"hi\"")
        #expect(throws: SettingsError.invalidValue("num_ctx", "abc")) {
            try Settings.write("num_ctx", "abc", environment: home.environment)
        }
    }

    @Test func speakerMergeSetting() throws {
        #expect(try Settings.load(environment: TempHome().environment).speakerMerge == 0.65)
        #expect(try Settings.load(environment: TempHome(["NOTETAKER_SPEAKER_MERGE": "0.7"]).environment).speakerMerge == 0.7)
    }
}
