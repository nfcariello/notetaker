import Foundation
import Testing

func localDate(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int = 0) -> Date {
    Calendar(identifier: .gregorian).date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
}

@Suite struct NoteWriterTests {
    @Test func filenameSanitizesAndIsUnique() throws {
        let start = localDate(2026, 12, 17, 14, 0)
        #expect(NoteWriter.filename(startedAt: start, title: "A/B: C\\D\nE") == "2026-12-17 1400 A B C D E.md")
        #expect(NoteWriter.filename(startedAt: start, title: " .Trimmed. ") == "2026-12-17 1400 Trimmed.md")
        let long = String(repeating: "x", count: 100)
        #expect(NoteWriter.filename(startedAt: start, title: long) == "2026-12-17 1400 \(String(repeating: "x", count: 80)).md")
        #expect(NoteWriter.filename(startedAt: start, title: "  ") == "2026-12-17 1400 Meeting.md")
        #expect(NoteWriter.filename(startedAt: start, title: "///") == "2026-12-17 1400 Meeting.md")

        let dir = tempFile("x").deletingLastPathComponent().appendingPathComponent("My Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("2026-12-17 1400 Sync.md")
        #expect(NoteWriter.uniqueURL(url) == url)
        try NoteWriter.write("one", to: url)
        let second = NoteWriter.uniqueURL(url)
        #expect(second.lastPathComponent == "2026-12-17 1400 Sync (2).md")
        try NoteWriter.write("two", to: second)
        #expect(NoteWriter.uniqueURL(url).lastPathComponent == "2026-12-17 1400 Sync (3).md")
        #expect(try String(contentsOf: url, encoding: .utf8) == "one")
        #expect(!FileManager.default.fileExists(atPath: url.path + ".tmp"))
    }

    @Test func writeCreatesFoldersAndReplaces() throws {
        let url = tempFile("x").deletingLastPathComponent()
            .appendingPathComponent("a/b", isDirectory: true).appendingPathComponent("n.md")
        try NoteWriter.write("first", to: url)
        try NoteWriter.write("second", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "second")
    }

    @Test func durationMatchesPython() {
        #expect(NoteWriter.formatDuration(0) == "0:00")
        #expect(NoteWriter.formatDuration(59.4) == "0:59")
        #expect(NoteWriter.formatDuration(2.5) == "0:02")     // Python round(): half to even
        #expect(NoteWriter.formatDuration(3.5) == "0:04")
        #expect(NoteWriter.formatDuration(605) == "10:05")
        #expect(NoteWriter.formatDuration(3725) == "1:02:05")
    }

    @Test func recordedLineMatchesPython() {
        #expect(NoteWriter.recordedLine(localDate(2026, 12, 17, 14, 0)) == "Thursday, December 17, 2026 at 2:00 PM")
        #expect(NoteWriter.recordedLine(localDate(2026, 1, 5, 9, 7)) == "Monday, January 5, 2026 at 9:07 AM")
        #expect(NoteWriter.recordedLine(localDate(2026, 1, 5, 0, 30)) == "Monday, January 5, 2026 at 12:30 AM")
    }

    @Test func sessionStartFromFolderName() throws {
        let base = tempFile("x").deletingLastPathComponent()
        let named = base.appendingPathComponent("2026-12-17_140509", isDirectory: true)
        try FileManager.default.createDirectory(at: named, withIntermediateDirectories: true)
        #expect(NoteWriter.sessionStart(named) == localDate(2026, 12, 17, 14, 5, 9))
        let other = base.appendingPathComponent("something", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        #expect(abs(NoteWriter.sessionStart(other).timeIntervalSinceNow) < 60)
    }

    /// The exact layout pipeline.py 0.3.1 writes.
    @Test func noteLayoutMatches031() {
        let full = NoteWriter.noteText(title: "Weekly Sync", recorded: "Thursday, December 17, 2026 at 2:00 PM",
                                       duration: "1:05", speechModel: "large-v3-turbo-q5_0",
                                       summaryBy: "Ollama `m:1b`", warnings: ["Careful."],
                                       body: "## Summary\nok", transcript: "[00:01] You: hi")
        #expect(full == """
        # Weekly Sync

        - **Recorded:** Thursday, December 17, 2026 at 2:00 PM
        - **Duration:** 1:05
        - **Transcription:** Whisper `large-v3-turbo-q5_0` · **Summary:** Ollama `m:1b`

        > ⚠️ Careful.

        ## Summary
        ok

        ---

        <details>
        <summary>Full transcript</summary>

        [00:01] You: hi

        </details>

        """)
        let bare = NoteWriter.noteText(title: "Meeting transcript", recorded: "R", duration: "0:10",
                                       speechModel: "m", summaryBy: "none", warnings: [], body: "", transcript: "")
        #expect(bare == "# Meeting transcript\n\n- **Recorded:** R\n- **Duration:** 0:10\n- **Transcription:** Whisper `m` · **Summary:** none\n\n")
        let silent = NoteWriter.noAudioText(title: "Meeting (no audio)", recorded: "R", duration: "0:10",
                                            warnings: ["a", "b"])
        #expect(silent == "# Meeting (no audio)\n\n- **Recorded:** R\n- **Duration:** 0:10\n\n> ⚠️ a\n> ⚠️ b\n")
    }
}
