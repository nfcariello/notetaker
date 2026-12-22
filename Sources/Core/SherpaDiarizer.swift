import CSherpa
import Foundation

/// One stretch of the call track spoken by one voice. `speaker` is the
/// diarizer's own cluster number, not an order of appearance.
struct SpeakerTurn: Equatable {
    var start: Double
    var end: Double
    var speaker: Int
}

protocol Diarizing {
    func diarize(_ samples: [Float], threshold: Double,
                 progress: @escaping (Double) -> Void) throws -> [SpeakerTurn]
}

enum DiarizerError: LocalizedError, Equatable {
    case couldNotStart

    var errorDescription: String? {
        "the speaker models couldn't be loaded"
    }
}

/// Tells voices apart with sherpa-onnx: pyannote segmentation 3.0 plus WeSpeaker
/// ResNet34-LM embeddings (the pair pyannote 3.1 uses), on the CPU.
final class SherpaDiarizer: Diarizing {
    private let segmentationModel: URL
    private let embeddingModel: URL
    private let mergeThreshold: Double

    /// `mergeThreshold`: how alike two voice groups must be to count as one person
    /// (SpeakerMerger); `threshold` in `diarize` is the first, strict grouping.
    init(segmentationModel: URL, embeddingModel: URL, mergeThreshold: Double = 0.65) {
        self.segmentationModel = segmentationModel
        self.embeddingModel = embeddingModel
        self.mergeThreshold = mergeThreshold
    }

    func diarize(_ samples: [Float], threshold: Double,
                 progress: @escaping (Double) -> Void) throws -> [SpeakerTurn] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: segmentationModel.path), fm.fileExists(atPath: embeddingModel.path) else {
            throw DiarizerError.couldNotStart
        }
        let strings = [segmentationModel.path, embeddingModel.path, "cpu"].map { strdup($0)! }
        defer { strings.forEach { free($0) } }

        let threads = Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount / 2)))
        var config = SherpaOnnxOfflineSpeakerDiarizationConfig()
        config.segmentation.pyannote.model = UnsafePointer(strings[0])
        config.segmentation.num_threads = threads
        config.segmentation.provider = UnsafePointer(strings[2])
        config.embedding.model = UnsafePointer(strings[1])
        config.embedding.num_threads = threads
        config.embedding.provider = UnsafePointer(strings[2])
        config.clustering.num_clusters = -1
        config.clustering.threshold = Float(threshold)
        config.min_duration_on = 0.3
        config.min_duration_off = 0.5

        guard let diarizer = SherpaOnnxCreateOfflineSpeakerDiarization(&config) else {
            throw DiarizerError.couldNotStart
        }
        defer { SherpaOnnxDestroyOfflineSpeakerDiarization(diarizer) }

        let box = DiarizationProgress(progress)
        let result = withExtendedLifetime(box) {
            samples.withUnsafeBufferPointer { buffer in
                SherpaOnnxOfflineSpeakerDiarizationProcessWithCallback(
                    diarizer, buffer.baseAddress, Int32(buffer.count),
                    { done, total, arg in
                        if total > 0 {
                            Unmanaged<DiarizationProgress>.fromOpaque(arg!).takeUnretainedValue()
                                .callback(0.9 * Double(done) / Double(total))
                        }
                        return 0  // keep going
                    },
                    Unmanaged.passUnretained(box).toOpaque())
            }
        }
        guard let result else { throw DiarizerError.couldNotStart }
        defer { SherpaOnnxOfflineSpeakerDiarizationDestroyResult(result) }

        let count = Int(SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(result))
        guard count > 0, let segments = SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(result) else {
            return []
        }
        defer { SherpaOnnxOfflineSpeakerDiarizationDestroySegment(segments) }
        let turns = (0..<count).map {
            SpeakerTurn(start: Double(segments[$0].start), end: Double(segments[$0].end),
                        speaker: Int(segments[$0].speaker))
        }
        let prints = try voiceprints(of: turns, in: samples, threads: threads, progress: { progress(0.9 + 0.1 * $0) })
        return SpeakerMerger.merge(turns, voiceprints: prints, threshold: mergeThreshold)
    }

    /// A voiceprint of each turn of at least 1 s (its first 8 s), nil for shorter turns.
    private func voiceprints(of turns: [SpeakerTurn], in samples: [Float], threads: Int32,
                             progress: (Double) -> Void) throws -> [[Float]?] {
        let strings = [embeddingModel.path, "cpu"].map { strdup($0)! }
        defer { strings.forEach { free($0) } }
        var config = SherpaOnnxSpeakerEmbeddingExtractorConfig()
        config.model = UnsafePointer(strings[0])
        config.provider = UnsafePointer(strings[1])
        config.num_threads = threads
        guard let extractor = SherpaOnnxCreateSpeakerEmbeddingExtractor(&config) else {
            throw DiarizerError.couldNotStart
        }
        defer { SherpaOnnxDestroySpeakerEmbeddingExtractor(extractor) }
        let dimension = Int(SherpaOnnxSpeakerEmbeddingExtractorDim(extractor))
        let rate = Double(AudioIO.sampleRate)
        return turns.enumerated().map { index, turn in
            progress(Double(index + 1) / Double(turns.count))
            guard turn.end - turn.start >= 1 else { return nil }
            let from = max(0, Int(turn.start * rate))
            let to = min(samples.count, Int(min(turn.end, turn.start + 8) * rate))
            guard to - from >= Int(rate), let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(extractor) else {
                return nil
            }
            defer { SherpaOnnxDestroyOnlineStream(stream) }
            samples[from..<to].withUnsafeBufferPointer {
                SherpaOnnxOnlineStreamAcceptWaveform(stream, Int32(AudioIO.sampleRate), $0.baseAddress, Int32($0.count))
            }
            SherpaOnnxOnlineStreamInputFinished(stream)
            guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(extractor, stream) != 0,
                  let vector = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(extractor, stream) else { return nil }
            defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(vector) }
            return Array(UnsafeBufferPointer(start: vector, count: dimension))
        }
    }
}

private final class DiarizationProgress {
    let callback: (Double) -> Void
    init(_ callback: @escaping (Double) -> Void) { self.callback = callback }
}
