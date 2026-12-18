import Foundation
import Testing

extension Fixtures {
    static var speakerModels: (segmentation: URL, embedding: URL)? {
        guard let segmentation = model("pyannote-segmentation-3.0.onnx"),
              let embedding = model("wespeaker-voxceleb-resnet34-LM.onnx") else { return nil }
        return (segmentation, embedding)
    }
}

@Suite(.enabled(if: Fixtures.speakerModels != nil, "needs the speaker models"))
struct DiarizerTests {
    let diarizer = SherpaDiarizer(segmentationModel: Fixtures.speakerModels!.segmentation,
                                  embeddingModel: Fixtures.speakerModels!.embedding)

    /// The speaker of the turn that overlaps `time` most closely.
    func speaker(at time: Double, in turns: [SpeakerTurn]) -> Int? {
        if let inside = turns.first(where: { $0.start <= time && time <= $0.end }) { return inside.speaker }
        func distance(_ turn: SpeakerTurn) -> Double { abs((turn.start + turn.end) / 2 - time) }
        return turns.min { distance($0) < distance($1) }?.speaker
    }

    @Test func separatesTwoVoices() throws {
        let first = try Fixtures.speech("Good morning everyone, let's look at the launch plan for next month.", voice: "Samantha")
        let second = try Fixtures.speech("Thanks. The engineering work is nearly finished and testing starts on Monday.", voice: "Daniel")
        let third = try Fixtures.speech("Great, then we can keep the date and tell the marketing team today.", voice: "Samantha")
        let gap = Fixtures.silence(1)
        var audio: [Float] = first
        audio += gap; audio += second; audio += gap; audio += third
        let rate = Double(AudioIO.sampleRate)
        let firstMid = Double(first.count) / 2 / rate
        let secondMid = Double(first.count + gap.count + second.count / 2) / rate

        let progress = ProgressLog()
        let turns = try diarizer.diarize(audio, threshold: 0.5) { progress.add($0) }
        #expect(Set(turns.map(\.speaker)).count >= 2)
        #expect(turns.map(\.start) == turns.map(\.start).sorted())
        let a = try #require(speaker(at: firstMid, in: turns))
        let b = try #require(speaker(at: secondMid, in: turns))
        #expect(a != b)
        #expect(progress.values.last.map { $0 <= 1.0 } ?? true)
    }

    @Test func oneVoiceIsOneSpeaker() throws {
        let part1: [Float] = try Fixtures.speech("This is one person talking about the budget for a while.", voice: "Samantha")
        let part2: [Float] = try Fixtures.speech("And then the same person keeps going with a second point.", voice: "Samantha")
        let audio: [Float] = part1 + Fixtures.silence(1) + part2
        let turns = try diarizer.diarize(audio, threshold: 0.5) { _ in }
        #expect(Set(turns.map(\.speaker)).count <= 1)
    }
}

@Suite struct DiarizerLoadTests {
    @Test func missingModelsThrow() throws {
        let diarizer = SherpaDiarizer(segmentationModel: URL(fileURLWithPath: "/nonexistent/a.onnx"),
                                      embeddingModel: URL(fileURLWithPath: "/nonexistent/b.onnx"))
        #expect(throws: DiarizerError.couldNotStart) { try diarizer.diarize(Fixtures.silence(1), threshold: 0.5) { _ in } }
    }
}
