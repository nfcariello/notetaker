import Accelerate
import AVFoundation
import Foundation

/// Audio helpers for the pipeline: everything runs on 16 kHz mono float samples,
/// the format Whisper and the speaker models want. Replaces the ffmpeg calls.
enum AudioIO {
    static let sampleRate = 16_000

    enum AudioError: LocalizedError {
        case unreadable(String)
        var errorDescription: String? {
            switch self { case .unreadable(let detail): return "Couldn't read the audio: \(detail)" }
        }
    }

    /// Any PCM WAV/AIFF file as 16 kHz mono float samples, converting rate and channels.
    static func loadMono16k(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let input = file.processingFormat
        let chunk: AVAudioFrameCount = 1 << 16
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: chunk) else {
            throw AudioError.unreadable("unsupported format \(input)")
        }
        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(file.length) * Double(sampleRate) / input.sampleRate) + 1)

        if input.sampleRate == Double(sampleRate) && input.channelCount == 1 {
            while file.framePosition < file.length {
                try file.read(into: inBuffer, frameCount: chunk)
                if inBuffer.frameLength == 0 { break }
                samples.append(contentsOf: UnsafeBufferPointer(start: inBuffer.floatChannelData![0],
                                                               count: Int(inBuffer.frameLength)))
            }
            return samples
        }

        let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate),
                                   channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: input, to: output),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: chunk) else {
            throw AudioError.unreadable("can't convert \(input)")
        }
        converter.downmix = true
        var finished = false
        while true {
            outBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outBuffer, error: &conversionError) { _, inputStatus in
                if finished || file.framePosition >= file.length {
                    finished = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: inBuffer, frameCount: chunk)
                } catch {
                    finished = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = inBuffer.frameLength > 0 ? .haveData : .endOfStream
                return inBuffer.frameLength > 0 ? inBuffer : nil
            }
            if outBuffer.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: outBuffer.floatChannelData![0],
                                                               count: Int(outBuffer.frameLength)))
            }
            switch status {
            case .error: throw conversionError ?? AudioError.unreadable("conversion failed")
            case .endOfStream: return samples
            default: continue
            }
        }
    }

    /// 16 kHz mono 16-bit PCM WAV. Used for fixtures and tests.
    static func writeWAV16k(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let chunk = 1 << 16
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)) else {
            throw AudioError.unreadable("can't allocate a buffer")
        }
        var start = 0
        while start < samples.count {
            let count = min(chunk, samples.count - start)
            samples.withUnsafeBufferPointer { source in
                buffer.floatChannelData![0].update(from: source.baseAddress! + start, count: count)
            }
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
            start += count
        }
    }

    /// Both tracks summed sample by sample (no normalizing), clamped to [-1, 1].
    static func mix(_ a: [Float], _ b: [Float]) -> [Float] {
        var (long, short) = a.count >= b.count ? (a, b) : (b, a)
        if !short.isEmpty {
            vDSP.add(long[0..<short.count], short, result: &long[0..<short.count])
        }
        var low: Float = -1, high: Float = 1
        vDSP_vclip(long, 1, &low, &high, &long, 1, vDSP_Length(long.count))
        return long
    }

    /// Mean volume in dBFS (20·log10 of the RMS), like ffmpeg's volumedetect.
    /// nil for no samples; -200 for digital silence.
    static func meanVolumeDB(_ samples: [Float]) -> Double? {
        guard !samples.isEmpty else { return nil }
        let rms = vDSP.rootMeanSquare(samples)
        return rms > 0 ? 20 * log10(Double(rms)) : -200
    }

    static func seconds(_ samples: [Float]) -> Double {
        Double(samples.count) / Double(sampleRate)
    }
}

/// The audio tracks in a session folder that contain more than a header.
struct SessionTracks: Equatable {
    var system: URL?
    var mic: URL?

    var isEmpty: Bool { system == nil && mic == nil }

    static func find(in dir: URL) -> SessionTracks {
        func recorded(_ name: String) -> URL? {
            let url = dir.appendingPathComponent(name)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
            return size > 4096 ? url : nil
        }
        return SessionTracks(system: recorded("system.wav"), mic: recorded("mic.wav"))
    }
}
