import Foundation
import SQLite3
import Testing

/// A note as NoteTaker 0.5 writes it: properties on top of a 0.4 note.
func organizedNote(title: String, date: Date = meetingDate, type: String = "Team meeting",
                   people: [String] = [], projects: [String] = [], tags: [String] = [],
                   status: NoteProperties.Status = .review,
                   body: String = "## Summary\nWe met.\n\n## Action Items\n- [ ] Write it up — You",
                   transcript: String = "[00:01] You: hello") -> String {
    let properties = NoteProperties(
        title: title, date: NoteDocument.propertyDateFormatter.string(from: date), durationMin: 30, type: type,
        people: people, projects: projects, tags: tags, summary: "About \(title).", status: status)
    return NoteDocument(text: version04Note(title: title, date: date, body: body, transcript: transcript), fileName: "n.md")
        .withProperties(properties)!
}

@discardableResult
func writeNote(_ text: String, _ name: String, in dir: URL) throws -> URL {
    let url = dir.appendingPathComponent(name)
    try text.write(to: url, atomically: true, encoding: .utf8)
    return url
}

func daysBefore(_ days: Int) -> Date { Calendar.current.date(byAdding: .day, value: -days, to: meetingDate)! }

private struct IndexFixture {
    let dir: URL
    let index: NoteIndex
    let indexURL: URL
    init() throws {
        dir = try tempFolder()
        indexURL = try tempFolder().appendingPathComponent("index.sqlite")
        index = try NoteIndex(url: indexURL)
    }
    @discardableResult
    func add(_ text: String, _ name: String) throws -> URL {
        let url = try writeNote(text, name, in: dir)
        try index.index(fileAt: url)
        return url
    }
}

@Suite struct IndexTests {
    @Test func upsertAndListNewestFirst() throws {
        let f = try IndexFixture()
        try f.add(organizedNote(title: "Older", date: daysBefore(7)), "b.md")
        try f.add(organizedNote(title: "Newer"), "a.md")
        try f.add("# Loose\n\nSome text\n", "loose.md")
        #expect(try f.index.notes(.all).map(\.title) == ["Newer", "Older", "Loose"])
        let newer = try #require(try f.index.notes(.all).first)
        #expect(newer.type == "Team meeting" && newer.status == .review && newer.organized && newer.durationMin == 30)
        #expect(newer.summary == "About Newer.")
        #expect(try f.index.notes(.all).last?.organized == false)
    }

    @Test func filtersByStatusAndFacet() throws {
        let f = try IndexFixture()
        try f.add(organizedNote(title: "One", people: ["Alex Kim"], status: .review), "1.md")
        try f.add(organizedNote(title: "Two", people: ["Alex Kim", "Sam Ortiz"], status: .done), "2.md")
        try f.add(organizedNote(title: "Three", people: ["Sam Ortiz"], status: .done), "3.md")
        #expect(try f.index.notes(.toReview).map(\.title) == ["One"])
        #expect(Set(try f.index.notes(NoteFilter(kind: .person, value: "Alex Kim")).map(\.title)) == ["One", "Two"])
        #expect(try f.index.count(NoteFilter(kind: .person, value: "Sam Ortiz")) == 2)
    }

    @Test func facetCountsAndKnown() throws {
        let f = try IndexFixture()
        try f.add(organizedNote(title: "One", tags: ["budget", "hiring"]), "1.md")
        try f.add(organizedNote(title: "Two", tags: ["budget"]), "2.md")
        #expect(try f.index.facets(.tag) == [ValueCount("budget", 2), ValueCount("hiring", 1)])
        #expect(try f.index.known().tags == [ValueCount("budget", 2), ValueCount("hiring", 1)])
        #expect(try f.index.facets(.type) == [ValueCount("Team meeting", 2)])
    }

    @Test func actionsComeFromBody() throws {
        let f = try IndexFixture()
        try f.add(organizedNote(title: "One", body: "## Action Items\n- [ ] Send the budget — You · due 2026-12-19\n- [x] Book the room"), "1.md")
        let open = try f.index.actions()
        #expect(open.count == 1)
        #expect(open.first?.task == "Send the budget" && open.first?.owner == "You" && open.first?.due == "2026-12-19")
        #expect(open.first?.noteTitle == "One")
        #expect(try f.index.actions(includeDone: true).count == 2)
    }

    @Test func syncAddsUpdatesRemoves() throws {
        let f = try IndexFixture()
        let a = try writeNote(organizedNote(title: "A"), "a.md", in: f.dir)
        try writeNote(organizedNote(title: "B"), "b.md", in: f.dir)
        #expect(try f.index.sync(notesDir: f.dir) == SyncReport(added: 2))
        try organizedNote(title: "A changed").write(to: a, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: a.path)
        #expect(try f.index.sync(notesDir: f.dir) == SyncReport(updated: 1, unchanged: 1))
        #expect(try f.index.notes(.all).map(\.title).contains("A changed"))
        try FileManager.default.removeItem(at: a)
        #expect(try f.index.sync(notesDir: f.dir) == SyncReport(removed: 1, unchanged: 1))
        #expect(try f.index.notes(.all).map(\.title) == ["B"])
    }

    @Test func pathsAreCanonical() throws {
        let f = try IndexFixture()
        let url = try f.add(organizedNote(title: "A"), "a.md")   // indexed by its /var/… path
        #expect(try f.index.sync(notesDir: f.dir) == SyncReport(unchanged: 1))  // listed as /private/var/…
        #expect(try f.index.notes(.all).count == 1)
        try f.index.remove(path: url.path)
        #expect(try f.index.notes(.all).isEmpty)
    }

    @Test func syncSkipsUnreadableAndHidden() throws {
        let f = try IndexFixture()
        try FileManager.default.createDirectory(at: f.dir.appendingPathComponent(".notetaker"), withIntermediateDirectories: true)
        try "{}".write(to: f.dir.appendingPathComponent(".notetaker/vocabulary.json"), atomically: true, encoding: .utf8)
        try writeNote(organizedNote(title: "Hidden"), ".hidden.md", in: f.dir)
        try writeNote("plain text", "notes.txt", in: f.dir)
        try Data([0xFF, 0xFE, 0x00]).write(to: f.dir.appendingPathComponent("bad.md"))
        try writeNote(organizedNote(title: "Good"), "good.md", in: f.dir)
        let report = try f.index.sync(notesDir: f.dir)
        #expect(report.added == 1)
        #expect(report.skipped == ["bad.md"])
        #expect(try f.index.notes(.all).map(\.title) == ["Good"])
    }

    @Test func searchRanksTitleFirst() throws {
        let f = try IndexFixture()
        try f.add(organizedNote(title: "Weekly sync", body: "## Summary\nPlanning.", transcript: "[00:01] You: the budget is tight"), "1.md")
        try f.add(organizedNote(title: "Budget review", body: "## Summary\nNumbers.", transcript: "[00:01] You: hello"), "2.md")
        let hits = try f.index.search("budget")
        #expect(hits.map(\.note.title) == ["Budget review", "Weekly sync"])
        #expect(hits.last?.snippet.lowercased().contains("budget") == true)
    }

    @Test func searchToleratesSyntaxCharacters() throws {
        let f = try IndexFixture()
        try f.add(organizedNote(title: "Budget review", body: "## Summary\nNumbers.", transcript: "x"), "1.md")
        for query in ["\"budget", "budget -hiring", "a:b", "AND", "*", "🙂 budget", "", "NEAR(", "budget OR"] {
            _ = try f.index.search(query)
        }
        #expect(try f.index.search("\"budget").count == 1)
        #expect(try f.index.search("🙂 budget").count == 1)
        #expect(try f.index.search("").isEmpty)
        #expect(try f.index.search("budg").count == 1)
    }

    @Test func schemaMismatchRebuilds() throws {
        let f = try IndexFixture()
        try f.add(organizedNote(title: "A"), "a.md")
        var db: OpaquePointer?
        sqlite3_open(f.indexURL.path, &db)
        sqlite3_exec(db, "UPDATE meta SET value = '0' WHERE key = 'schema_version'", nil, nil, nil)
        sqlite3_close(db)
        let reopened = try NoteIndex(url: f.indexURL)
        #expect(try reopened.notes(.all).isEmpty)
        try reopened.sync(notesDir: f.dir)
        #expect(try reopened.notes(.all).map(\.title) == ["A"])
    }

    @Test func secondConnectionSeesWrites() throws {
        let f = try IndexFixture()
        let other = try NoteIndex(url: f.indexURL)
        try f.add(organizedNote(title: "A"), "a.md")
        #expect(try other.notes(.all).map(\.title) == ["A"])
    }

    @Test func searchRespectsFilter() throws {
        let f = try IndexFixture()
        try f.add(organizedNote(title: "Budget one", people: ["Alex Kim"]), "1.md")
        try f.add(organizedNote(title: "Budget two", people: ["Sam Ortiz"]), "2.md")
        #expect(try f.index.search("budget").count == 2)
        #expect(try f.index.search("budget", filter: NoteFilter(kind: .person, value: "Sam Ortiz")).map(\.note.title) == ["Budget two"])
    }

    @Test func searchFindsBoldBullets() throws {
        let dir = try TempHome().url
        let index = try NoteIndex(url: dir.appendingPathComponent("index.sqlite"))
        let note = organizedNote(title: "Venue").replacingOccurrences(of: "## Summary\n", with: "## Key Points\n- **Venue:** Alex books the Hilton\n\n## Summary\n")
        try index.index(fileAt: try writeNote(note, "venue.md", in: dir))
        #expect(try index.search("Hilton").count == 1)
        #expect(try index.search("Whisper").isEmpty)  // the Transcription line stays out
    }

    @Test func rebuildKeepsOpenConnectionsWorking() throws {
        var home = try TempHome()
        home.environment["NOTETAKER_NOTES_DIR"] = home.url.appendingPathComponent("Notes").path
        let settings = try Settings.load(environment: home.environment)
        try FileManager.default.createDirectory(at: settings.notesDir, withIntermediateDirectories: true)
        _ = try writeNote(organizedNote(title: "One"), "one.md", in: settings.notesDir)
        let library = try NoteIndex(url: settings.indexFile)   // stays open, as the Library's does
        _ = try library.sync(notesDir: settings.notesDir)
        #expect(try Doctor.rebuildIndex(settings: settings) == 1)
        try library.index(fileAt: try writeNote(organizedNote(title: "Two"), "two.md", in: settings.notesDir))
        #expect(try library.count(.all) == 2)
        #expect(try NoteIndex(url: settings.indexFile).count(.all) == 2)
    }
}
