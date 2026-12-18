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
        let before = try f.text(one)
        _ = try await f.store.refresh()
        f.organizer.error = OllamaError.unreachable("http://x")
        await #expect(throws: OllamaError.unreachable("http://x")) { _ = try await f.store.organizeAll { _, _ in } }
        #expect(try f.text(one) == before)
        let backups = try FileManager.default.contentsOfDirectory(atPath: f.settings.backupsDir.path)
        #expect(backups.count == 1)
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
