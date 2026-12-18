import AVFoundation
import Foundation
import Testing

func tempFile(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("notetaker-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
}

func sine(frequency: Double = 440, amplitude: Float = 0.5, seconds: Double = 1, rate: Double = 16_000) -> [Float] {
    (0..<Int(seconds * rate)).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / rate)) }
}

@Suite struct AudioTests {
    @Test func roundTripsSineWave() throws {
        let url = tempFile("sine.wav")
        let samples = sine()
        try AudioIO.writeWAV16k(samples, to: url)
        let loaded = try AudioIO.loadMono16k(url)
        #expect(loaded.count == samples.count)
        let worst = zip(samples, loaded).map { abs($0 - $1) }.max() ?? 1
        #expect(worst < 1e-3)
        let db = try #require(AudioIO.meanVolumeDB(loaded))
        #expect(abs(db - -9.03) < 0.1)
        #expect(abs(AudioIO.seconds(loaded) - 1.0) < 1e-9)
    }

    @Test func resamples48kStereo() throws {
        let url = tempFile("stereo48k.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        do {  // the writer must be closed (its header finished) before reading
            let file = try AVAudioFile(forWriting: url, settings: settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
            buffer.frameLength = 48_000
            let tone = sine(rate: 48_000)
            for channel in 0..<2 { for i in 0..<48_000 { buffer.floatChannelData![channel][i] = tone[i] } }
            try file.write(from: buffer)
        }
        let loaded = try AudioIO.loadMono16k(url)
        #expect(abs(loaded.count - 16_000) <= 160)
        let db = try #require(AudioIO.meanVolumeDB(loaded))
        #expect(abs(db - -9.03) < 0.5)
    }

    @Test func loadsWAVWithListChunk() throws {
        // The layout NoteTaker 0.3 recordings have: fmt, then a LIST chunk, then data.
        let samples: [Int16] = (0..<1600).map { Int16(truncatingIfNeeded: $0 * 17) }
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let list = Data("INFOISFT\u{0E}\u{00}\u{00}\u{00}Lavf61.7.100\u{00}\u{00}".utf8)
        let dataBytes = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(4 + 24 + 8 + list.count + 8 + dataBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        data.append(contentsOf: Array("LIST".utf8)); u32(UInt32(list.count)); data.append(list)
        data.append(contentsOf: Array("data".utf8)); u32(UInt32(dataBytes))
        for s in samples { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
        let url = tempFile("list.wav")
        try data.write(to: url)
        let loaded = try AudioIO.loadMono16k(url)
        #expect(loaded.count == samples.count)
        #expect(abs(loaded[10] - Float(samples[10]) / 32768) < 1e-4)
    }

    @Test func mixSumsAndClamps() {
        #expect(AudioIO.mix([0.7, 0.2], [0.7]) == [1.0, 0.2])
        #expect(AudioIO.mix([], [-0.9, -0.9]) == [-0.9, -0.9])
        #expect(AudioIO.mix([-0.8], [-0.8]) == [-1.0])
    }

    @Test func meanVolumeOfSilenceAndEmpty() {
        #expect(AudioIO.meanVolumeDB([]) == nil)
        #expect(AudioIO.meanVolumeDB([0, 0, 0]) == -200)
    }

    @Test func sessionTracksIgnoreHeaderOnlyFiles() throws {
        let dir = tempFile("session").deletingLastPathComponent()
        try Data(count: 44).write(to: dir.appendingPathComponent("system.wav"))   // header only
        try AudioIO.writeWAV16k(sine(), to: dir.appendingPathComponent("mic.wav"))
        let tracks = SessionTracks.find(in: dir)
        #expect(tracks.system == nil)
        #expect(tracks.mic?.lastPathComponent == "mic.wav")
        #expect(!tracks.isEmpty)
        #expect(SessionTracks.find(in: tempFile("x").deletingLastPathComponent()).isEmpty)
    }

    @Test func silentRecordingIsNothingAudible() {
        let both = SessionTracks(system: URL(fileURLWithPath: "/s.wav"), mic: URL(fileURLWithPath: "/m.wav"))
        let result = AudioWarnings.evaluate(tracks: both, systemDB: -80, micDB: -80, mixedDB: -80)
        #expect(result.nothingAudible)
        #expect(result.warnings == [
            "The recording is silent. Check that NoteTaker is allowed under "
            + "**System Settings → Privacy & Security → Screen & System Audio "
            + "Recording** and **Microphone**, then record again.",
        ])
    }

    @Test func missingSystemTrackWarns() {
        let micOnly = SessionTracks(system: nil, mic: URL(fileURLWithPath: "/m.wav"))
        let result = AudioWarnings.evaluate(tracks: micOnly, systemDB: nil, micDB: -20, mixedDB: -20)
        #expect(!result.nothingAudible)
        #expect(result.warnings == [
            "Other participants (system audio) weren't recorded. Allow NoteTaker "
            + "under System Settings → Privacy & Security → Screen & System Audio Recording.",
        ])
    }

    @Test func silentSystemAndMissingMicWarn() {
        let systemOnly = SessionTracks(system: URL(fileURLWithPath: "/s.wav"), mic: nil)
        let result = AudioWarnings.evaluate(tracks: systemOnly, systemDB: -75, micDB: nil, mixedDB: -30)
        #expect(result.warnings == [
            "The other participants' audio is silent. A missing *System Audio "
            + "Recording* permission is the usual cause.",
            "Your microphone wasn't recorded. Allow NoteTaker under System "
            + "Settings → Privacy & Security → Microphone.",
        ])
    }

    @Test func silentMicWarns() {
        let both = SessionTracks(system: URL(fileURLWithPath: "/s.wav"), mic: URL(fileURLWithPath: "/m.wav"))
        let result = AudioWarnings.evaluate(tracks: both, systemDB: -20, micDB: -70, mixedDB: -20)
        #expect(result.warnings == [
            "Your microphone track is silent. Check the input device in "
            + "System Settings → Sound.",
        ])
    }
}
