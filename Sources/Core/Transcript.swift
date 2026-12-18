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
