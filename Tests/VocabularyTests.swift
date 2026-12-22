import Foundation
import Testing

@Suite struct VocabularyTests {
    @Test func loadMissingIsEmpty() throws {
        let vocabulary = try Vocabulary.load(notesDir: try tempFolder())
        #expect(vocabulary == .empty)
        #expect(vocabulary.types == Vocabulary.defaultTypes)
        #expect(Vocabulary.defaultTypes == ["Interview", "1:1", "Team meeting", "Class", "Call", "Other"])
    }

    @Test func saveLoadRoundTrip() throws {
        let dir = try tempFolder()
        var vocabulary = Vocabulary.empty
        vocabulary.people = ["Samantha Ortiz": ["Sam"]]
        vocabulary.dismiss("misc", .tag)
        try vocabulary.save(notesDir: dir)
        #expect(Vocabulary.fileURL(notesDir: dir) == dir.appendingPathComponent(".notetaker/vocabulary.json"))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".notetaker/vocabulary.json").path))
        #expect(try Vocabulary.load(notesDir: dir) == vocabulary)
    }

    @Test func corruptFileThrows() throws {
        let dir = try tempFolder()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".notetaker"), withIntermediateDirectories: true)
        try "{".write(to: Vocabulary.fileURL(notesDir: dir), atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try Vocabulary.load(notesDir: dir) }
    }

    @Test func canonicalUsesAliasesIgnoringCase() {
        var vocabulary = Vocabulary.empty
        vocabulary.people = ["Samantha Ortiz": ["Sam"]]
        #expect(vocabulary.canonical("sam", .person) == "Samantha Ortiz")
        #expect(vocabulary.canonical("samantha ortiz", .person) == "Samantha Ortiz")
        #expect(vocabulary.canonical(" Alex Kim ", .person) == "Alex Kim")
    }

    @Test func tagsNormalize() {
        #expect(Vocabulary.empty.canonical("#Q4 Planning", .tag) == "q4-planning")
        #expect(Vocabulary.empty.canonical("road_map", .tag) == "road-map")
    }

    @Test func typeOutsideListIsOther() {
        #expect(Vocabulary.empty.canonical("team meeting", .type) == "Team meeting")
        #expect(Vocabulary.empty.canonical("standup", .type) == "Other")
    }

    @Test func aliasMovesAliases() {
        var vocabulary = Vocabulary.empty
        vocabulary.people = ["Sam O": ["Sammy"]]
        vocabulary.alias("Sam O", to: "Samantha Ortiz", .person)
        #expect(vocabulary.people == ["Samantha Ortiz": ["Sam O", "Sammy"]])
    }

    @Test func dismissIsPerKind() {
        var vocabulary = Vocabulary.empty
        vocabulary.dismiss("misc", .tag)
        #expect(vocabulary.isDismissed("MISC", .tag))
        #expect(!vocabulary.isDismissed("misc", .project))
    }

    @Test func similarFindsPluralsAndTypos() {
        #expect(Vocabulary.similar("budgets", in: ["budget", "hiring"]) == "budget")
        #expect(Vocabulary.similar("hirng", in: ["hiring"]) == "hiring")
        #expect(Vocabulary.similar("ui", in: ["ai"]) == nil)
        #expect(Vocabulary.similar("budget", in: ["budget"]) == nil)
    }

    @Test func aliasToAnAliasUsesItsCanonicalName() {
        var vocabulary = Vocabulary.empty
        vocabulary.people = ["Priya Nair": ["Priya"]]
        vocabulary.alias("P. Nair", to: "Priya", .person)
        #expect(vocabulary.people == ["Priya Nair": ["Priya", "P. Nair"]])
        for _ in 0..<20 {
            #expect(vocabulary.canonical("Priya", .person) == "Priya Nair")
            #expect(vocabulary.canonical("P. Nair", .person) == "Priya Nair")
        }
    }
}
