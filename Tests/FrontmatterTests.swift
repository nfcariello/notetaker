import Foundation
import Testing

private func block(_ text: String) -> Frontmatter? {
    if case .valid(let block) = Frontmatter.parse(text).block { return block }
    return nil
}

private func isInvalid(_ text: String) -> Bool {
    if case .invalid = Frontmatter.parse(text).block { return true }
    return false
}

let sampleProperties = NoteProperties(
    title: "Weekly sync", date: "2026-12-17T14:00", durationMin: 32, type: "Team meeting",
    people: ["Alex Kim"], projects: [], tags: ["budget"], summary: "Agreed to trim the budget.", status: .review)

let samplePropertiesText = "---\ntitle: Weekly sync\ndate: 2026-12-17T14:00\nduration_min: 32\ntype: Team meeting\npeople:\n  - Alex Kim\nprojects: []\ntags:\n  - budget\nsummary: Agreed to trim the budget.\nstatus: review\nnotetaker: 1\n---\n"

@Suite struct FrontmatterTests {
    @Test func commentsAndBlankLinesSurviveEdits() throws {
        var b = try #require(block("---\ntitle: A\n\n# attendees\npeople:\n  - X\n---\n"))
        b.set("title", scalar: "B")
        b.set("people", list: ["X", "Y"])
        #expect(b.text == "---\ntitle: B\n\n# attendees\npeople:\n  - X\n  - Y\n---\n")
    }

    @Test func foldedValuesRead() throws {
        let b = try #require(block("---\nsummary: Agreed the launch budget; Alex books the venue and Priya drafts the\n  hiring plan.\ntitle: \"Weekly\n  sync\"\ntags:\n  - a long\n    tag\n  - short\n---\n"))
        #expect(b.scalar("summary") == "Agreed the launch budget; Alex books the venue and Priya drafts the hiring plan.")
        #expect(b.scalar("title") == "Weekly sync")
        #expect(b.list("tags") == ["a long tag", "short"])
        #expect(isInvalid("---\nsummary: |\n  literal block\n---\n"))
    }

    @Test func absentWhenNoOpeningFence() {
        let (parsed, body) = Frontmatter.parse("# Title\n")
        #expect(parsed == .absent)
        #expect(body == "# Title\n")
    }

    @Test func parsesScalarsAndBothListForms() throws {
        let note = "---\ntitle: Weekly sync\npeople:\n  - Alex Kim\n  - Sam Ortiz\ntags: [budget, \"q4 plan\"]\nsummary: \"Agreed: trim 10%\"\nstatus: review # set by NoteTaker\n---\n# Weekly sync\n\nBody\n"
        let (parsed, body) = Frontmatter.parse(note)
        guard case .valid(let block) = parsed else { Issue.record("not valid: \(parsed)"); return }
        #expect(block.scalar("title") == "Weekly sync")
        #expect(block.list("people") == ["Alex Kim", "Sam Ortiz"])
        #expect(block.list("tags") == ["budget", "q4 plan"])
        #expect(block.scalar("summary") == "Agreed: trim 10%")
        #expect(block.scalar("status") == "review")
        #expect(body == "# Weekly sync\n\nBody\n")
    }

    @Test func preservesUnknownKeysExactly() throws {
        let note = "---\naliases: [W1]\ntags: [old]\ncssclasses:\n  - wide\nmeta:\n  owner: x\ncustom: 'a: b'  # keep\n---\nBody\n"
        var parsed = try #require(block(note))
        parsed.set("tags", list: ["hiring"])
        #expect(parsed.text == "---\naliases: [W1]\ntags:\n  - hiring\ncssclasses:\n  - wide\nmeta:\n  owner: x\ncustom: 'a: b'  # keep\n---\n")
    }

    @Test func newKeysAppendInSchemaOrder() {
        var empty = Frontmatter(entries: [])
        sampleProperties.write(into: &empty)
        #expect(empty.text == samplePropertiesText)
    }

    @Test func quotesValuesThatNeedIt() throws {
        var fm = Frontmatter(entries: [])
        fm.set("summary", scalar: "Agreed: trim 10%")
        fm.set("tag", scalar: "#hiring")
        fm.set("title", scalar: "")
        fm.set("quote", scalar: "He said \"go\"")
        #expect(fm.text == "---\nsummary: \"Agreed: trim 10%\"\ntag: \"#hiring\"\ntitle: \"\"\nquote: \"He said \\\"go\\\"\"\n---\n")
        let back = try #require(block(fm.text + "Body\n"))
        #expect(back.scalar("summary") == "Agreed: trim 10%")
        #expect(back.scalar("tag") == "#hiring")
        #expect(back.scalar("title") == "")
        #expect(back.scalar("quote") == "He said \"go\"")
    }

    @Test func invalidBlockIsReported() {
        #expect(isInvalid("---\ntitle: x\n"))
        #expect(isInvalid("---\n  stray\n---\n"))
        #expect(isInvalid("---\ntags: [unclosed\nnotetaker: 1\n---\n"))
    }

    @Test func propertiesRequireSchemaKey() throws {
        let without = try #require(block("---\ntitle: Weekly sync\n---\n"))
        #expect(NoteProperties(without) == nil)
        let with = try #require(block(samplePropertiesText))
        #expect(NoteProperties(with) == sampleProperties)
    }
}
