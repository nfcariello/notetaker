import Foundation

/// Test audio and models. Speech comes from macOS's own `say` voices, so no
/// recordings of real people are needed.
enum Fixtures {
    struct SayFailed: Error {}

    /// `text` spoken by a macOS voice, as 16 kHz mono samples.
    static func speech(_ text: String, voice: String) throws -> [Float] {
        let url = tempFile("say.aiff")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", voice, "-o", url.path, text]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SayFailed() }
        return try AudioIO.loadMono16k(url)
    }

    static func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * Double(AudioIO.sampleRate)))
    }

    /// A model file from $NOTETAKER_TEST_MODELS, else the app's models folder, if present.
    static func model(_ fileName: String) -> URL? {
        var folders: [URL] = []
        if let dir = ProcessInfo.processInfo.environment["NOTETAKER_TEST_MODELS"] {
            folders.append(URL(fileURLWithPath: dir, isDirectory: true))
        }
        folders.append(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NoteTaker/models", isDirectory: true))
        return folders.map { $0.appendingPathComponent(fileName) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var tinyModel: URL? { model("ggml-tiny.en.bin") }
}
