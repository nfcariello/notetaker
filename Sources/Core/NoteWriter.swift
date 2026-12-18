import Foundation

/// File names, layout and safe writing for notes (ported from pipeline.py 0.3.1).
enum NoteWriter {
    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    /// "2026-12-17 1400 <title>.md", with characters that break paths replaced.
    static func filename(startedAt: Date, title: String) -> String {
        var safe = title.replacingOccurrences(of: "[/:\\\\\\n\\r\\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        safe = String(safe.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).prefix(80))
        if safe.isEmpty { safe = "Meeting" }
        return "\(formatter("yyyy-MM-dd HHmm").string(from: startedAt)) \(safe).md"
    }

    /// `url`, or "<stem> (2).md", "(3)"… when that name is taken.
    static func uniqueURL(_ url: URL) -> URL {
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var candidate = url, n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent()
                .appendingPathComponent("\(stem) (\(n))" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        return candidate
    }

    /// Writes to "<name>.tmp" first, then renames over the target, so a note is never half-written.
    static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingPathExtension().appendingPathExtension(url.pathExtension + ".tmp")
        try Data(text.utf8).write(to: temporary)
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    /// "m:ss", or "h:mm:ss" from one hour on (seconds rounded half to even, like Python).
    static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.toNearestOrEven))
        let hours = total / 3600, minutes = total % 3600 / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs)
                         : String(format: "%d:%02d", minutes, secs)
    }

    /// "Thursday, December 17, 2026 at 2:00 PM".
    static func recordedLine(_ date: Date) -> String {
        formatter("EEEE, MMMM d, yyyy 'at' h:mm a").string(from: date)
    }

    /// When a session started: from its folder name (yyyy-MM-dd_HHmmss), else the folder's date.
    static func sessionStart(_ dir: URL) -> Date {
        let parser = formatter("yyyy-MM-dd_HHmmss")
        parser.isLenient = false
        if let date = parser.date(from: dir.lastPathComponent) { return date }
        let modified = (try? FileManager.default.attributesOfItem(atPath: dir.path))?[.modificationDate] as? Date
        return modified ?? Date()
    }

    static func noteText(title: String, recorded: String, duration: String, speechModel: String,
                         summaryBy: String, warnings: [String], body: String, transcript: String) -> String {
        var parts = [
            "# \(title)\n",
            "- **Recorded:** \(recorded)",
            "- **Duration:** \(duration)",
            "- **Transcription:** Whisper `\(speechModel)` · **Summary:** \(summaryBy)\n",
        ]
        if !warnings.isEmpty { parts.append(warnings.map { "> ⚠️ \($0)" }.joined(separator: "\n") + "\n") }
        if !body.isEmpty { parts.append(body + "\n") }
        if !transcript.isEmpty {
            parts.append("---\n\n<details>\n<summary>Full transcript</summary>\n\n" + transcript + "\n\n</details>")
        }
        return parts.joined(separator: "\n") + "\n"
    }

    static func noAudioText(title: String, recorded: String, duration: String, warnings: [String]) -> String {
        "# \(title)\n\n- **Recorded:** \(recorded)\n- **Duration:** \(duration)\n\n"
            + warnings.map { "> ⚠️ \($0)" }.joined(separator: "\n") + "\n"
    }
}
