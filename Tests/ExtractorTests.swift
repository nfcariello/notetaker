import Foundation
import Testing

func extractionInput(model: String? = "m", myName: String = "Jordan Lee",
                     actions: [String] = ["Send the budget", "Draft the req", "Book a room"],
                     vocabulary: Vocabulary = .empty, known: KnownValues = .none) -> ExtractionInput {
    ExtractionInput(notes: "## Summary\nWe agreed.", actionLines: actions, meetingDate: meetingDate,
                    myName: myName, known: known, vocabulary: vocabulary, model: model)
}

let goodExtractionReply = #"{"type":"Team meeting","people":["Alex Kim"],"projects":[],"tags":["budget"],"summary":"Agreed.","actions":[]}"#

/// Replies in order, one per request.
private final class Replies {
    private let lock = NSLock()
    private var queue: [StubURLProtocol.Response]
    init(_ replies: [StubURLProtocol.Response]) { queue = replies }
    func next() -> StubURLProtocol.Response {
        lock.lock(); defer { lock.unlock() }
        return queue.count > 1 ? queue.removeFirst() : queue[0]
    }
}

private func extractor(_ base: String) throws -> Extractor {
    let settings = try Settings.load(environment: try TempHome().environment)
    return Extractor(client: OllamaClient(baseURL: base, session: StubURLProtocol.session()), settings: settings)
}

@Suite struct ExtractorTests {
    @Test func chatSendsFormatSchema() async throws {
        let base = StubURLProtocol.host { _, _ in chatReply(goodExtractionReply) }
        let result = try await extractor(base).extract(extractionInput())
        #expect(result.type == "Team meeting" && result.people == ["Alex Kim"] && result.tags == ["budget"])
        let (_, body) = try #require(StubURLProtocol.received(base).first)
        let json = jsonObject(body)
        let format = try #require(json["format"] as? [String: Any])
        let properties = try #require(format["properties"] as? [String: Any])
        #expect(Set(["type", "people", "projects", "tags", "summary", "actions"]).isSubset(of: Set(properties.keys)))
        #expect((json["options"] as? [String: Any])?["temperature"] as? Double == 0)
    }

    @Test func fallsBackToJSONFormatOnOldServers() async throws {
        let replies = Replies([.json(#"{"error":"invalid format"}"#, status: 400), chatReply(goodExtractionReply)])
        let base = StubURLProtocol.host { _, _ in replies.next() }
        let result = try await extractor(base).extract(extractionInput())
        #expect(result.type == "Team meeting")
        let requests = StubURLProtocol.received(base)
        #expect(requests.count == 2)
        #expect(jsonObject(requests[1].1)["format"] as? String == "json")
    }

    @Test func badJSONRetriesOnceThenFails() async throws {
        let base = StubURLProtocol.host { _, _ in chatReply("not json") }
        await #expect(throws: ExtractionError.self) { try await extractor(base).extract(extractionInput()) }
        #expect(StubURLProtocol.received(base).count == 2)
    }

    @Test func cleanCanonicalizesAndFilters() {
        var vocabulary = Vocabulary.empty
        vocabulary.people = ["Samantha Ortiz": ["Sam"]]
        vocabulary.dismiss("misc", .tag)
        let input = extractionInput(vocabulary: vocabulary)
        let reply: [String: Any] = [
            "people": ["Speaker 2", "Them", "Jordan Lee", "Jordan", "sam", "Alex Kim", "alex kim"],
            "projects": ["Launch", "launch"],
            "tags": ["Budget", "#Hiring", "misc", "a", "b", "c", "d"],
            "type": "team meeting",
            "summary": "Agreed\n  to trim.",
        ]
        let cleaned = Extractor.clean(reply, input: input)
        #expect(cleaned.people == ["Samantha Ortiz", "Alex Kim"])
        #expect(cleaned.projects == ["Launch"])
        #expect(cleaned.tags == ["budget", "hiring", "a", "b", "c"])
        #expect(cleaned.type == "Team meeting")
        #expect(cleaned.summary == "Agreed to trim.")
        #expect(Extractor.clean(["type": "standup"], input: input).type == "Other")
        #expect(Extractor.clean([:], input: input).type == "Other")
    }

    @Test func cleanActions() {
        let reply: [String: Any] = ["actions": [
            ["index": 0, "owner": "me", "due": "2026-12-19"],
            ["index": 1, "owner": "Jordan", "due": "Friday"],
            ["index": 2, "owner": "Speaker 1", "due": ""],
            ["index": 7, "owner": "x", "due": ""],
            ["index": 0, "owner": "Alex Kim", "due": ""],
        ]]
        let cleaned = Extractor.clean(reply, input: extractionInput())
        #expect(cleaned.actions == [
            ActionDetail(index: 0, owner: "You", due: "2026-12-19"),
            ActionDetail(index: 1, owner: "You", due: nil),
            ActionDetail(index: 2, owner: nil, due: nil),
        ])
    }

    @Test func promptListsVocabularyAndDate() {
        var vocabulary = Vocabulary.empty
        vocabulary.dismiss("misc", .tag)
        let known = KnownValues(people: [], projects: [], tags: [ValueCount("budget", 3)])
        let text = Extractor.messages(extractionInput(vocabulary: vocabulary, known: known))
            .map(\.content).joined(separator: "\n")
        for expected in ["2026-12-17 (Thursday)", "budget (3)", "Team meeting", "misc", "0. Send the budget", "Jordan Lee"] {
            #expect(text.contains(expected), "missing \(expected)")
        }
    }
}
