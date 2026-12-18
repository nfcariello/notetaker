import Foundation
import whisper

protocol Transcribing {
    func transcribe(_ samples: [Float], language: String, wordTimestamps: Bool,
                    progress: @escaping (Double) -> Void) throws -> Transcript
}

enum TranscriberError: LocalizedError {
    case modelUnreadable(String)
    case failed(Int32)

    var errorDescription: String? {
        switch self {
        case .modelUnreadable(let name): return "The speech model \(name) couldn't be loaded. Download it again in Setup."
        case .failed(let code): return "Transcription failed (whisper.cpp error \(code))."
        }
    }
}

/// Speech to text with whisper.cpp, on the GPU through Metal when there is one.
final class WhisperTranscriber: Transcribing {
    private let context: OpaquePointer

    init(modelURL: URL) throws {
        Self.silenceLogs()
        var params = whisper_context_default_params()
        params.use_gpu = true
        params.flash_attn = true
        guard let context = whisper_init_from_file_with_params(modelURL.path, params) else {
            throw TranscriberError.modelUnreadable(modelURL.lastPathComponent)
        }
        self.context = context
    }

    deinit {
        whisper_free(context)
    }

    func transcribe(_ samples: [Float], language: String, wordTimestamps: Bool,
                    progress: @escaping (Double) -> Void) throws -> Transcript {
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        params.no_context = true            // like condition_on_previous_text=False: no runaway repeats
        params.suppress_nst = true          // no "(music)"-style non-speech tokens
        params.token_timestamps = wordTimestamps
        params.n_threads = Int32(max(1, ProcessInfo.processInfo.activeProcessorCount - 2))

        let reporter = ProgressBox(progress)
        params.progress_callback = { _, _, percent, userData in
            Unmanaged<ProgressBox>.fromOpaque(userData!).takeUnretainedValue().report(Double(percent) / 100)
        }
        params.progress_callback_user_data = Unmanaged.passUnretained(reporter).toOpaque()

        let code = whisper_is_multilingual(context) == 0 ? "en" : language
        let started = Date()
        let status = code.withCString { languagePointer -> Int32 in
            params.language = languagePointer
            return withExtendedLifetime(reporter) {
                samples.withUnsafeBufferPointer { whisper_full(context, params, $0.baseAddress, Int32($0.count)) }
            }
        }
        guard status == 0 else { throw TranscriberError.failed(status) }
        reporter.report(1.0)

        var segments: [Segment] = []
        for i in 0..<whisper_full_n_segments(context) {
            let text = String(cString: whisper_full_get_segment_text(context, i))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || Self.isAnnotation(text) { continue }
            segments.append(Segment(
                start: Double(whisper_full_get_segment_t0(context, i)) / 100,
                end: Double(whisper_full_get_segment_t1(context, i)) / 100,
                text: text,
                words: wordTimestamps ? words(inSegment: i) : []))
        }
        return Transcript(segments: segments, seconds: Date().timeIntervalSince(started))
    }

    /// Words built from Whisper's sub-word tokens: a token starting with a space
    /// starts a new word. Bytes are joined before decoding, since one token can
    /// hold part of a multi-byte character.
    private func words(inSegment segment: Int32) -> [Word] {
        let endOfText = whisper_token_eot(context)
        var words: [Word] = []
        var bytes: [UInt8] = []
        var start = 0.0, end = 0.0

        func flush() {
            if !bytes.isEmpty {
                words.append(Word(start: start, end: end, text: String(decoding: bytes, as: UTF8.self)))
            }
            bytes = []
        }

        for j in 0..<whisper_full_n_tokens(context, segment) {
            let data = whisper_full_get_token_data(context, segment, j)
            if data.id >= endOfText { continue }  // special and timestamp tokens
            guard let pointer = whisper_full_get_token_text(context, segment, j) else { continue }
            let tokenBytes = Array(UnsafeBufferPointer(start: UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self),
                                                       count: strlen(pointer)))
            if tokenBytes.isEmpty { continue }
            if tokenBytes.first == 0x20 || bytes.isEmpty {
                flush()
                start = Double(data.t0) / 100
            }
            bytes += tokenBytes
            end = max(start, Double(data.t1) / 100)
        }
        flush()
        return words
    }

    /// "[BLANK_AUDIO]", "(silence)" and the like: whisper.cpp's notes, not speech.
    private static func isAnnotation(_ text: String) -> Bool {
        guard let first = text.first, let last = text.last else { return false }
        return (first == "[" && last == "]") || (first == "(" && last == ")")
    }

    private static let logsSilenced: Void = {
        whisper_log_set({ _, _, _ in }, nil)
    }()

    private static func silenceLogs() { _ = logsSilenced }
}

private final class ProgressBox {
    private let callback: (Double) -> Void
    private var last = -1.0

    init(_ callback: @escaping (Double) -> Void) { self.callback = callback }

    func report(_ value: Double) {
        let clamped = min(1, max(0, value))
        guard clamped > last else { return }
        last = clamped
        callback(clamped)
    }
}
