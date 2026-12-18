import Foundation
import Testing

@Suite struct SummarizerTests {
    func summarizer(_ base: String, _ env: [String: String] = [:]) throws -> Summarizer {
        let home = try TempHome(["NOTETAKER_OLLAMA_URL": base].merging(env) { $1 })
        return Summarizer(client: OllamaClient(baseURL: base, session: StubURLProtocol.session()),
                          settings: try Settings.load(environment: home.environment))
    }

    @Test func promptsAreVerbatimFromVersion031() {
        // SHA-256 of notetaker/summarize.py's prompts at commit f12c26d.
        #expect(sha256Hex(Data(Summarizer.systemPrompt.utf8)) == "43995029df6b83eabe1a40aa0dea6a98d00e06bd3c58f3fcfa10fe184b2ec663")
        #expect(sha256Hex(Data(Summarizer.partialPrompt.utf8)) == "fb6dae43cb080bc1e5b7e15b5e231a78d75facb2033a20ec2bfa00b5928d20c0")
        #expect(sha256Hex(Data(Summarizer.mergePrompt.utf8)) == "2b375374f4dcdeff98806f7de4910ac75be07cc5b4a12fd11f8f674d28244e43")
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
            ["role": "user", "content": "TRANSCRIPT:\n[00:01] You: hello"],
        ])
    }

    @Test func longTranscriptUsesChunkedPath() async throws {
        let base = StubURLProtocol.host { request, body in
            if request.url?.path == "/api/tags" { return .json(#"{"models":[{"name":"m:1b","modified_at":"x"}]}"#) }
            let messages = jsonObject(body)["messages"] as? [[String: String]] ?? []
            return chatReply(messages.first?["content"] == Summarizer.mergePrompt ? "TITLE: Long\nmerged" : "- partial")
        }
        let line = "[00:01] Them: " + String(repeating: "word ", count: 17) + "\n"   // 100 characters
        let transcript = String(String(repeating: line, count: 1000).dropLast())        // 100k characters
        let result = try await summarizer(base, ["NOTETAKER_CHUNK_THRESHOLD": "90000"]).summarize(transcript)
        #expect(result.markdown == "TITLE: Long\nmerged")
        let chats = StubURLProtocol.received(base).filter { $0.0.url?.path == "/api/chat" }
        let systems = chats.compactMap { (jsonObject($0.1)["messages"] as? [[String: String]])?.first?["content"] }
        #expect(systems == [Summarizer.partialPrompt, Summarizer.partialPrompt, Summarizer.mergePrompt])
        let temperatures = chats.compactMap { (jsonObject($0.1)["options"] as? [String: Any])?["temperature"] as? Double }
        #expect(temperatures == [0.1, 0.1, 0.2])
        let merge = try #require((jsonObject(chats[2].1)["messages"] as? [[String: String]])?.last?["content"])
        #expect(merge == "PARTIAL NOTES:\n### Part 1\n- partial\n\n### Part 2\n- partial")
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
