import CryptoKit
import Foundation

/// A checklist line: `- [ ] <task> — <owner> · due <YYYY-MM-DD>`. Owner and due date
/// are optional, and lines people typed by hand are read too.
struct ActionItem: Equatable {
    var line: Int            // 0-based line index in the note's text
    var done: Bool
    var task: String
    var owner: String?
    var due: String?         // "yyyy-MM-dd"

    private static let pattern = try! NSRegularExpression(pattern: #"^\s*[-*+][ \t]+\[( |x|X)\] (.+)$"#)
    private static let duePattern = try! NSRegularExpression(pattern: #" · due (\d{4}-\d{2}-\d{2})$"#)

    static func parse(_ line: String, at index: Int) -> ActionItem? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = pattern.firstMatch(in: line, range: range),
              let mark = Range(match.range(at: 1), in: line),
              let restRange = Range(match.range(at: 2), in: line) else { return nil }
        var rest = String(line[restRange]).trimmingCharacters(in: .whitespaces)
        var due: String?
        if let dueMatch = duePattern.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)),
           let dateRange = Range(dueMatch.range(at: 1), in: rest), isDate(String(rest[dateRange])),
           let whole = Range(dueMatch.range, in: rest) {
            due = String(rest[dateRange])
            rest = String(rest[..<whole.lowerBound])
        }
        var owner: String?
        if let separator = rest.range(of: " — ", options: .backwards) {
            // "— Priya (by tomorrow)": the owner is the name; the bracketed note stays in the line.
            let candidate = rest[separator.upperBound...]
                .replacingOccurrences(of: #"\s*\([^()]*\)\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            let words = candidate.split(whereSeparator: \.isWhitespace).count
            if (1...5).contains(words) {
                owner = candidate
                rest = String(rest[..<separator.lowerBound])
            }
        }
        let task = rest.trimmingCharacters(in: .whitespaces)
        guard !task.isEmpty else { return nil }
        return ActionItem(line: index, done: line[mark] != " ", task: task, owner: owner, due: due)
    }

    static func format(task: String, owner: String?, due: String?, done: Bool) -> String {
        var line = (done ? "- [x] " : "- [ ] ") + task
        if let owner, !owner.isEmpty { line += " — \(owner)" }
        if let due, !due.isEmpty { line += " · due \(due)" }
        return line
    }

    /// A real calendar date in yyyy-MM-dd form.
    static func isDate(_ text: String) -> Bool {
        NoteDocument.dayFormatter.date(from: text) != nil
    }
}

/// A note file as NoteTaker reads it: its properties block, the parts of its body the
/// Library shows and indexes, and targeted edits that leave everything else alone.
struct NoteDocument {
    let text: String
    let block: Frontmatter.Parsed
    let properties: NoteProperties?
    let title: String
    let date: Date?
    let durationMin: Int?
    let summary: String

    /// A note NoteTaker made (it has the Recorded line) that has no properties yet and has
    /// a summary or transcript to read: what Organize Older Notes takes.
    var isOrganizable: Bool {
        properties == nil && (!summary.isEmpty || !transcript.isEmpty)
            && body.components(separatedBy: "\n").contains { $0.hasPrefix("- **Recorded:**") }
    }
    let body: String
    let transcript: String
    let actionItems: [ActionItem]

    /// Lines [bodyStart, transcriptStart) of `text` hold the body; the rest is the block or transcript.
    let bodyStart: Int
    let transcriptStart: Int

    static let propertyDateFormatter = posix("yyyy-MM-dd'T'HH:mm")
    static let dayFormatter = posix("yyyy-MM-dd")
    private static let recordedFormatter = posix("EEEE, MMMM d, yyyy 'at' h:mm a")
    private static let fileNameFormatter = posix("yyyy-MM-dd HHmm")

    private static func posix(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        formatter.isLenient = false
        return formatter
    }

    init(text: String, fileName: String) {
        self.text = text
        let (block, bodyText) = Frontmatter.parse(text)
        self.block = block
        if case .valid(let parsed) = block { properties = NoteProperties(parsed) } else { properties = nil }

        let lines = text.components(separatedBy: "\n")
        let start = lines.count - bodyText.components(separatedBy: "\n").count
        let bodyStart = max(0, start)
        self.bodyStart = bodyStart

        // The transcript: the <details> block whose summary is "Full transcript".
        var transcriptLines: [String] = []
        var detailsStart = lines.count
        if let summaryLine = lines.indices.first(where: { $0 >= bodyStart && lines[$0].hasPrefix("<summary>Full transcript") }) {
            detailsStart = lines[bodyStart..<summaryLine].lastIndex(of: "<details>") ?? summaryLine
            let end = lines[summaryLine...].firstIndex(of: "</details>") ?? lines.count
            transcriptLines = Array(lines[(summaryLine + 1)..<max(summaryLine + 1, end)])
        }
        transcriptStart = detailsStart
        transcript = transcriptLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        var bodyLines = Array(lines[bodyStart..<detailsStart])
        while let last = bodyLines.last, last.trimmingCharacters(in: .whitespaces).isEmpty || last == "---" {
            bodyLines.removeLast()
        }
        body = bodyLines.joined(separator: "\n")

        var items: [ActionItem] = []
        for index in bodyStart..<detailsStart {
            if let item = ActionItem.parse(lines[index], at: index) { items.append(item) }
        }
        actionItems = items

        let heading = bodyLines.first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        let stem = fileName.hasSuffix(".md") ? String(fileName.dropLast(3)) : fileName
        if let title = properties?.title, !title.isEmpty {
            self.title = title
        } else if let heading, !heading.isEmpty {
            self.title = heading
        } else {
            self.title = stem
        }

        func metadata(_ label: String) -> String? {
            let prefix = "- **\(label):** "
            return bodyLines.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        if let value = properties?.date, let date = Self.propertyDateFormatter.date(from: value) {
            self.date = date
        } else if let recorded = metadata("Recorded"), let date = Self.recordedFormatter.date(from: recorded) {
            self.date = date
        } else {
            self.date = Self.fileNameFormatter.date(from: String(stem.prefix(15)))
        }

        if let minutes = properties?.durationMin {
            durationMin = minutes
        } else if let duration = metadata("Duration") {
            let parts = duration.split(separator: ":").compactMap { Double($0) }
            let seconds = parts.reduce(0) { $0 * 60 + $1 }
            durationMin = parts.count >= 2 ? Int((seconds / 60).rounded()) : nil
        } else {
            durationMin = nil
        }

        var summaryLines: [String] = []
        if let heading = bodyLines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "## Summary" }) {
            for line in bodyLines[(heading + 1)...] {
                if line.hasPrefix("## ") || line.hasPrefix("# ") { break }
                summaryLines.append(line)
            }
        }
        summary = summaryLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The note with `properties` written into its block (added on top when it has none).
    /// Nil when the existing block can't be read: NoteTaker never rewrites such a note.
    func withProperties(_ properties: NoteProperties) -> String? {
        switch Frontmatter.parse(text) {
        case (.invalid, _):
            return nil
        case (.absent, _):
            var block = Frontmatter(entries: [])
            properties.write(into: &block)
            return block.text + text
        case (.valid(var block), let body):
            properties.write(into: &block)
            return block.text + body
        }
    }

    /// The note with one checkbox set. The item is looked for at `line`, then at the
    /// nearest line within 50 with the same task (lines added or removed elsewhere).
    func withAction(line: Int, expecting task: String, done: Bool) -> String? {
        var lines = text.components(separatedBy: "\n")
        let range = bodyStart..<min(transcriptStart, lines.count)
        func matches(_ index: Int) -> Bool {
            range.contains(index) && ActionItem.parse(lines[index], at: index)?.task == task
        }
        var target: Int?
        if matches(line) {
            target = line
        } else {
            for offset in 1...50 {
                if matches(line - offset) { target = line - offset; break }
                if matches(line + offset) { target = line + offset; break }
            }
        }
        guard let target, let box = lines[target].range(of: #"\[( |x|X)\]"#, options: .regularExpression) else {
            return nil
        }
        lines[target].replaceSubrange(box, with: done ? "[x]" : "[ ]")
        return lines.joined(separator: "\n")
    }
}

enum NoteEditError: LocalizedError, Equatable {
    case changedElsewhere(String)
    case invalidProperties(String)

    var errorDescription: String? {
        switch self {
        case .changedElsewhere(let name):
            return "\(name) changed in another app while NoteTaker was editing it, so nothing was changed. Try again."
        case .invalidProperties(let name):
            return "The properties at the top of \(name) can't be read, so NoteTaker won't change them. Fix them in an editor."
        }
    }
}

/// Reading and safely rewriting note files.
enum NoteFile {
    struct Snapshot: Equatable {
        let text: String     // "\n" line endings
        let hash: String
        let crlf: Bool
        /// The file starts with a UTF-8 byte order mark (kept out of `text`, written back).
        var bom = false
    }

    static func read(_ url: URL) throws -> Snapshot {
        let data = try Data(contentsOf: url)
        guard var raw = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: url.path])
        }
        let bom = data.starts(with: [0xEF, 0xBB, 0xBF])  // decoding may or may not keep it in `raw`
        if raw.unicodeScalars.first == "\u{FEFF}" { raw = String(raw.unicodeScalars.dropFirst()) }
        let crlf = raw.contains("\r\n")
        let text = crlf ? raw.replacingOccurrences(of: "\r\n", with: "\n") : raw
        return Snapshot(text: text, hash: hash(text), crlf: crlf, bom: bom)
    }

    /// Applies `change` to the file's current text and writes the result. If the file
    /// changes again before the write lands, the change is applied to the new text
    /// (up to three tries). `change` returning nil means "can't apply": nothing is written.
    /// The new text replaces the file atomically but keeps what belongs to the file: its
    /// creation date, permissions and extended attributes (Finder tags…), and a symlink
    /// stays a symlink (the file it points to is the one updated).
    @discardableResult
    static func update(_ url: URL, _ change: (String) -> String?) throws -> Snapshot {
        let name = url.lastPathComponent
        let file = url.resolvingSymlinksInPath()
        for _ in 0..<3 {
            let snapshot = try read(file)
            guard let updated = change(snapshot.text) else { throw NoteEditError.changedElsewhere(name) }
            if updated == snapshot.text { return snapshot }
            let lines = snapshot.crlf ? updated.replacingOccurrences(of: "\n", with: "\r\n") : updated
            let output = snapshot.bom ? "\u{FEFF}" + lines : lines
            let temporary = try writeTemporary(output, beside: file)
            if let created = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.creationDate] as? Date {
                try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: temporary.path)
            }
            guard try read(file).hash == snapshot.hash else {
                try? FileManager.default.removeItem(at: temporary)
                continue
            }
            guard rename(temporary.path, file.path) == 0 else {
                let code = errno
                try? FileManager.default.removeItem(at: temporary)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            return Snapshot(text: updated, hash: hash(updated), crlf: snapshot.crlf, bom: snapshot.bom)
        }
        throw NoteEditError.changedElsewhere(name)
    }

    /// Writes `text` to a new file next to `file`, named unpredictably and created
    /// exclusively (never through an existing file or link), with `file`'s permissions
    /// and extended attributes.
    private static func writeTemporary(_ text: String, beside file: URL) throws -> URL {
        let temporary = file.deletingLastPathComponent()
            .appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).notetaker-tmp")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(text.utf8))
            let source = open(file.path, O_RDONLY | O_NOFOLLOW)
            if source >= 0 {
                fcopyfile(source, fd, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_SECURITY))
                close(source)
            }
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return temporary
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
