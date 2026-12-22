import Foundation
import Testing

struct LibraryFixture {
    let home: TempHome
    let settings: Settings
    let notes: URL
    let organizer = FakeOrganizer()
    let store: LibraryStore

    init() throws {
        var home = try TempHome()
        home.environment["NOTETAKER_NOTES_DIR"] = home.url.appendingPathComponent("Notes").path
        self.home = home
        settings = try Settings.load(environment: home.environment)
        notes = settings.notesDir
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        store = try LibraryStore(settings: settings, organizer: organizer)
    }

    @discardableResult
    func add(_ text: String, _ name: String) throws -> String {
        try writeNote(text, name, in: notes).path
    }

    func text(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }
}

@Suite struct LibraryStoreTests {
    @Test func editAddsTagAndReindexes() async throws {
        let f = try LibraryFixture()
        let path = try f.add(organizedNote(title: "One", tags: ["budget"]), "one.md")
        _ = try await f.store.refresh()
        try await f.store.edit(path: path, .add(.tag, "#Hiring"))
        #expect(try f.text(path).contains("tags:\n  - budget\n  - hiring\n"))
        #expect(try await f.store.facets(.tag).map(\.value) == ["budget", "hiring"])
        #expect(try await f.store.notes(.all).count == 1)
        #expect(try await f.store.refresh() == SyncReport(unchanged: 1))
    }

    @Test func editOnUnorganizedNoteCreatesProperties() async throws {
        let f = try LibraryFixture()
        let plain = version04Note()
        let path = try f.add(plain, "2026-12-17 1400 Weekly sync.md")
        _ = try await f.store.refresh()
        try await f.store.edit(path: path, .add(.person, "Alex Kim"))
        let text = try f.text(path)
        #expect(text.hasPrefix("---\ntitle: Weekly sync\ndate: 2026-12-17T14:00\nduration_min: 32\ntype: Other\npeople:\n  - Alex Kim\n"))
        #expect(text.contains("status: review\nnotetaker: 1\n---\n"))
        #expect(Frontmatter.parse(text).body == plain)
    }

    @Test func looksGoodSetsDone() async throws {
        let f = try LibraryFixture()
        let path = try f.add(organizedNote(title: "One"), "one.md")
        try f.add(organizedNote(title: "Two"), "two.md")
        _ = try await f.store.refresh()
        #expect(try await f.store.counts().review == 2)
        try await f.store.edit(path: path, .setStatus(.done))
        #expect(try await f.store.counts().review == 1)
        #expect(try f.text(path).contains("status: done\n"))
    }

    @Test func setActionTicksFileAndIndex() async throws {
        let f = try LibraryFixture()
        let path = try f.add(organizedNote(title: "One"), "one.md")
        _ = try await f.store.refresh()
        let item = try #require(try await f.store.actions(includeDone: false).first)
        #expect(item.task == "Write it up")
        try await f.store.setAction(path: path, line: item.line, task: item.task, done: true)
        #expect(try f.text(path).contains("- [x] Write it up — You"))
        #expect(try await f.store.actions(includeDone: false).isEmpty)
        #expect(try await f.store.counts().openActions == 0)
    }

    @Test func renameMergesAcrossNotesAndAddsAlias() async throws {
        let f = try LibraryFixture()
        try f.add(organizedNote(title: "One", people: ["Sam"]), "1.md")
        try f.add(organizedNote(title: "Two", people: ["Sam", "Alex Kim"]), "2.md")
        try f.add(organizedNote(title: "Three", people: ["Samantha Ortiz"]), "3.md")
        _ = try await f.store.refresh()
        let changed = try await f.store.rename(.person, from: "Sam", to: "Samantha Ortiz")
        #expect(changed == 2)
        #expect(try await f.store.facets(.person) == [ValueCount("Samantha Ortiz", 3), ValueCount("Alex Kim", 1)])
        #expect(try Vocabulary.load(notesDir: f.notes).people["Samantha Ortiz"] == ["Sam"])
    }

    @Test func rejectRemovesAndDismisses() async throws {
        let f = try LibraryFixture()
        let path = try f.add(organizedNote(title: "One", tags: ["budget", "misc"]), "one.md")
        _ = try await f.store.refresh()
        try await f.store.reject(.tag, "misc", path: path)
        #expect(!(try f.text(path).contains("misc")))
        #expect(try Vocabulary.load(notesDir: f.notes).isDismissed("misc", .tag))
    }

    @Test func newValuesAndMergeHint() async throws {
        let f = try LibraryFixture()
        try f.add(organizedNote(title: "A", tags: ["budget"]), "a.md")
        let b = try f.add(organizedNote(title: "B", tags: ["budgets", "hiring"]), "b.md")
        _ = try await f.store.refresh()
        let detail = try await f.store.detail(path: b)
        #expect(detail.newValues[.tag] == ["budgets": "budget", "hiring": ""])
        #expect(detail.summary.title == "B")
        #expect(detail.document.properties?.tags == ["budgets", "hiring"])
    }

    @Test func organizeWritesPropertiesOnly() async throws {
        let f = try LibraryFixture()
        let plain = version04Note()
        let path = try f.add(plain, "2026-12-17 1400 Weekly sync.md")
        _ = try await f.store.refresh()
        f.organizer.extraction.actions = [ActionDetail(index: 1, owner: "Sam Ortiz", due: "2026-12-19")]
        try await f.store.organize(path: path)
        let text = try f.text(path)
        #expect(Frontmatter.parse(text).body == plain)
        let properties = try #require(NoteDocument(text: text, fileName: "n.md").properties)
        #expect(properties.type == "Team meeting" && properties.people == ["Alex Kim"] && properties.tags == ["budget"])
        #expect(properties.title == "Weekly sync" && properties.date == "2026-12-17T14:00" && properties.status == .review)
        #expect(f.organizer.inputs.first?.notes.hasPrefix("## Summary") == true)
        #expect(try await f.store.counts().unorganized == 0)
    }

    @Test func organizeAllBacksUpFirst() async throws {
        let f = try LibraryFixture()
        let one = try f.add(version04Note(title: "One"), "one.md")
        let two = try f.add(version04Note(title: "Two"), "two.md")
        let done = try f.add(organizedNote(title: "Done"), "done.md")
        let originals = [try f.text(one), try f.text(two)]
        let doneBefore = try f.text(done)
        _ = try await f.store.refresh()
        let report = try await f.store.organizeAll { _, _ in }
        #expect(report.organized == 2 && report.failed.isEmpty)
        let backup = try #require(report.backup)
        #expect(backup.deletingLastPathComponent().standardizedFileURL == f.settings.backupsDir.standardizedFileURL)
        #expect(try String(contentsOf: backup.appendingPathComponent("one.md"), encoding: .utf8) == originals[0])
        #expect(try String(contentsOf: backup.appendingPathComponent("two.md"), encoding: .utf8) == originals[1])
        #expect(!FileManager.default.fileExists(atPath: backup.appendingPathComponent("done.md").path))
        #expect(try f.text(done) == doneBefore)
        #expect(try f.text(one).hasPrefix("---\n"))
    }

    @Test func organizeAllStopsWhenOllamaUnreachable() async throws {
        let f = try LibraryFixture()
        let one = try f.add(version04Note(title: "One"), "one.md")
        let two = try f.add(version04Note(title: "Two"), "two.md")
        let secondBefore = try f.text(two)
        _ = try await f.store.refresh()
        f.organizer.error = OllamaError.unreachable("http://x")
        f.organizer.errorFromCall = 2
        let report = try await f.store.organizeAll { _, _ in }
        #expect(report.organized == 1 && report.failed.isEmpty)
        #expect(report.stopped == OllamaError.unreachable("http://x").localizedDescription)
        #expect(report.backup != nil)
        #expect(try f.text(one).hasPrefix("---\n"))
        #expect(try f.text(two) == secondBefore)
        let backups = try FileManager.default.contentsOfDirectory(atPath: f.settings.backupsDir.path)
        #expect(backups.count == 1)
    }

    static let foreignNote = "---\ntags: [work, urgent]\ndate: 2024-05-01\nstatus: draft\n---\n# Idea\n\nSome thoughts about the launch.\n"

    @Test func organizeKeepsForeignProperties() async throws {
        let f = try LibraryFixture()
        let path = try f.add(Self.foreignNote, "idea.md")
        _ = try await f.store.refresh()
        try await f.store.organize(path: path)
        let text = try f.text(path)
        guard case .valid(let block) = Frontmatter.parse(text).block else { Issue.record("invalid: \(text)"); return }
        #expect(block.list("tags") == ["work", "urgent", "budget"])
        #expect(block.scalar("date") == "2024-05-01")
        #expect(block.scalar("status") == "draft")
        #expect(block.list("people") == ["Alex Kim"] && block.scalar("notetaker") == "1")
        #expect(f.organizer.inputs.first?.notes.contains("Some thoughts about the launch.") == true)
        #expect(Frontmatter.parse(text).body == "# Idea\n\nSome thoughts about the launch.\n")
        #expect(try await f.store.counts().review == 0)  // its own status isn't NoteTaker's review
    }

    @Test func editsOnForeignBlockKeepValues() async throws {
        let f = try LibraryFixture()
        let path = try f.add(Self.foreignNote, "idea.md")
        _ = try await f.store.refresh()
        try await f.store.edit(path: path, .add(.tag, "hiring"))
        guard case .valid(let added) = Frontmatter.parse(try f.text(path)).block else { Issue.record("invalid"); return }
        #expect(added.list("tags") == ["work", "urgent", "hiring"])
        #expect(added.scalar("date") == "2024-05-01" && added.scalar("status") == "draft")
        try await f.store.edit(path: path, .remove(.tag, "urgent"))
        guard case .valid(let removed) = Frontmatter.parse(try f.text(path)).block else { Issue.record("invalid"); return }
        #expect(removed.list("tags") == ["work", "hiring"])
        try await f.store.edit(path: path, .setStatus(.done))
        guard case .valid(let reviewed) = Frontmatter.parse(try f.text(path)).block else { Issue.record("invalid"); return }
        #expect(reviewed.scalar("status") == "done")
    }

    @Test func organizeAllOnlyTouchesNoteTakerNotesWithText() async throws {
        let f = try LibraryFixture()
        let older = try f.add(version04Note(title: "One"), "one.md")
        let foreign = try f.add(Self.foreignNote, "idea.md")
        let empty = try f.add(NoteWriter.noAudioText(title: "Meeting (no audio)", recorded: "Thursday, 17 December 2026 at 14:00",
                                                     duration: "0:05", warnings: ["No audio was recorded."]), "empty.md")
        let foreignBefore = try f.text(foreign), emptyBefore = try f.text(empty)
        _ = try await f.store.refresh()
        #expect(try await f.store.counts().unorganized == 1)
        let report = try await f.store.organizeAll { _, _ in }
        #expect(report.organized == 1 && report.failed.isEmpty && f.organizer.inputs.count == 1)
        #expect(try f.text(older).hasPrefix("---\n"))
        #expect(try f.text(foreign) == foreignBefore && f.text(empty) == emptyBefore)
    }

    @Test func organizeRefusesNoteWithNothingToRead() async throws {
        let f = try LibraryFixture()
        let path = try f.add(NoteWriter.noAudioText(title: "Meeting (no audio)", recorded: "Thursday, 17 December 2026 at 14:00",
                                                    duration: "0:05", warnings: ["No audio was recorded."]), "empty.md")
        _ = try await f.store.refresh()
        await #expect(throws: LibraryError.nothingToOrganize("empty.md")) { try await f.store.organize(path: path) }
        #expect(f.organizer.inputs.isEmpty)
    }

    @Test func secondOrganizeAllIsRefused() async throws {
        let f = try LibraryFixture()
        try f.add(version04Note(title: "One"), "one.md")
        _ = try await f.store.refresh()
        f.organizer.delayNanoseconds = 300_000_000
        let first = Task { try await f.store.organizeAll { _, _ in } }
        try await Task.sleep(nanoseconds: 50_000_000)
        await #expect(throws: LibraryError.alreadyOrganizing) { _ = try await f.store.organizeAll { _, _ in } }
        #expect(try await first.value.organized == 1)
        #expect(f.organizer.inputs.count == 1)
    }

    @Test func invalidBlockNoteIsNeverRewritten() async throws {
        let f = try LibraryFixture()
        let path = try f.add("---\ntags: [unclosed\nnotetaker: 1\n---\n" + version04Note(), "bad.md")
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        _ = try await f.store.refresh()
        await #expect(throws: NoteEditError.invalidProperties("bad.md")) { try await f.store.edit(path: path, .add(.tag, "x")) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before)
        #expect(try await f.store.notes(.all).first?.parseError == true)
    }
}
