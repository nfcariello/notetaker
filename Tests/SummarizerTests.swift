import Foundation
import Testing

@Suite struct SummarizerTests {
    func summarizer(_ base: String, _ env: [String: String] = [:]) throws -> Summarizer {
        let home = try TempHome(["NOTETAKER_OLLAMA_URL": base].merging(env) { $1 })
        return Summarizer(client: OllamaClient(baseURL: base, session: StubURLProtocol.session()),
                          settings: try Settings.load(environment: home.environment))
    }

    @Test func promptsAskForTheFormatTheAppReads() {
        // NoteDocument finds "## Summary", the Library reads "- [ ]" lines, the title comes from "TITLE:".
        for prompt in [Summarizer.systemPrompt, Summarizer.mergePrompt] {
            for part in ["TITLE:", "## Summary", "## Key Points", "## Decisions", "## Action Items", "## Open Questions", "- [ ] "] {
                #expect(prompt.contains(part), "missing \(part)")
            }
        }
        #expect(Summarizer.partialPrompt.contains("- [ ] "))
    }

    @Test func consecutiveLinesFromOneSpeakerJoin() {
        let transcript = "[00:01] You: Hi\n[00:03] You: there.\n[00:05] Speaker 1: OK\n\n[00:09] Speaker 1: yes\n(no speech)\n[00:12] You: bye"
        #expect(Summarizer.compact(transcript) == "[00:01] You: Hi there.\n[00:05] Speaker 1: OK yes\n(no speech)\n[00:12] You: bye")
    }

    @Test func joinedTurnsStayShortEnoughToChunk() {
        let line = "[00:01] Them: " + String(repeating: "word ", count: 17)
        let compacted = Summarizer.compact(Array(repeating: line, count: 200).joined(separator: "\n"))
        let lines = compacted.components(separatedBy: "\n")
        #expect(lines.count > 5)
        #expect(lines.allSatisfy { $0.count <= Summarizer.maxTurnLength + line.count })
        #expect(lines.allSatisfy { $0.hasPrefix("[00:01] Them: ") })
    }

    @Test func effectiveModelPrefersNewestNonEmbed() async throws {
        let base = StubURLProtocol.host { _, _ in
            .json(#"{"models":[{"name":"old:1b","modified_at":"2026-01-01T00:00:00Z"},{"name":"nomic-embed-text:latest","modified_at":"2026-12-01T00:00:00Z"},{"name":"new:8b","modified_at":"2026-06-01T00:00:00Z"}]}"#)
        }
        #expect(try await summarizer(base).effectiveModel() == "new:8b")
    }

    @Test func configuredModelWins() async throws {
        let base = StubURLProtocol.host { _, _ in .json(#"{"models":[]}"#) }
        #expect(try await summarizer(base, ["NOTETAKER_OLLAMA_MODEL": "mine:3b"]).effectiveModel() == "mine:3b")
    }

    @Test func noModelsThrows() async throws {
        let base = StubURLProtocol.host { _, _ in .json(#"{"models":[]}"#) }
        await #expect(throws: OllamaError.noModels(base)) { _ = try await summarizer(base).effectiveModel() }
        #expect(OllamaError.noModels("http://x").localizedDescription == "No Ollama model is installed on http://x.")
    }

    @Test func shortTranscriptIsOneCall() async throws {
        let base = StubURLProtocol.host { request, _ in
            request.url?.path == "/api/tags"
                ? .json(#"{"models":[{"name":"m:1b","modified_at":"2026-01-01T00:00:00Z"}]}"#)
                : chatReply("TITLE: Sync\n## Summary\nok")
        }
        let result = try await summarizer(base).summarize("[00:01] You: hello")
        #expect(result.markdown == "TITLE: Sync\n## Summary\nok")
        #expect(result.model == "m:1b")
        let chats = StubURLProtocol.received(base).filter { $0.0.url?.path == "/api/chat" }
        #expect(chats.count == 1)
        let messages = try #require(jsonObject(chats[0].1)["messages"] as? [[String: String]])
        #expect(messages == [
            ["role": "system", "content": Summarizer.systemPrompt],
            ["role": "user", "content": "<transcript>\n[00:01] You: hello\n</transcript>\n\n" + Summarizer.closingInstruction],
        ])
    }

    @Test func longTranscriptUsesChunkedPath() async throws {
        let base = StubURLProtocol.host { request, body in
            if request.url?.path == "/api/tags" { return .json(#"{"models":[{"name":"m:1b","modified_at":"x"}]}"#) }
            let messages = jsonObject(body)["messages"] as? [[String: String]] ?? []
            return chatReply(messages.first?["content"] == Summarizer.mergePrompt ? "TITLE: Long\nmerged" : "- partial")
        }
        // Alternating speakers, so joining lines doesn't shrink it: 100k characters.
        let transcript = (0..<1000).map { "[00:01] Speaker \($0 % 2 + 1): " + String(repeating: "word ", count: 16) + "x" }
            .joined(separator: "\n")
        let result = try await summarizer(base, ["NOTETAKER_CHUNK_THRESHOLD": "90000"]).summarize(transcript)
        #expect(result.markdown == "TITLE: Long\nmerged")
        let chats = StubURLProtocol.received(base).filter { $0.0.url?.path == "/api/chat" }
        let systems = chats.compactMap { (jsonObject($0.1)["messages"] as? [[String: String]])?.first?["content"] }
        #expect(systems == [Summarizer.partialPrompt, Summarizer.partialPrompt, Summarizer.mergePrompt])
        let temperatures = chats.compactMap { (jsonObject($0.1)["options"] as? [String: Any])?["temperature"] as? Double }
        #expect(temperatures == [0.1, 0.1, 0.2])
        let merge = try #require((jsonObject(chats[2].1)["messages"] as? [[String: String]])?.last?["content"])
        #expect(merge == "<partial_notes>\n### Part 1\n- partial\n\n### Part 2\n- partial\n</partial_notes>\n\n" + Summarizer.mergeClosingInstruction)
        let part = try #require((jsonObject(chats[0].1)["messages"] as? [[String: String]])?.last?["content"])
        #expect(part.hasPrefix("<transcript_part>\n[00:01] Speaker 1: word"))
        #expect(part.hasSuffix("</transcript_part>\n\n" + Summarizer.partialClosingInstruction))
    }

    @Test func chunksAt60k() {
        let line = String(repeating: "x", count: 99)
        let transcript = Array(repeating: line, count: 1500).joined(separator: "\n")  // 150k characters
        let chunks = Summarizer.chunks(transcript)
        #expect(chunks.count == 3)
        #expect(chunks.allSatisfy { $0.count <= 60_000 })
        #expect(chunks.joined(separator: "\n") == transcript)
    }

    @Test func titleHelpers() {
        let notes = "  title: Budget Review —\n## Summary\nTITLE: not this one"
        #expect(Summarizer.extractTitle(notes) == "Budget Review")
        #expect(Summarizer.stripTitleLine(notes) == "## Summary\nTITLE: not this one")
        #expect(Summarizer.extractTitle("## Summary") == nil)
        #expect(Summarizer.stripTitleLine("\n\nTITLE: X\n\n## Summary\n") == "## Summary")
    }
}
