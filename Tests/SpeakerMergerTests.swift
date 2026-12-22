import Foundation
import Testing

/// Voiceprints for the merge tests: unit vectors with chosen similarities.
private enum Voice {
    static let a: [Float] = [1, 0, 0, 0]
    static let b: [Float] = [0, 1, 0, 0]
    static let c: [Float] = [0, 0, 1, 0]
    static let d: [Float] = [0, 0, 0, 1]
    /// `base` turned slightly toward `toward` (similarity to base ≈ 0.95).
    static func near(_ base: [Float], _ toward: [Float]) -> [Float] { mix(base, toward, 0.3) }
    static func mix(_ x: [Float], _ y: [Float], _ amount: Float) -> [Float] {
        let v = zip(x, y).map { $0 * (1 - amount) + $1 * amount }
        let n = sqrt(v.map { $0 * $0 }.reduce(0, +))
        return v.map { $0 / n }
    }
}

private func turns(_ spec: [(speaker: Int, seconds: Double, voice: [Float]?)]) -> ([SpeakerTurn], [[Float]?]) {
    var t = 0.0, out: [SpeakerTurn] = [], prints: [[Float]?] = []
    for item in spec {
        out.append(SpeakerTurn(start: t, end: t + item.seconds, speaker: item.speaker))
        prints.append(item.voice)
        t += item.seconds + 0.5
    }
    return (out, prints)
}

private func groups(_ merged: [SpeakerTurn]) -> [[Int]] {  // turn indices per final speaker, in order
    var order: [Int] = [], members: [Int: [Int]] = [:]
    for (i, turn) in merged.enumerated() {
        if members[turn.speaker] == nil { order.append(turn.speaker) }
        members[turn.speaker, default: []].append(i)
    }
    return order.map { members[$0]! }
}

@Suite struct SpeakerMergerTests {
    @Test func fragmentsOfOneVoiceMerge() {
        let (t, p) = turns([(0, 30, Voice.a), (1, 30, Voice.near(Voice.a, Voice.c)), (2, 30, Voice.b),
                            (3, 30, Voice.near(Voice.a, Voice.d)), (2, 30, Voice.b)])
        #expect(groups(SpeakerMerger.merge(t, voiceprints: p, threshold: 0.65)) == [[0, 1, 3], [2, 4]])
    }

    @Test func distinctVoicesStaySeparate() {
        let (t, p) = turns([(0, 30, Voice.a), (1, 30, Voice.mix(Voice.b, Voice.a, 0.2)),
                            (2, 30, Voice.mix(Voice.c, Voice.a, 0.2)), (3, 30, Voice.mix(Voice.d, Voice.a, 0.2))])
        #expect(groups(SpeakerMerger.merge(t, voiceprints: p, threshold: 0.65)).count == 4)
    }

    @Test func smallGroupFoldsIntoClosestVoice() {
        // C is under the fold limit (20 s in a long call) and closer to B than to A.
        let (t, p) = turns([(0, 200, Voice.a), (1, 200, Voice.b), (0, 200, Voice.a), (1, 200, Voice.b),
                            (2, 10, Voice.mix(Voice.b, Voice.c, 0.6))])
        let merged = SpeakerMerger.merge(t, voiceprints: p, threshold: 0.65)
        #expect(groups(merged) == [[0, 2], [1, 3, 4]])
    }

    @Test func smallDistinctVoiceStaysInShortCall() {
        // 60 s of speech: the fold limit is 5% (3 s), so a 4 s voice of its own is a person.
        let (t, p) = turns([(0, 30, Voice.a), (1, 26, Voice.b), (2, 4, Voice.c)])
        #expect(groups(SpeakerMerger.merge(t, voiceprints: p, threshold: 0.65)).count == 3)
        #expect(SpeakerMerger.foldLimit(totalSpeech: 60) == 3)
        #expect(SpeakerMerger.foldLimit(totalSpeech: 3000) == 20)
    }

    @Test func groupWithoutVoiceprintsJoinsLargest() {
        let (t, p) = turns([(0, 100, Voice.a), (1, 40, Voice.b), (5, 0.6, nil), (5, 0.8, nil)])
        #expect(groups(SpeakerMerger.merge(t, voiceprints: p, threshold: 0.65)) == [[0, 2, 3], [1]])
    }

    @Test func mixedFirstPassGroupIsSplit() {
        // The diarizer put A and C in group 0; each turn's own voiceprint tells them apart.
        let (t, p) = turns([(0, 20, Voice.a), (1, 20, Voice.b), (0, 15, Voice.c), (0, 20, Voice.near(Voice.a, Voice.d)),
                            (2, 15, Voice.near(Voice.c, Voice.d)), (1, 20, Voice.b)])
        #expect(groups(SpeakerMerger.merge(t, voiceprints: p, threshold: 0.65)) == [[0, 3], [1, 5], [2, 4]])
    }

    @Test func shortTurnsFollowTheirGroupsVoice() {
        // Group 1's voiced turns are B, so its short turn is B too, not the largest voice.
        let (t, p) = turns([(0, 100, Voice.a), (1, 40, Voice.b), (1, 0.7, nil), (0, 50, Voice.a)])
        #expect(groups(SpeakerMerger.merge(t, voiceprints: p, threshold: 0.65)) == [[0, 3], [1, 2]])
    }

    @Test func keepsTimesAndHandlesEdgeCases() {
        let (t, p) = turns([(0, 30, Voice.a), (1, 30, Voice.near(Voice.a, Voice.b))])
        let merged = SpeakerMerger.merge(t, voiceprints: p, threshold: 0.65)
        #expect(merged.map(\.start) == t.map(\.start) && merged.map(\.end) == t.map(\.end))
        #expect(SpeakerMerger.merge([], voiceprints: [], threshold: 0.65).isEmpty)
        let (one, onePrint) = turns([(7, 30, Voice.a), (7, 20, nil)])
        #expect(SpeakerMerger.merge(one, voiceprints: onePrint, threshold: 0.65) == one)
    }
}
