import Foundation

/// Decides who spoke each turn from the turns' own voiceprints.
///
/// The diarizer groups short windows with a strict rule (every window close to every
/// other), so over a long call, where one voice drifts with mood, distance and the call's
/// audio codec, a person ends up as many groups: 48 for a 4-person meeting. And now and
/// then a group mixes two people. This starts again from the turns: each turn with a
/// voiceprint is its own group, and the most alike groups merge first, compared by the
/// average voiceprint of everything they said (far steadier than any one window), while
/// they are at least `threshold` alike. Groups still too small to be a person (under
/// `foldLimit`) then join the voice they're closest to. A turn too short for a voiceprint
/// takes the voice most of its diarizer group ended up with.
enum SpeakerMerger {
    /// Speech below which a leftover group joins the closest voice: 20 s, or 5% of the
    /// call's speech in a short call, so a quiet participant in a short call stays.
    static func foldLimit(totalSpeech: Double) -> Double {
        min(20, totalSpeech * 0.05)
    }

    /// The turns with final speaker numbers. `voiceprints[i]` is turn i's voiceprint, or
    /// nil when the turn was too short for one. Times and order don't change.
    static func merge(_ turns: [SpeakerTurn], voiceprints: [[Float]?], threshold: Double) -> [SpeakerTurn] {
        precondition(turns.count == voiceprints.count)
        let voiced = turns.indices.filter { normalized(voiceprints[$0]) != nil }
        guard Set(turns.map(\.speaker)).count > 1 || voiced.count > 1, !voiced.isEmpty else { return turns }

        // Groups of voiced turns: duration-weighted voiceprint sums, speech, members.
        var sums = voiced.map { i -> [Float] in
            let weight = Float(min(turns[i].end - turns[i].start, 8))  // a voiceprint covers at most 8 s
            return normalized(voiceprints[i])!.map { $0 * weight }
        }
        var speech = voiced.map { turns[$0].end - turns[$0].start }
        var members = voiced.map { [$0] }
        var alive = Array(repeating: true, count: voiced.count)
        var similarity = (0..<voiced.count).map { a in (0..<voiced.count).map { b in a == b ? -2 : cosine(sums[a], sums[b]) } }

        func join(_ small: Int, into big: Int) {
            sums[big] = zip(sums[big], sums[small]).map(+)
            speech[big] += speech[small]
            members[big] += members[small]
            alive[small] = false
            for other in alive.indices where alive[other] && other != big {
                let s = cosine(sums[big], sums[other])
                similarity[big][other] = s
                similarity[other][big] = s
            }
        }

        // 1. Merge the most alike pair while it's alike enough.
        while true {
            var best: (similarity: Double, a: Int, b: Int)?
            for a in alive.indices where alive[a] {
                for b in (a + 1)..<alive.count where alive[b] {
                    if best == nil || similarity[a][b] > best!.similarity { best = (similarity[a][b], a, b) }
                }
            }
            guard let best, best.similarity >= threshold else { break }
            speech[best.a] >= speech[best.b] ? join(best.b, into: best.a) : join(best.a, into: best.b)
        }

        // 2. Fold groups too small to be a person into the closest voice.
        let limit = foldLimit(totalSpeech: turns.reduce(0) { $0 + $1.end - $1.start })
        let people = alive.indices.filter { alive[$0] && speech[$0] >= limit }
        if !people.isEmpty {
            for group in alive.indices where alive[group] && !people.contains(group) {
                let target = people.max { cosine(sums[group], sums[$0]) < cosine(sums[group], sums[$1]) }!
                join(group, into: target)
            }
        }

        // 3. Speaker numbers: voiced turns from their group; the others from their diarizer group's voice.
        var speaker = [Int: Int]()  // turn index -> group
        for group in alive.indices where alive[group] { for turn in members[group] { speaker[turn] = group } }
        var vote = [Int: [Int: Double]]()  // diarizer group -> final group -> speech
        for (i, group) in speaker { vote[turns[i].speaker, default: [:]][group, default: 0] += turns[i].end - turns[i].start }
        let largest = alive.indices.filter { alive[$0] }.max { speech[$0] < speech[$1] }!
        return turns.indices.map { i in
            let group = speaker[i] ?? vote[turns[i].speaker]?.max { $0.value < $1.value || $0.value == $1.value && $0.key > $1.key }?.key
                ?? largest
            return SpeakerTurn(start: turns[i].start, end: turns[i].end, speaker: group)
        }
    }

    private static func normalized(_ v: [Float]?) -> [Float]? {
        guard let v, !v.isEmpty else { return nil }
        let norm = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return norm > 0 ? v.map { $0 / norm } : nil
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        return na > 0 && nb > 0 ? Double(dot / (na.squareRoot() * nb.squareRoot())) : 0
    }
}
