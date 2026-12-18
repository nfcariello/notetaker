import Foundation
import Testing

/// An envelope (one value per 50 ms frame) built from (seconds, level) stretches.
func envelope(_ parts: [(Double, Float)]) -> [Float] {
    parts.flatMap { seconds, level in [Float](repeating: level, count: Int(seconds * 20)) }
}

func segment(_ words: [(String, Double, Double)]) -> Segment {
    Segment(start: words.first!.1, end: words.last!.2, text: words.map(\.0).joined(),
            words: words.map { Word(start: $0.1, end: $0.2, text: $0.0) })
}

@Suite struct AttributionTests {
    @Test func louderMicIsYou() {
        let a = SpeakerAttribution(micEnvelope: envelope([(5, 1.0)]), systemEnvelope: envelope([(5, 0.1)]), turns: nil)
        #expect(a.who(0, 1) == "You")
    }

    @Test func louderSystemIsThem() {
        let a = SpeakerAttribution(micEnvelope: envelope([(5, 0.1)]), systemEnvelope: envelope([(5, 1.0)]), turns: nil)
        #expect(a.who(0, 1) == "Them")
    }

    @Test func turnsNumberSpeakersInOrder() {
        let turns = [SpeakerTurn(start: 0, end: 2, speaker: 7), SpeakerTurn(start: 2, end: 4, speaker: 3)]
        let a = SpeakerAttribution(micEnvelope: envelope([(4, 0)]), systemEnvelope: envelope([(4, 1)]), turns: turns)
        #expect(a.who(0, 2) == "Speaker 1")
        #expect(a.who(2, 4) == "Speaker 2")
        #expect(a.who(0.2, 1.5) == "Speaker 1")
    }

    @Test func nearestTurnWithinOneSecond() {
        let turns = [SpeakerTurn(start: 0, end: 2, speaker: 1), SpeakerTurn(start: 5, end: 6, speaker: 2)]
        let a = SpeakerAttribution(micEnvelope: nil, systemEnvelope: nil, turns: turns)
        #expect(a.who(2.5, 3.0) == "Speaker 1")   // 0.5 s after the first turn
        #expect(a.who(3.2, 3.5) == "Them")        // more than 1 s from any turn
    }

    @Test func singleSpeakerTurnsIgnored() {
        let turns = [SpeakerTurn(start: 0, end: 2, speaker: 0), SpeakerTurn(start: 2, end: 4, speaker: 0)]
        let a = SpeakerAttribution(micEnvelope: envelope([(4, 0)]), systemEnvelope: envelope([(4, 1)]), turns: turns)
        #expect(a.who(0, 2) == "Them")
    }

    @Test func splitsSegmentAtSpeakerChange() {
        let a = SpeakerAttribution(micEnvelope: envelope([(3, 1.0), (3, 0.1)]),
                                   systemEnvelope: envelope([(3, 0.1), (3, 1.0)]), turns: nil)
        let seg = segment([(" One", 0, 1), (" two", 1, 2), (" three.", 2, 3),
                           (" Four", 3, 4), (" five", 4, 5), (" six.", 5, 6)])
        #expect(a.lines([seg]) == [
            TranscriptLine(start: 0, speaker: "You", text: "One two three."),
            TranscriptLine(start: 3, speaker: "Them", text: "Four five six."),
        ])
    }

    @Test func foldsShortBlips() {
        let a = SpeakerAttribution(micEnvelope: envelope([(3, 1.0), (1, 0.1), (3, 1.0)]),
                                   systemEnvelope: envelope([(3, 0.1), (1, 1.0), (3, 0.1)]), turns: nil)
        let seg = segment([(" a", 0, 1), (" b", 1, 2), (" c", 2, 3), (" d", 3, 4),
                           (" e", 4, 5), (" f", 5, 6), (" g", 6, 7)])
        #expect(a.lines([seg]) == [TranscriptLine(start: 0, speaker: "You", text: "a b c d e f g")])
    }

    @Test func leadingBlipJoinsTheNextRun() {
        let a = SpeakerAttribution(micEnvelope: envelope([(1, 1.0), (4, 0.1)]),
                                   systemEnvelope: envelope([(1, 0.1), (4, 1.0)]), turns: nil)
        let seg = segment([(" Hi", 0, 1), (" there", 1, 2), (" all", 2, 3), (" good", 3, 4)])
        #expect(a.lines([seg]) == [TranscriptLine(start: 0, speaker: "Them", text: "Hi there all good")])
    }

    /// whisper.cpp can give a word a span that falls in the silence around it ("I" at
    /// 62.80–62.80 s when the speech starts at 62.91 s). With no sound on either track
    /// there's no evidence, so the word goes with the next word that has some: here
    /// your reply right after someone on the call. (Seen in the parity call.)
    @Test func silentWordsTakeTheNextSpokenWordsSpeaker() {
        let a = SpeakerAttribution(micEnvelope: envelope([(3.3, 0), (1.3, 1.0), (0.3, 0), (1.1, 1.0)]),
                                   systemEnvelope: envelope([(3, 1.0), (3, 0)]), turns: nil)
        let call = segment([(" One", 0, 1), (" two", 1, 2), (" three.", 2, 3)])
        let reply = segment([(" I", 3.05, 3.05), (" can", 3.1, 3.15), (" take", 3.3, 4), (" that.", 4, 4.6),
                             (" I'll", 4.65, 4.85), (" have", 4.9, 5.5), (" a", 5.5, 5.6), (" plan.", 5.6, 6)])
        #expect(a.lines([call, reply]) == [
            TranscriptLine(start: 0, speaker: "Them", text: "One two three."),
            TranscriptLine(start: 3.05, speaker: "You", text: "I can take that. I'll have a plan."),
        ])
    }

    @Test func trailingSilentWordsKeepThePreviousSpeaker() {
        let a = SpeakerAttribution(micEnvelope: envelope([(2, 1.0), (1.5, 0)]),
                                   systemEnvelope: envelope([(3.5, 0)]), turns: nil)
        let seg = segment([(" We", 0, 0.5), (" should", 0.5, 1), (" go", 1, 2),
                           (" right", 2.1, 2.2), (" now", 2.3, 2.4), (" then.", 2.5, 2.6)])
        #expect(a.lines([seg]) == [TranscriptLine(start: 0, speaker: "You", text: "We should go right now then.")])
    }

    @Test func segmentWithoutWordsUsesWholeSpan() {
        let a = SpeakerAttribution(micEnvelope: envelope([(5, 1.0)]), systemEnvelope: envelope([(5, 0.1)]), turns: nil)
        let seg = Segment(start: 1, end: 2, text: "Hello.", words: [])
        #expect(a.lines([seg]) == [TranscriptLine(start: 1, speaker: "You", text: "Hello.")])
    }

    @Test func noAttributionKeepsSegments() {
        let a = SpeakerAttribution(micEnvelope: nil, systemEnvelope: nil, turns: nil)
        #expect(!a.useful)
        let seg = segment([(" Hello", 0, 1), (" there.", 1, 2)])
        #expect(a.lines([seg]) == [TranscriptLine(start: 0, speaker: nil, text: " Hello there.")])
    }

    @Test func envelopeNormalizesByP95() throws {
        var samples = [Float](repeating: 0, count: 800 * 100)
        for frame in 0..<100 { for i in 0..<800 { samples[frame * 800 + i] = frame < 50 ? 0.5 : 0.25 } }
        let env = try #require(SpeakerAttribution.envelope(samples))
        #expect(env.count == 100)
        #expect(abs(env[0] - 1.0) < 1e-5)      // p95 of active frames is 0.5
        #expect(abs(env[99] - 0.5) < 1e-5)
        #expect(SpeakerAttribution.envelope([Float](repeating: 0, count: 8000)) == nil)
    }

    @Test func forSessionNeedsBothTracks() {
        let speech = [Float](repeating: 0.3, count: 16_000)
        #expect(SpeakerAttribution.forSession(mic: speech, system: nil, turns: nil).useful == false)
        #expect(SpeakerAttribution.forSession(mic: speech, system: speech, turns: nil).useful)
    }

    @Test func formatsStamps() {
        #expect(TranscriptFormat.stamp(65) == "01:05")
        #expect(TranscriptFormat.stamp(65.9) == "01:05")
        #expect(TranscriptFormat.stamp(3725) == "1:02:05")
        #expect(TranscriptFormat.text([
            TranscriptLine(start: 65, speaker: "You", text: "hi"),
            TranscriptLine(start: 70, speaker: nil, text: "plain"),
        ]) == "[01:05] You: hi\n[01:10] plain")
    }
}
