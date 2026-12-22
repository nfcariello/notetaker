import Foundation
import Testing

/// 2026-12-17 14:00, local time.
let meetingDate: Date = {
    var components = DateComponents()
    (components.year, components.month, components.day, components.hour, components.minute) = (2026, 12, 17, 14, 0)
    return Calendar.current.date(from: components)!
}()

/// A note exactly as NoteTaker 0.4.0 writes it.
func version04Note(title: String = "Weekly sync", date: Date = meetingDate,
                   body: String = "## Summary\nWe agreed.\n\n## Action Items\n- [ ] Send the budget — You\n- [ ] Draft the req",
                   transcript: String = "- [ ] not an item\n[00:01] You: hello") -> String {
    NoteWriter.noteText(title: title, recorded: NoteWriter.recordedLine(date), duration: "32:05",
                        speechModel: "medium.en-q5_0", summaryBy: "Ollama `m`", warnings: [],
                        body: body, transcript: transcript)
}

func tempFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("notetaker-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func lines(_ text: String) -> [String] { text.components(separatedBy: "\n") }

@Suite struct NoteDocumentTests {
    @Test func bomNoteGetsOneBlock() throws {
        let dir = try TempHome().url
        let url = try writeNote("\u{FEFF}---\ntags: [x]\n---\n# Notes\n", "bom.md", in: dir)
        try NoteFile.update(url) { text in
            NoteDocument(text: text, fileName: "bom.md").withProperties(sampleProperties)
        }
        let data = try Data(contentsOf: url)
        #expect(data.starts(with: [0xEF, 0xBB, 0xBF, 0x2D, 0x2D, 0x2D]))
        let text = try NoteFile.read(url).text
        #expect(text.components(separatedBy: "---\n").count == 3)  // one block: two fences
        #expect(text.hasSuffix("---\n# Notes\n"))
    }

    @Test func updateKeepsFileMetadata() throws {
        let dir = try TempHome().url
        let url = try writeNote(version04Note(), "meta.md", in: dir)
        let created = Date(timeIntervalSince1970: 1_772_323_200)  // 2026-03-01
        try FileManager.default.setAttributes([.creationDate: created, .posixPermissions: 0o600], ofItemAtPath: url.path)
        let tag = Data("finder-tag-red".utf8)
        _ = tag.withUnsafeBytes { setxattr(url.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, tag.count, 0, 0) }
        try NoteFile.update(url) { $0 + "\nAdded.\n" }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(abs(((attributes[.creationDate] as? Date) ?? .distantPast).timeIntervalSince(created)) < 1)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        var buffer = [UInt8](repeating: 0, count: 64)
        let length = getxattr(url.path, "com.apple.metadata:_kMDItemUserTags", &buffer, buffer.count, 0, 0)
        #expect(length == tag.count && Data(buffer.prefix(max(0, length))) == tag)
        #expect(try String(contentsOf: url, encoding: .utf8).hasSuffix("Added.\n"))
    }

    @Test func updateNeverWritesThroughAPlantedLink() throws {
        let dir = try TempHome().url
        let url = try writeNote(version04Note(), "note.md", in: dir)
        let victim = try writeNote("keep me\n", "victim.txt", in: dir)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(".note.md.notetaker-tmp"),
                                                   withDestinationURL: victim)
        try NoteFile.update(url) { $0 + "\nAdded.\n" }
        #expect(try String(contentsOf: victim, encoding: .utf8) == "keep me\n")
        #expect(try String(contentsOf: url, encoding: .utf8).hasSuffix("Added.\n"))
    }

    @Test func updateThroughSymlinkKeepsLink() throws {
        let dir = try TempHome().url
        let target = try writeNote(version04Note(), "real.md", in: dir)
        let link = dir.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try NoteFile.update(link) { $0 + "\nAdded.\n" }
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8).hasSuffix("Added.\n"))
    }

    @Test func parsesActionItemVariants() throws {
        let a = try #require(ActionItem.parse("- [ ] Send the budget — You · due 2026-12-19", at: 3))
        #expect(a == ActionItem(line: 3, done: false, task: "Send the budget", owner: "You", due: "2026-12-19"))
        let b = try #require(ActionItem.parse("- [x] Book the room", at: 0))
        #expect(b.done && b.task == "Book the room" && b.owner == nil && b.due == nil)
        #expect(ActionItem.parse("* [ ] Call the vendor — Sam Ortiz", at: 0)?.owner == "Sam Ortiz")
        let c = try #require(ActionItem.parse("- [ ] Fix the A — B test — Priya Nair", at: 0))
        #expect(c.task == "Fix the A — B test" && c.owner == "Priya Nair")
        let d = try #require(ActionItem.parse("- [ ] Ship it · due next week", at: 0))
        #expect(d.task == "Ship it · due next week" && d.due == nil)
        #expect(ActionItem.parse("- not a task", at: 0) == nil)
    }

    @Test func wideAndPlusBulletsAreActionItems() throws {
        // Models often write "*   [ ]" (Markdown allows any spacing, and "+" bullets).
        let note = "# T\n\n## Action Items\n*   [ ] Check the cost — Sam Ortiz\n+ [x] Send the slides\n-\t[ ] Book the room\n"
        let doc = NoteDocument(text: note, fileName: "n.md")
        #expect(doc.actionItems.map(\.task) == ["Check the cost", "Send the slides", "Book the room"])
        #expect(doc.actionItems.map(\.done) == [false, true, false])
        #expect(doc.actionItems.first?.owner == "Sam Ortiz")
        let item = try #require(doc.actionItems.first)
        let ticked = try #require(doc.withAction(line: item.line, expecting: item.task, done: true))
        #expect(ticked.contains("*   [x] Check the cost — Sam Ortiz\n"))
    }

    @Test func ownerDropsTrailingNote() throws {
        let item = try #require(ActionItem.parse("- [ ] Share the mock-ups — Priya Nair (by tomorrow morning) · due 2026-12-19", at: 0))
        #expect(item.task == "Share the mock-ups" && item.owner == "Priya Nair" && item.due == "2026-12-19")
        #expect(ActionItem.parse("- [ ] Submit the build — Speaker 1 (by Monday)", at: 0)?.owner == "Speaker 1")
    }

    @Test func formatRoundTrips() throws {
        let line = ActionItem.format(task: "Send the budget", owner: "You", due: "2026-12-19", done: false)
        #expect(line == "- [ ] Send the budget — You · due 2026-12-19")
        let parsed = try #require(ActionItem.parse(line, at: 0))
        #expect(parsed.task == "Send the budget" && parsed.owner == "You" && parsed.due == "2026-12-19" && !parsed.done)
    }

    @Test func readsVersion04Note() throws {
        let text = version04Note()
        let doc = NoteDocument(text: text, fileName: "2026-12-17 1400 Weekly sync.md")
        #expect(doc.title == "Weekly sync")
        #expect(doc.date == meetingDate)
        #expect(doc.durationMin == 32)
        #expect(doc.summary == "We agreed.")
        #expect(doc.properties == nil)
        #expect(doc.block == .absent)
        let line = try #require(lines(text).firstIndex(of: "- [ ] Send the budget — You"))
        #expect(doc.actionItems.map(\.line) == [line, line + 1])
        #expect(doc.actionItems.first?.owner == "You")
        #expect(doc.transcript.contains("not an item"))
        #expect(!doc.body.contains("not an item"))
    }

    @Test func readsOrganizedNote() {
        let other = Calendar.current.date(byAdding: .day, value: -3, to: meetingDate)!
        let text = samplePropertiesText + version04Note(title: "Other title", date: other)
        let doc = NoteDocument(text: text, fileName: "x.md")
        #expect(doc.title == "Weekly sync")
        #expect(doc.date == meetingDate)
        #expect(doc.durationMin == 32)
        #expect(doc.properties == sampleProperties)
    }

    @Test func withPropertiesKeepsBodyBytes() throws {
        let plain = version04Note()
        let added = try #require(NoteDocument(text: plain, fileName: "n.md").withProperties(sampleProperties))
        #expect(added == samplePropertiesText + plain)

        var changed = sampleProperties
        changed.tags = ["hiring"]
        changed.status = .done
        let updated = try #require(NoteDocument(text: added, fileName: "n.md").withProperties(changed))
        #expect(updated.hasSuffix("---\n" + plain))
        #expect(Frontmatter.parse(updated).body == plain)
        #expect(updated.contains("tags:\n  - hiring\n") && updated.contains("status: done\n"))
    }

    @Test func withPropertiesRefusesInvalidBlock() {
        let text = "---\ntags: [unclosed\nnotetaker: 1\n---\n" + version04Note()
        #expect(NoteDocument(text: text, fileName: "n.md").withProperties(sampleProperties) == nil)
    }

    @Test func withActionTicksOnlyThatLine() throws {
        let text = version04Note()
        let doc = NoteDocument(text: text, fileName: "n.md")
        let item = try #require(doc.actionItems.first)
        let ticked = try #require(doc.withAction(line: item.line, expecting: item.task, done: true))
        let before = lines(text), after = lines(ticked)
        #expect(before.count == after.count)
        for index in before.indices where index != item.line { #expect(before[index] == after[index]) }
        #expect(after[item.line] == "- [x] Send the budget — You")
        let unticked = NoteDocument(text: ticked, fileName: "n.md").withAction(line: item.line, expecting: item.task, done: false)
        #expect(unticked == text)
    }

    @Test func withActionFollowsMovedLine() throws {
        let text = version04Note()
        let line = try #require(NoteDocument(text: text, fileName: "n.md").actionItems.first?.line)
        var shifted = lines(text)
        shifted.insert("Added one", at: 2)
        shifted.insert("Added two", at: 2)
        let moved = NoteDocument(text: shifted.joined(separator: "\n"), fileName: "n.md")
        let ticked = try #require(moved.withAction(line: line, expecting: "Send the budget", done: true))
        #expect(lines(ticked)[line + 2] == "- [x] Send the budget — You")

        let gone = NoteDocument(text: text.replacingOccurrences(of: "- [ ] Send the budget — You\n", with: ""),
                                fileName: "n.md")
        #expect(gone.withAction(line: line, expecting: "Send the budget", done: true) == nil)
    }

    @Test func updateReappliesToFreshText() throws {
        let folder = try tempFolder()
        let url = folder.appendingPathComponent("n.md")
        let text = version04Note()
        try text.write(to: url, atomically: true, encoding: .utf8)
        let line = try #require(NoteDocument(text: try NoteFile.read(url).text, fileName: "n.md").actionItems.first?.line)

        try ("Edited elsewhere\n" + text).write(to: url, atomically: true, encoding: .utf8)
        try NoteFile.update(url) { NoteDocument(text: $0, fileName: "n.md").withAction(line: line, expecting: "Send the budget", done: true) }

        let result = try String(contentsOf: url, encoding: .utf8)
        #expect(result.hasPrefix("Edited elsewhere\n"))
        #expect(result.contains("- [x] Send the budget — You"))
        #expect(result.contains("- [ ] Draft the req"))
    }

    @Test func updateThrowsWhenChangeGivesUp() throws {
        let folder = try tempFolder()
        let url = folder.appendingPathComponent("n.md")
        try version04Note().write(to: url, atomically: true, encoding: .utf8)
        let before = try Data(contentsOf: url)
        #expect(throws: NoteEditError.changedElsewhere("n.md")) { try NoteFile.update(url) { _ in nil } }
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func crlfNoteKeepsLineEndings() throws {
        let folder = try tempFolder()
        let url = folder.appendingPathComponent("n.md")
        let crlf = version04Note().replacingOccurrences(of: "\n", with: "\r\n")
        try crlf.write(to: url, atomically: true, encoding: .utf8)
        let snapshot = try NoteFile.read(url)
        #expect(snapshot.crlf && !snapshot.text.contains("\r"))
        let line = try #require(NoteDocument(text: snapshot.text, fileName: "n.md").actionItems.first?.line)
        try NoteFile.update(url) { NoteDocument(text: $0, fileName: "n.md").withAction(line: line, expecting: "Send the budget", done: true) }
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(raw.contains("- [x] Send the budget — You\r\n"))
        #expect(!raw.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
    }

    @Test func updateLeavesNoTempFiles() throws {
        let folder = try tempFolder()
        let url = folder.appendingPathComponent("n.md")
        try version04Note().write(to: url, atomically: true, encoding: .utf8)
        try NoteFile.update(url) { NoteDocument(text: $0, fileName: "n.md").withProperties(sampleProperties) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["n.md"])
    }
}
