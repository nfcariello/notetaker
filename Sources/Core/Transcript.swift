import Foundation

/// One word with its time span (seconds). `text` keeps its leading space, as
/// Whisper writes it, so joining words gives back the sentence.
struct Word: Equatable {
    var start: Double
    var end: Double
    var text: String
}

/// One stretch of speech, as Whisper splits it.
struct Segment: Equatable {
    var start: Double
    var end: Double
    var text: String
    var words: [Word]
}

struct Transcript {
    var segments: [Segment]
    /// Wall-clock time the transcription took.
    var seconds: Double
}

/// One line of the finished transcript: who spoke (nil when unknown) and what.
struct TranscriptLine: Equatable {
    var start: Double
    var speaker: String?
    var text: String
}

enum TranscriptFormat {
    /// "mm:ss", or "h:mm:ss" from one hour on.
    static func stamp(_ seconds: Double) -> String {
        let total = Int(seconds)
        let hours = total / 3600, minutes = total % 3600 / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs)
                         : String(format: "%02d:%02d", minutes, secs)
    }

    /// "[mm:ss] Speaker: text" lines.
    static func text(_ lines: [TranscriptLine]) -> String {
        lines.map { "[\(stamp($0.start))] \($0.speaker.map { "\($0): " } ?? "")\($0.text)" }
            .joined(separator: "\n")
    }
}
