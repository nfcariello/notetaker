import Foundation

struct ChatMessage: Codable, Equatable {
    var role: String
    var content: String
}

struct OllamaModel: Equatable {
    var name: String
    var modifiedAt: String
}

enum OllamaError: LocalizedError, Equatable {
    case unreachable(String)
    case http(Int, String)
    case noModels(String)
    case modelMissing(String, String)
    case pullFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreachable(let url): return "Ollama isn't reachable at \(url). Is Ollama running?"
        case .http(let status, let body): return "Ollama error (\(status)): \(body)"
        case .noModels(let url): return "No Ollama model is installed on \(url)."
        case .modelMissing(let model, let url):
            return "The Ollama model '\(model)' isn't installed on \(url). Choose one under Summaries."
        case .pullFailed(let message): return "Ollama couldn't download the model: \(message)"
        }
    }
}

/// The parts of Ollama's HTTP API NoteTaker uses.
final class OllamaClient {
    let baseURL: String
    private let session: URLSession

    init(baseURL: String, session: URLSession = .shared) {
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.session = session
    }

    private func request(_ path: String, timeout: TimeInterval, body: [String: Any]? = nil) throws -> URLRequest {
        guard let url = URL(string: baseURL + path) else { throw OllamaError.unreachable(baseURL) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    /// Sends a request; maps connection failures to `.unreachable` and non-200 to `.http`.
    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code != .timedOut && error.code != .cancelled {
            throw OllamaError.unreachable(baseURL)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw OllamaError.http(status, String(String(decoding: data, as: UTF8.self).prefix(300)))
        }
        return data
    }

    private func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OllamaError.http(200, "unexpected reply")
        }
        return object
    }

    func version() async throws -> String {
        let reply = try object(try await send(try request("/api/version", timeout: 3)))
        return reply["version"] as? String ?? ""
    }

    func models() async throws -> [OllamaModel] {
        let reply = try object(try await send(try request("/api/tags", timeout: 3)))
        let models = reply["models"] as? [[String: Any]] ?? []
        return models.compactMap { model in
            guard let name = model["name"] as? String, !name.isEmpty else { return nil }
            return OllamaModel(name: name, modifiedAt: model["modified_at"] as? String ?? "")
        }
    }

    /// One reply. `format` is Ollama's structured-output option: a JSON schema or "json".
    func chat(model: String, messages: [ChatMessage], numCtx: Int, temperature: Double = 0.2,
              format: Any? = nil) async throws -> String {
        var payload: [String: Any] = [
            "model": model,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "stream": false,
            "think": false,
            "options": ["num_ctx": numCtx, "temperature": temperature],
        ]
        if let format { payload["format"] = format }
        let data: Data
        do {
            data = try await send(try request("/api/chat", timeout: 1800, body: payload))
        } catch OllamaError.http(400, let body) where body.contains("think") {
            // Older Ollama builds and non-thinking models reject "think": retry without it.
            payload.removeValue(forKey: "think")
            data = try await send(try request("/api/chat", timeout: 1800, body: payload))
        }
        let message = try object(data)["message"] as? [String: Any]
        let content = message?["content"] as? String ?? ""
        // Belt and braces: drop any reasoning block a model emits despite think=false.
        let stripped = content.replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "",
                                                    options: .regularExpression)
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Downloads a model onto the server. `progress` gets (fraction or nil, status text).
    func pull(_ model: String, progress: @escaping (Double?, String) -> Void) async throws {
        let request = try request("/api/pull", timeout: 3600, body: ["model": model, "stream": true])
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch let error as URLError where error.code != .timedOut && error.code != .cancelled {
            throw OllamaError.unreachable(baseURL)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        var succeeded = false
        var errorBody = ""
        for try await line in bytes.lines {
            if status != 200 { errorBody += line; continue }
            guard let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let error = event["error"] as? String { throw OllamaError.pullFailed(error) }
            let text = event["status"] as? String ?? ""
            if let total = (event["total"] as? NSNumber)?.doubleValue, total > 0,
               let completed = (event["completed"] as? NSNumber)?.doubleValue {
                progress(min(1, completed / total), text)
            } else {
                progress(nil, text)
            }
            if text == "success" { succeeded = true }
        }
        if status != 200 {
            if let data = errorBody.data(using: .utf8),
               let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String {
                throw OllamaError.pullFailed(message)
            }
            throw OllamaError.http(status, String(errorBody.prefix(300)))
        }
        guard succeeded else { throw OllamaError.pullFailed("the download stopped before it finished") }
    }
}
