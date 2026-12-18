import Foundation
import Testing

@Suite(.enabled(if: Fixtures.tinyModel != nil, "needs ggml-tiny.en.bin"))
struct WhisperTests {
    let transcriber: WhisperTranscriber

    init() throws {
        transcriber = try WhisperTranscriber(modelURL: Fixtures.tinyModel!)
    }

    @Test func transcribesSpokenSentence() throws {
        let samples = try Fixtures.speech("The launch moves to March tenth.", voice: "Samantha")
        let result = try transcriber.transcribe(samples, language: "en", wordTimestamps: true) { _ in }
        let text = result.segments.map(\.text).joined(separator: " ").lowercased()
        #expect(text.contains("launch"))
        #expect(text.contains("march"))
        let words = result.segments.flatMap(\.words)
        #expect(words.count >= 5)
        #expect(words.allSatisfy { $0.start <= $0.end })
        #expect(words.map(\.start) == words.map(\.start).sorted())
        #expect(words.first?.text.hasPrefix(" ") == true)   // leading space kept, like Whisper's own words
        #expect(words.map(\.text).joined().lowercased().contains("launch"))
        #expect(result.seconds > 0)
    }

    @Test func noWordsWithoutWordTimestamps() throws {
        let samples = try Fixtures.speech("Hello there.", voice: "Daniel")
        let result = try transcriber.transcribe(samples, language: "en", wordTimestamps: false) { _ in }
        #expect(!result.segments.isEmpty)
        #expect(result.segments.allSatisfy { $0.words.isEmpty })
    }

    @Test func reportsProgressToOne() throws {
        let samples = try Fixtures.speech("Progress should reach the end.", voice: "Samantha")
        var progress: [Double] = []
        _ = try transcriber.transcribe(samples, language: "en", wordTimestamps: false) { progress.append($0) }
        #expect(progress.last == 1.0)
        #expect(progress == progress.sorted())
    }

    @Test func skipsSilence() throws {
        let result = try transcriber.transcribe(Fixtures.silence(5), language: "en", wordTimestamps: true) { _ in }
        #expect(result.segments.allSatisfy { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty })
        #expect(result.segments.flatMap(\.words).count <= 2)
    }

    @Test func autoLanguageOnEnglishOnlyModel() throws {
        let samples = try Fixtures.speech("This model only knows English.", voice: "Daniel")
        let result = try transcriber.transcribe(samples, language: "auto", wordTimestamps: false) { _ in }
        #expect(result.segments.map(\.text).joined().lowercased().contains("english"))
    }
}

@Suite struct WhisperLoadTests {
    @Test func badModelThrows() throws {
        let url = tempFile("broken.bin")
        try Data("not a model".utf8).write(to: url)
        #expect(throws: (any Error).self) { try WhisperTranscriber(modelURL: url) }
    }
}
