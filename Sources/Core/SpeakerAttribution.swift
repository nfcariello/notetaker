import Accelerate
import Foundation

/// Works out who said what.
///
/// * You vs. the call: the microphone and system audio are separate tracks, so
///   whichever is louder at a moment (relative to its own typical speech level)
///   says whether you or someone on the call was talking.
/// * Voices on the call: speaker turns from the diarizer split "Them" into
///   "Speaker 1", "Speaker 2"… when more than one voice is found.
final class SpeakerAttribution {
    static let frame = 800  // 50 ms at 16 kHz

    private let micEnvelope: [Float]?
    private let systemEnvelope: [Float]?
    private let turns: [SpeakerTurn]?
    private var names: [Int: String] = [:]

    init(micEnvelope: [Float]?, systemEnvelope: [Float]?, turns: [SpeakerTurn]?) {
        self.micEnvelope = micEnvelope
        self.systemEnvelope = systemEnvelope
        if let turns, Set(turns.map(\.speaker)).count > 1 {
            self.turns = turns
        } else {
            self.turns = nil
        }
    }

    /// Envelopes for both tracks, or neither: comparing levels needs both.
    static func forSession(mic: [Float]?, system: [Float]?, turns: [SpeakerTurn]?) -> SpeakerAttribution {
        guard let mic, let system, let micEnvelope = envelope(mic), let systemEnvelope = envelope(system) else {
            return SpeakerAttribution(micEnvelope: nil, systemEnvelope: nil, turns: turns)
        }
        return SpeakerAttribution(micEnvelope: micEnvelope, systemEnvelope: systemEnvelope, turns: turns)
    }

    /// Per-frame RMS divided by the 95th percentile of the frames with sound,
    /// or nil when the track is silent.
    static func envelope(_ samples: [Float]) -> [Float]? {
        let frames = samples.count / frame
        guard frames > 0 else { return nil }
        var rms = [Float](repeating: 0, count: frames)
        samples.withUnsafeBufferPointer { buffer in
            for i in 0..<frames {
                rms[i] = vDSP.rootMeanSquare(UnsafeBufferPointer(rebasing: buffer[(i * frame)..<((i + 1) * frame)]))
            }
        }
        let active = rms.filter { $0 > 1e-4 }.sorted()
        guard !active.isEmpty else { return nil }
        // numpy.percentile's default (linear interpolation between neighbours).
        let position = 0.95 * Double(active.count - 1)
        let lower = Int(position.rounded(.down)), upper = min(lower + 1, active.count - 1)
        let fraction = Float(position - Double(lower))
        let p95 = active[lower] + (active[upper] - active[lower]) * fraction
        return vDSP.divide(rms, max(p95, 1e-6))
    }

    var useful: Bool { micEnvelope != nil || turns != nil }

    private func level(_ envelope: [Float], _ start: Double, _ end: Double) -> Float {
        let lo = Int(start * 16_000 / Double(Self.frame))
        let hi = min(envelope.count, max(lo + 1, Int(end * 16_000 / Double(Self.frame))))
        guard lo >= 0, lo < envelope.count else { return 0 }
        return vDSP.mean(envelope[lo..<hi])
    }

    private func remote(_ start: Double, _ end: Double) -> String {
        guard let turns else { return "Them" }
        var best: Int?, bestOverlap = 0.0, nearest: Int?, nearestGap = 1.0
        for turn in turns {
            let overlap = min(end, turn.end) - max(start, turn.start)
            if overlap > bestOverlap { best = turn.speaker; bestOverlap = overlap }
            let gap = max(turn.start - end, start - turn.end)
            if gap < nearestGap { nearest = turn.speaker; nearestGap = gap }
        }
        guard let speaker = best ?? nearest else { return "Them" }
        if names[speaker] == nil {  // number voices in order of appearance
            names[speaker] = "Speaker \(names.count + 1)"
        }
        return names[speaker]!
    }

    func who(_ start: Double, _ end: Double) -> String {
        if let micEnvelope, let systemEnvelope,
           level(micEnvelope, start, end) > level(systemEnvelope, start, end) {
            return "You"
        }
        return remote(start, end)
    }

    /// Below this (relative to a track's typical speech level) a moment counts as silent.
    static let silence: Float = 0.02

    /// Like `who`, but nil when neither track has sound over the span, so the
    /// levels say nothing about who spoke.
    private func whoIfAudible(_ start: Double, _ end: Double) -> String? {
        if let micEnvelope, let systemEnvelope,
           max(level(micEnvelope, start, end), level(systemEnvelope, start, end)) < Self.silence {
            return nil
        }
        return who(start, end)
    }

    /// A speaker for every word. A word whose span is silent on both tracks (whisper.cpp
    /// sometimes places one in the pause before it's said) goes with the next word that
    /// has sound, or the previous one at the end of a segment.
    private func speakers(_ words: [Word], segment: Segment) -> [String] {
        let heard = words.map { whoIfAudible($0.start, $0.end) }
        guard heard.contains(where: { $0 != nil }) else {
            return Array(repeating: who(segment.start, segment.end), count: words.count)
        }
        var result = [String](repeating: "", count: words.count)
        var next: String?
        for i in words.indices.reversed() {
            if let speaker = heard[i] { next = speaker }
            result[i] = heard[i] ?? next ?? ""
        }
        var previous: String?
        for i in words.indices {
            if heard[i] != nil { previous = result[i] }
            if result[i].isEmpty { result[i] = previous ?? "" }
        }
        return result
    }

    /// Transcript lines, split wherever the speaker changes.
    func lines(_ segments: [Segment]) -> [TranscriptLine] {
        guard useful else {
            return segments.map { TranscriptLine(start: $0.start, speaker: nil, text: $0.text) }
        }
        var out: [TranscriptLine] = []
        for segment in segments {
            guard !segment.words.isEmpty else {
                out.append(TranscriptLine(start: segment.start, speaker: who(segment.start, segment.end),
                                          text: segment.text))
                continue
            }
            var runs: [(speaker: String, words: [Word])] = []
            for (word, speaker) in zip(segment.words, speakers(segment.words, segment: segment)) {
                if let last = runs.last, last.speaker == speaker {
                    runs[runs.count - 1].words.append(word)
                } else {
                    runs.append((speaker, [word]))
                }
            }
            // Fold one- or two-word blips into a neighbour: they're mostly noise.
            var merged: [(speaker: String, words: [Word])] = []
            for run in runs {
                if let last = merged.last, run.words.count < 3 || last.speaker == run.speaker {
                    merged[merged.count - 1].words += run.words
                } else {
                    merged.append(run)
                }
            }
            if merged.count > 1 && merged[0].words.count < 3 {  // a short blip at the start
                merged[1].words = merged[0].words + merged[1].words
                merged.removeFirst()
            }
            for run in merged {
                let text = run.words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    out.append(TranscriptLine(start: run.words[0].start, speaker: run.speaker, text: text))
                }
            }
        }
        return out
    }
}
