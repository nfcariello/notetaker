import Foundation
import Testing

func jsonObject(_ data: Data) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

func chatReply(_ content: String) -> StubURLProtocol.Response {
    let body = try! JSONSerialization.data(withJSONObject: ["message": ["role": "assistant", "content": content]])
    return StubURLProtocol.Response(chunks: [body])
}

@Suite struct OllamaTests {
    @Test func listsModels() async throws {
        let base = StubURLProtocol.host { request, _ in
            #expect(request.url?.path == "/api/tags")
            return .json(#"{"models":[{"name":"a:latest","modified_at":"2026-01-01T00:00:00Z"},{"name":"b:7b","modified_at":"2026-02-01T00:00:00Z"}]}"#)
        }
        let models = try await OllamaClient(baseURL: base, session: StubURLProtocol.session()).models()
        #expect(models.map(\.name) == ["a:latest", "b:7b"])
        #expect(models[1].modifiedAt == "2026-02-01T00:00:00Z")
    }

    @Test func versionParses() async throws {
        let base = StubURLProtocol.host { _, _ in .json(#"{"version":"0.13.4"}"#) }
        #expect(try await OllamaClient(baseURL: base, session: StubURLProtocol.session()).version() == "0.13.4")
    }

    @Test func chatSendsThinkFalseAndOptions() async throws {
        let base = StubURLProtocol.host { _, _ in chatReply("Notes") }
        let client = OllamaClient(baseURL: base, session: StubURLProtocol.session())
        let reply = try await client.chat(model: "m", messages: [ChatMessage(role: "user", content: "hi")], numCtx: 32768)
        #expect(reply == "Notes")
        let (request, body) = try #require(StubURLProtocol.received(base).first)
        #expect(request.url?.path == "/api/chat")
        #expect(request.httpMethod == "POST")
        let json = jsonObject(body)
        #expect(json["think"] as? Bool == false)
        #expect(json["stream"] as? Bool == false)
        #expect(json["model"] as? String == "m")
        let options = try #require(json["options"] as? [String: Any])
        #expect(options["num_ctx"] as? Int == 32768)
        #expect(options["temperature"] as? Double == 0.2)
    }

    @Test func retriesWithoutThinkOn400() async throws {
        let base = StubURLProtocol.host { _, body in
            jsonObject(body)["think"] != nil
                ? .json(#"{"error":"\"m\" does not support think"}"#, status: 400)
                : chatReply("Plain notes")
        }
        let client = OllamaClient(baseURL: base, session: StubURLProtocol.session())
        let reply = try await client.chat(model: "m", messages: [], numCtx: 2048)
        #expect(reply == "Plain notes")
        let requests = StubURLProtocol.received(base)
        #expect(requests.count == 2)
        #expect(jsonObject(requests[1].1)["think"] == nil)
    }

    @Test func otherHTTPErrorsAreReported() async throws {
        let base = StubURLProtocol.host { _, _ in .json(#"{"error":"model 'm' not found"}"#, status: 404) }
        let client = OllamaClient(baseURL: base, session: StubURLProtocol.session())
        await #expect(throws: OllamaError.http(404, #"{"error":"model 'm' not found"}"#)) {
            _ = try await client.chat(model: "m", messages: [], numCtx: 2048)
        }
        #expect(OllamaError.http(404, "x").localizedDescription == "Ollama error (404): x")
    }

    @Test func stripsThinkBlocks() async throws {
        let base = StubURLProtocol.host { _, _ in chatReply("<think>\nreasoning\n</think>\n\nTITLE: X\nNotes ") }
        let reply = try await OllamaClient(baseURL: base, session: StubURLProtocol.session())
            .chat(model: "m", messages: [], numCtx: 2048)
        #expect(reply == "TITLE: X\nNotes")
    }

    @Test func unreachableMessage() async throws {
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(error: URLError(.cannotConnectToHost)) }
        let client = OllamaClient(baseURL: base, session: StubURLProtocol.session())
        do {
            _ = try await client.chat(model: "m", messages: [], numCtx: 2048)
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription == "Ollama isn't reachable at \(base). Is Ollama running?")
        }
    }

    @Test func pullReportsProgress() async throws {
        let base = StubURLProtocol.host { request, body in
            #expect(request.url?.path == "/api/pull")
            #expect(jsonObject(body)["model"] as? String == "nomic-embed-text")
            return StubURLProtocol.Response(chunks: [
                Data(#"{"status":"pulling manifest"}"#.utf8 + [0x0A]),
                Data(#"{"status":"pulling abc","total":100,"completed":50}"#.utf8 + [0x0A]),
                Data(#"{"status":"success"}"#.utf8 + [0x0A]),
            ])
        }
        let fractions = ProgressLog()
        var statuses: [String] = []
        try await OllamaClient(baseURL: base, session: StubURLProtocol.session()).pull("nomic-embed-text") { fraction, status in
            if let fraction { fractions.add(fraction) }
            statuses.append(status)
        }
        #expect(fractions.values == [0.5])
        #expect(statuses.last == "success")
    }

    @Test func pullErrorThrows() async throws {
        let base = StubURLProtocol.host { _, _ in
            .json(#"{"error":"pull model manifest: file does not exist"}"# + "\n")
        }
        let client = OllamaClient(baseURL: base, session: StubURLProtocol.session())
        await #expect(throws: OllamaError.pullFailed("pull model manifest: file does not exist")) {
            try await client.pull("nope") { _, _ in }
        }
    }

    @Test func pullThatNeverSucceedsThrows() async throws {
        let base = StubURLProtocol.host { _, _ in .json(#"{"status":"pulling abc","total":10,"completed":1}"# + "\n") }
        let client = OllamaClient(baseURL: base, session: StubURLProtocol.session())
        await #expect(throws: (any Error).self) { try await client.pull("m") { _, _ in } }
    }
}
