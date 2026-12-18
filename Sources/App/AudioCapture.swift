// AudioCapture.swift: records a meeting natively, with no virtual audio driver.
//
//   system.wav  everything your Mac plays (the other participants), via a Core
//               Audio process tap (macOS 14.2+)
//   mic.wav     your microphone, via AVAudioEngine
//
// Both tracks are written as 16 kHz mono 16-bit PCM, the format Whisper wants,
// whatever the hardware runs at. Switching devices mid-meeting (e.g. AirPods
// connecting) is handled: each track reconnects to the new default device.
// WAV headers are refreshed every few seconds, so even a crash leaves playable
// files behind.

import AVFoundation
import CoreAudio
import Foundation

let captureSampleRate: Double = 16_000

struct CaptureError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func propertyAddress(_ selector: AudioObjectPropertySelector,
                             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
    -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else { throw CaptureError("\(what) failed (OSStatus \(status)).") }
}

// MARK: - WAV writer

/// 16-bit PCM mono WAV writer.
final class WavWriter {
    private let handle: FileHandle
    private let sampleRate: UInt32
    private var dataBytes: UInt32 = 0
    private var bytesSinceHeader = 0
    private var closed = false
    private let lock = NSLock()

    init(url: URL, sampleRate: Double) throws {
        self.sampleRate = UInt32(sampleRate)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CaptureError("Couldn't create \(url.lastPathComponent).")
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: header())
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for (i, sample) in samples.enumerated() {
                let clamped = sample.isFinite ? max(-1, min(1, sample)) : 0
                out[i] = Int16(clamped * 32767).littleEndian
            }
        }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        do {
            try handle.write(contentsOf: data)
            dataBytes &+= UInt32(data.count)
            bytesSinceHeader += data.count
            if bytesSinceHeader >= Int(sampleRate) * 2 * 5 { // every ~5 s of audio
                try patchHeader()
                bytesSinceHeader = 0
            }
        } catch {
            Log.write("WAV write failed: \(error.localizedDescription)")
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? patchHeader()
        try? handle.synchronize()
        try? handle.close()
    }

    private func patchHeader() throws {
        let end = try handle.offset()
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header())
        try handle.seek(toOffset: end)
    }

    private func header() -> Data {
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36) &+ dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16))
        put(UInt16(1))                // PCM
        put(UInt16(1))                // mono
        put(sampleRate)
        put(sampleRate * 2)           // byte rate
        put(UInt16(2))                // block align
        put(UInt16(16))               // bits per sample
        data.append(contentsOf: Array("data".utf8)); put(dataBytes)
        return data
    }
}

// MARK: - Resampler

/// Streams mono float audio at any rate down to 16 kHz.
final class MonoResampler {
    let inputRate: Double
    private let converter: AVAudioConverter?
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat

    init(inputRate: Double) throws {
        guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate,
                                           channels: 1, interleaved: false),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: captureSampleRate,
                                            channels: 1, interleaved: false)
        else { throw CaptureError("Unsupported sample rate \(inputRate).") }
        self.inputRate = inputRate
        self.inFormat = inFormat
        self.outFormat = outFormat
        if inputRate == captureSampleRate {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
                throw CaptureError("Can't convert audio from \(Int(inputRate)) Hz.")
            }
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.converter = converter
        }
    }

    func process(_ samples: [Float]) -> [Float] {
        guard let converter, !samples.isEmpty else { return samples }
        guard let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(
                pcmFormat: outFormat,
                frameCapacity: AVAudioFrameCount(Double(samples.count) * captureSampleRate / inputRate) + 1024)
        else { return [] }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            input.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
        }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, let out = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: out[0], count: Int(output.frameLength)))
    }
}

// MARK: - Level meter

/// The most recent peak level of a track, plus whether it has ever had sound.
final class LevelMeter {
    private let lock = NSLock()
    private var peak: Float = 0
    private var heard = false

    func update(_ samples: [Float]) {
        let blockPeak = samples.reduce(Float(0)) { max($0, abs($1)) }
        lock.lock()
        peak = blockPeak
        if blockPeak > 0.01 { heard = true }
        lock.unlock()
    }

    var level: Float { lock.lock(); defer { lock.unlock() }; return peak }
    var hasHeardSound: Bool { lock.lock(); defer { lock.unlock() }; return heard }
}

// MARK: - System audio (Core Audio process tap)

final class SystemAudioCapture {
    let meter = LevelMeter()
    private let writer: WavWriter
    private let queue = DispatchQueue(label: "notetaker.system-audio")

    // Filled on the real-time audio thread, drained on `queue`.
    private let pendingLock = NSLock()
    private var pending: [Data] = []
    private var pendingBytes = 0
    private let maxPendingBytes = 8_000_000

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapUUID = ""
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var format = AudioStreamBasicDescription()
    private var resampler: MonoResampler?
    private var drainTimer: DispatchSourceTimer?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var stopped = false

    init(url: URL) throws {
        writer = try WavWriter(url: url, sampleRate: captureSampleRate)
        do {
            try queue.sync {
                try createTap()
                try startDevice()
            }
        } catch {
            queue.sync {
                teardownDevice()
                destroyTap()
            }
            writer.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
        drainTimer = timer

        // Follow the default output device (e.g. switching to AirPods mid-call).
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputDeviceChanged() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
            outputListener = listener
        }
    }

    func stop() {
        if let listener = outputListener {
            var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
            outputListener = nil
        }
        queue.sync {
            guard !stopped else { return }
            stopped = true
            drainTimer?.cancel()
            drainTimer = nil
            teardownDevice()
            drain()
            destroyTap()
        }
        writer.close()
    }

    // All of the following run on `queue`.

    private func createTap() throws {
        // Leave our own process out of the tap (we don't play audio, but be safe).
        var excluded: [AudioObjectID] = []
        if let ownProcess = Self.processObject(for: getpid()) { excluded.append(ownProcess) }
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        description.name = "NoteTaker"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var id = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &id), "Creating the system audio tap")
        tapID = id
        tapUUID = description.uuid.uuidString
    }

    private func startDevice() throws {
        guard let outputUID = Self.defaultOutputDeviceUID() else {
            throw CaptureError("No audio output device is available.")
        }
        // A private aggregate device that carries only the tap, clocked by the
        // current output device. Auto-start must be off: with it on, the device
        // idles until something plays, which looks like a permission failure.
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "NoteTaker System Audio",
            kAudioAggregateDeviceUIDKey: "notetaker.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: tapUUID,
            ]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate),
                  "Creating the capture device")
        aggregateID = aggregate

        format = try readFormat()
        guard format.mFormatID == kAudioFormatLinearPCM,
              (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0 || format.mBitsPerChannel == 16
        else { throw CaptureError("Unsupported system audio format.") }
        if resampler?.inputRate != format.mSampleRate {
            resampler = try MonoResampler(inputRate: format.mSampleRate)
        }

        var procID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { [weak self] _, input, _, _, _ in
            self?.receive(input)
        }, "Creating the audio callback")
        ioProcID = procID
        try check(AudioDeviceStart(aggregateID, procID), "Starting system audio capture")
        Log.write("System audio: capturing at \(Int(format.mSampleRate)) Hz via \(outputUID)")
    }

    private func readFormat() throws -> AudioStreamBasicDescription {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = propertyAddress(kAudioTapPropertyFormat)
        for _ in 0..<20 {
            if AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd) == noErr, asbd.mSampleRate > 0 {
                return asbd
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        address = propertyAddress(kAudioDevicePropertyStreamFormat, scope: kAudioDevicePropertyScopeInput)
        try check(AudioObjectGetPropertyData(aggregateID, &address, 0, nil, &size, &asbd),
                  "Reading the system audio format")
        return asbd
    }

    /// Real-time audio thread: copy the samples out and return quickly.
    private func receive(_ list: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = buffers.first, let bytes = first.mData, first.mDataByteSize > 0 else { return }
        let chunk = Data(bytes: bytes, count: Int(first.mDataByteSize))
        pendingLock.lock()
        pending.append(chunk)
        pendingBytes += chunk.count
        while pendingBytes > maxPendingBytes, pending.count > 1 {
            pendingBytes -= pending.removeFirst().count
        }
        pendingLock.unlock()
    }

    private func drain() {
        pendingLock.lock()
        let chunks = pending
        pending.removeAll(keepingCapacity: true)
        pendingBytes = 0
        pendingLock.unlock()
        guard !chunks.isEmpty, let resampler else { return }

        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let interleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        let channels = interleaved ? max(1, Int(format.mChannelsPerFrame)) : 1
        var mono: [Float] = []
        for chunk in chunks {
            chunk.withUnsafeBytes { raw in
                if isFloat {
                    Self.mixdown(raw.bindMemory(to: Float.self), channels: channels, into: &mono) { $0 }
                } else {
                    Self.mixdown(raw.bindMemory(to: Int16.self), channels: channels, into: &mono) { Float($0) / 32768 }
                }
            }
        }
        let samples = resampler.process(mono)
        writer.append(samples)
        meter.update(samples)
    }

    private static func mixdown<T>(_ input: UnsafeBufferPointer<T>, channels: Int,
                                   into output: inout [Float], _ toFloat: (T) -> Float) {
        if channels == 1 {
            output.append(contentsOf: input.lazy.map(toFloat))
            return
        }
        let frames = input.count / channels
        output.reserveCapacity(output.count + frames)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels { sum += toFloat(input[frame * channels + channel]) }
            output.append(sum / Float(channels))
        }
    }

    private func outputDeviceChanged() {
        guard !stopped else { return }
        Log.write("System audio: output device changed, reconnecting")
        teardownDevice()
        drain() // flush what arrived in the old format
        do {
            try startDevice()
        } catch {
            Log.write("System audio: reconnect failed: \(error.localizedDescription)")
        }
    }

    private func teardownDevice() {
        if let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func destroyTap() {
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = propertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var pid = pid
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputDeviceUID() -> String? {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        var uidAddress = propertyAddress(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &uidAddress, 0, nil, &uidSize, &uid) == noErr,
              let value = uid?.takeRetainedValue() else { return nil }
        return value as String
    }
}

// MARK: - Microphone (AVAudioEngine)

final class MicrophoneCapture {
    let meter = LevelMeter()
    private var engine = AVAudioEngine()
    private let writer: WavWriter
    private let queue = DispatchQueue(label: "notetaker.microphone")
    private var resampler: MonoResampler?
    private var configObserver: NSObjectProtocol?
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var stopped = false

    /// The microphone to record (nil: the system default). Only touched on `queue`.
    private var preferredUID: String?
    private let lock = NSLock()
    private var current: InputDevice?

    /// The microphone being recorded right now.
    var device: InputDevice? { lock.withLock { current } }

    init(url: URL, preferredUID: String?) throws {
        writer = try WavWriter(url: url, sampleRate: captureSampleRate)
        self.preferredUID = preferredUID
        do {
            try startEngine(fresh: false)
        } catch {
            writer.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        // A chosen microphone that was unplugged comes back: switch back to it.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.queue.async { self?.returnToPreferredDevice() }
        }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
            devicesListener = listener
        }
    }

    /// Switches microphones mid-recording (nil: the system default).
    func use(_ uid: String?) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            // Already on it: the same choice, and (for a named device) actually recording from it.
            if uid == self.preferredUID && (uid == nil || self.device?.uid == uid) { return }
            self.preferredUID = uid
            self.restartEngine(reason: "switching microphone", fresh: true)
        }
    }

    func stop() {
        if let devicesListener {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, devicesListener)
        }
        queue.sync {
            stopped = true
            tearDownEngine()
        }
        queue.sync {} // let in-flight writes land
        writer.close()
    }

    /// Starts capturing from the chosen microphone. `fresh` builds a new engine,
    /// which is needed to go back to following the system default. Pointing an
    /// engine at another device makes it stop once to reconfigure; the restart
    /// that follows reuses the engine, whose device is then already set.
    private func startEngine(fresh: Bool) throws {
        if fresh { engine = AVAudioEngine() }
        let engine = self.engine
        let input = engine.inputNode
        let device = resolveDevice()
        // Pin the engine to a device only when one was chosen and is connected; left
        // alone, the engine follows the system default (and its changes) by itself.
        let pinned = preferredUID != nil && device?.uid == preferredUID
        if pinned, let device, let unit = input.audioUnit {
            var current = AudioDeviceID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &current, &size)
            if current != device.id {
                var id = device.id
                let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                                  kAudioUnitScope_Global, 0, &id, size)
                guard status == noErr else { throw CaptureError("Couldn't use \(device.name) (error \(status)).") }
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError("No microphone is available.")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            self?.receive(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        lock.withLock { current = device }
        // The device changed or went away (AirPods connected, mic unplugged…): the
        // engine stops itself, so reconnect. Pinning a device also sends one of these
        // right after starting while the engine keeps running; that one is ignored.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            self?.queue.async {
                guard let self, let engine, engine === self.engine, !engine.isRunning else { return }
                self.restartEngine(reason: "input device changed", fresh: false)
            }
        }
        Log.write("Microphone: \(device?.name ?? "system default"), \(Int(format.sampleRate)) Hz, \(format.channelCount) ch")
    }

    private func tearDownEngine() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private func resolveDevice() -> InputDevice? {
        if let uid = preferredUID {
            if let device = AudioDevices.device(uid: uid) { return device }
            Log.write("Microphone: the chosen microphone isn't connected; using the system default")
        }
        return AudioDevices.defaultInput()
    }

    private func returnToPreferredDevice() {
        guard !stopped, let uid = preferredUID, device?.uid != uid, AudioDevices.device(uid: uid) != nil else { return }
        restartEngine(reason: "chosen microphone is back", fresh: true)
    }

    private func restartEngine(reason: String, fresh: Bool) {
        guard !stopped else { return }
        Log.write("Microphone: \(reason), reconnecting")
        tearDownEngine()
        for attempt in 1...6 {
            do {
                try startEngine(fresh: fresh || attempt > 1)
                return
            } catch {
                Log.write("Microphone: reconnect attempt \(attempt) failed: \(error.localizedDescription)")
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    private func receive(_ buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        let rate = buffer.format.sampleRate
        var mono = [Float](repeating: 0, count: frames)
        for channel in 0..<channels {
            let samples = channelData[channel]
            for i in 0..<frames { mono[i] += samples[i] }
        }
        if channels > 1 {
            let scale = 1 / Float(channels)
            for i in 0..<frames { mono[i] *= scale }
        }
        queue.async { [weak self] in
            guard let self else { return }
            if self.resampler?.inputRate != rate {
                self.resampler = try? MonoResampler(inputRate: rate)
            }
            guard let resampler = self.resampler else { return }
            let samples = resampler.process(mono)
            self.writer.append(samples)
            self.meter.update(samples)
        }
    }
}

// MARK: - A recording session

/// One meeting recording: both tracks, written into one folder.
final class CaptureSession: @unchecked Sendable {
    let directory: URL
    let startedAt = Date()
    private(set) var system: SystemAudioCapture?
    private(set) var microphone: MicrophoneCapture?
    private(set) var issues: [String] = []

    private init(directory: URL) {
        self.directory = directory
    }

    /// Asks for system audio and microphone access if needed, then starts both
    /// tracks. Succeeds if at least one track is recording.
    /// `microphone`: the device UID to record from, or nil for the system default.
    static func start(in directory: URL, microphone: String?,
                      completion: @escaping (Result<CaptureSession, Error>) -> Void) {
        SystemAudioPermission.request { systemAllowed in
            AVCaptureDevice.requestAccess(for: .audio) { micAllowed in
                DispatchQueue.global(qos: .userInitiated).async {
                    completion(begin(in: directory, microphone: microphone,
                                     systemAllowed: systemAllowed, micAllowed: micAllowed))
                }
            }
        }
    }

    private static func begin(in directory: URL, microphone: String?, systemAllowed: Bool, micAllowed: Bool)
        -> Result<CaptureSession, Error> {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }
        let session = CaptureSession(directory: directory)
        if systemAllowed {
            do {
                session.system = try SystemAudioCapture(url: directory.appendingPathComponent("system.wav"))
            } catch {
                session.issues.append("Other participants can't be recorded: \(error.localizedDescription)")
                Log.write("System audio failed: \(error.localizedDescription)")
            }
        } else {
            session.issues.append("System audio access is off, so other participants won't be recorded. "
                + "Turn on NoteTaker in System Settings → Privacy & Security → Screen & System Audio Recording.")
        }
        if micAllowed {
            do {
                session.microphone = try MicrophoneCapture(url: directory.appendingPathComponent("mic.wav"),
                                                           preferredUID: microphone)
            } catch {
                session.issues.append("Your microphone can't be recorded: \(error.localizedDescription)")
                Log.write("Microphone failed: \(error.localizedDescription)")
            }
        } else {
            session.issues.append("Microphone access is off, so your voice won't be recorded. "
                + "Turn on NoteTaker in System Settings → Privacy & Security → Microphone.")
        }
        if session.system == nil && session.microphone == nil {
            return .failure(CaptureError(session.issues.joined(separator: " ")))
        }
        return .success(session)
    }

    /// Finalizes both WAV files. Blocks briefly; call off the main thread.
    func stop() {
        system?.stop()
        microphone?.stop()
    }

    var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }

    /// For the `--selftest-call-flow` developer check: a session of silent tracks,
    /// written at once, without touching audio devices or asking for permissions.
    static func silent(in directory: URL, seconds: Double = 3) -> Result<CaptureSession, Error> {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                                           AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                           AVLinearPCMIsFloatKey: false]
            for name in ["system.wav", "mic.wav"] {
                let file = try AVAudioFile(forWriting: directory.appendingPathComponent(name), settings: settings)
                let frames = AVAudioFrameCount(seconds * 16_000)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
                    throw CaptureError("Couldn't make a silent buffer")
                }
                buffer.frameLength = frames
                buffer.floatChannelData?[0].update(repeating: 0, count: Int(frames))
                try file.write(from: buffer)
            }
            return .success(CaptureSession(directory: directory))
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - System audio permission

/// System Audio Recording permission has no public API, so this asks the TCC
/// framework directly (as the open-source AudioCap sample does). If those
/// symbols ever disappear, it reports `.unknown` and capture proceeds, letting
/// macOS prompt on its own.
enum SystemAudioPermission {
    enum Status: String { case granted, denied, unknown }

    private typealias PreflightFunc = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFunc = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void
    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static var status: Status {
        guard let symbol = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(symbol, to: PreflightFunc.self)(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown // not asked yet
        }
    }

    /// Shows the macOS prompt if the user hasn't answered yet.
    static func request(_ completion: @escaping (Bool) -> Void) {
        guard let symbol = dlsym(handle, "TCCAccessRequest") else { completion(true); return }
        unsafeBitCast(symbol, to: RequestFunc.self)(service, nil, completion)
    }
}
