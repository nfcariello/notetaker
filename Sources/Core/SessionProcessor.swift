import Foundation

/// What `process` returns (the RESULT line's JSON).
struct NoteResult: Codable, Equatable {
    var notePath: String
    var title: String
    var warnings: [String]
    var transcriptionSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case notePath = "note_path", title, warnings, transcriptionSeconds = "transcription_seconds"
    }
}

protocol ProgressReporting {
    func status(_ text: String)
    func progress(_ fraction: Double)
}

enum ProcessingError: LocalizedError {
    case noAudio
    case unknownSpeechModel(String)
    case speechModelDownload(String, Error)

    var errorDescription: String? {
        switch self {
        case .noAudio: return "No audio was recorded in this session."
        case .unknownSpeechModel(let id):
            return "The speech model '\(id)' isn't one NoteTaker knows. Choose one under Transcription."
        case .speechModelDownload(let id, let error):
            return "Couldn't download the speech model (\(id)): \(error.localizedDescription) The recording is kept; try again when you're online."
        }
    }
}

/// Turns one recording session folder into a Markdown note: the native port of
/// pipeline.py's process_session, step for step and with the same messages.
struct SessionProcessor {
    static let processedMarker = "processed.json"

    var settings: Settings
    var store: ModelStore
    var makeTranscriber: (URL) throws -> Transcribing
    var makeDiarizer: () -> Diarizing?
    var summarizer: Summarizing
    var resolveSpeechModel: (String) -> SpeechModel? = ModelCatalog.speechModel(id:)

    func process(sessionDir: URL, reporter: ProgressReporting) async throws -> NoteResult {
        let startedAt = NoteWriter.sessionStart(sessionDir)

        reporter.status("Mixing audio…")
        let tracks = SessionTracks.find(in: sessionDir)
        guard !tracks.isEmpty else { throw ProcessingError.noAudio }
        let system = try tracks.system.map(AudioIO.loadMono16k)
        let mic = try tracks.mic.map(AudioIO.loadMono16k)
        let mixed: [Float]
        switch (system, mic) {
        case let (system?, mic?): mixed = AudioIO.mix(system, mic)
        case let (system?, nil): mixed = system
        case let (nil, mic?): mixed = mic
        case (nil, nil): throw ProcessingError.noAudio
        }
        let duration = AudioIO.seconds(mixed)

        reporter.status("Checking audio levels…")
        var (warnings, nothingAudible) = AudioWarnings.evaluate(
            tracks: tracks, systemDB: system.flatMap(AudioIO.meanVolumeDB),
            micDB: mic.flatMap(AudioIO.meanVolumeDB), mixedDB: AudioIO.meanVolumeDB(mixed))

        if nothingAudible {
            let title = "Meeting (no audio)"
            let url = NoteWriter.uniqueURL(settings.notesDir.appendingPathComponent(
                NoteWriter.filename(startedAt: startedAt, title: title)))
            try NoteWriter.write(NoteWriter.noAudioText(
                title: title, recorded: NoteWriter.recordedLine(startedAt),
                duration: NoteWriter.formatDuration(duration), warnings: warnings), to: url)
            try finish(sessionDir, note: url)
            return NoteResult(notePath: url.path, title: title, warnings: warnings, transcriptionSeconds: nil)
        }

        let speechModel = try await ensureSpeechModel(reporter)
        let separate = settings.separateSpeakers && system != nil

        reporter.status("Transcribing…")
        let transcriber = try makeTranscriber(store.location(of: speechModel.file))
        let result = try transcriber.transcribe(mixed, language: settings.language, wordTimestamps: separate) {
            reporter.progress($0)
        }

        var turns: [SpeakerTurn]?
        if separate, let system, !result.segments.isEmpty {
            do {
                turns = try await diarize(system, reporter)
            } catch {  // optional step: carry on without it
                warnings.append("Couldn't separate the speakers on the call: \(error.localizedDescription)")
            }
        }
        let attribution = SpeakerAttribution.forSession(mic: mic, system: system, turns: turns)
        let transcript = TranscriptFormat.text(attribution.lines(result.segments))
        if transcript.isEmpty { warnings.append("Whisper found no speech in the recording.") }

        var notes: (markdown: String, model: String)?
        if !transcript.isEmpty {
            reporter.status("Summarizing…")
            do {
                notes = try await summarizer.summarize(transcript)
            } catch {  // never lose the transcript because the LLM failed
                warnings.append("No summary: \(error.localizedDescription) The full transcript is below.")
            }
        }
        let title: String, body: String, summaryBy: String
        if let notes, !notes.markdown.isEmpty {
            title = Summarizer.extractTitle(notes.markdown) ?? "Meeting"
            body = Summarizer.stripTitleLine(notes.markdown)
            summaryBy = "Ollama `\(notes.model)`"
        } else {
            (title, body, summaryBy) = ("Meeting transcript", "", "none")
        }

        reporter.status("Writing note…")
        let url = NoteWriter.uniqueURL(settings.notesDir.appendingPathComponent(
            NoteWriter.filename(startedAt: startedAt, title: title)))
        try NoteWriter.write(NoteWriter.noteText(
            title: title, recorded: NoteWriter.recordedLine(startedAt),
            duration: NoteWriter.formatDuration(duration), speechModel: speechModel.id, summaryBy: summaryBy,
            warnings: warnings, body: body, transcript: transcript), to: url)
        try finish(sessionDir, note: url)
        return NoteResult(notePath: url.path, title: title, warnings: warnings,
                          transcriptionSeconds: (result.seconds * 10).rounded() / 10)
    }

    /// The configured speech model, downloaded first if needed.
    private func ensureSpeechModel(_ reporter: ProgressReporting) async throws -> SpeechModel {
        guard let model = resolveSpeechModel(settings.whisperModel) else {
            throw ProcessingError.unknownSpeechModel(settings.whisperModel)
        }
        if store.isInstalled(model.file) { return model }
        reporter.status("Downloading speech model… 0%")
        let lastPercent = Counter()
        do {
            try await store.install(model.file) { fraction in
                reporter.progress(fraction)
                let percent = Int(fraction * 100)
                if lastPercent.exchange(percent) != percent {
                    reporter.status("Downloading speech model… \(percent)%")
                }
            }
        } catch {
            throw ProcessingError.speechModelDownload(model.id, error)
        }
        return model
    }

    private func diarize(_ system: [Float], _ reporter: ProgressReporting) async throws -> [SpeakerTurn]? {
        let files = [ModelCatalog.speakerSegmentation, ModelCatalog.speakerEmbedding]
        for file in files where !store.isInstalled(file) {
            reporter.status("Downloading speaker models (one time)…")
            try await store.install(file) { reporter.progress($0) }
        }
        guard let diarizer = makeDiarizer() else { return nil }
        reporter.status("Separating speakers…")
        return try diarizer.diarize(system, threshold: settings.speakerThreshold) { reporter.progress($0) }
    }

    /// Delete the audio, or mark the session processed when keeping recordings.
    private func finish(_ sessionDir: URL, note: URL) throws {
        if settings.keepRecordings {
            let marker = try JSONSerialization.data(withJSONObject: ["note": note.path], options: [.withoutEscapingSlashes])
            try marker.write(to: sessionDir.appendingPathComponent(Self.processedMarker))
        } else {
            try? FileManager.default.removeItem(at: sessionDir)
        }
    }

    /// Session folders that hold audio but haven't been turned into a note, oldest first.
    static func pendingSessions(in recordingsDir: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: recordingsDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return children.filter { dir in
            (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                && !FileManager.default.fileExists(atPath: dir.appendingPathComponent(processedMarker).path)
                && !SessionTracks.find(in: dir).isEmpty
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// A lock-protected Int, for progress callbacks that arrive on other threads.
private final class Counter {
    private let lock = NSLock()
    private var value = -1
    func exchange(_ new: Int) -> Int { lock.lock(); defer { lock.unlock() }; let old = value; value = new; return old }
}
