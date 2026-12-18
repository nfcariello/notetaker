import Foundation

/// Canned HTTP responses for tests. Each test registers its own host
/// (`StubURLProtocol.host { request in … }`), so parallel tests don't collide.
final class StubURLProtocol: URLProtocol {
    struct Response {
        var status = 200
        var chunks: [Data] = []          // sent one after another (streaming)
        var error: Error?                // fail the request instead
        var chunkDelay: TimeInterval = 0 // pause between chunks, like a real network
        static func json(_ text: String, status: Int = 200) -> Response {
            Response(status: status, chunks: [Data(text.utf8)])
        }
    }

    private static let lock = NSLock()
    private static var handlers: [String: (URLRequest, Data) -> Response] = [:]
    private static var requests: [String: [(URLRequest, Data)]] = [:]

    /// Registers a handler and returns the base URL ("http://stub-…") that reaches it.
    static func host(_ handler: @escaping (URLRequest, Data) -> Response) -> String {
        let host = "stub-\(UUID().uuidString.lowercased())"
        lock.lock(); handlers[host] = handler; lock.unlock()
        return "http://\(host)"
    }

    /// Requests a host received so far, with their bodies.
    static func received(_ baseURL: String) -> [(URLRequest, Data)] {
        lock.lock(); defer { lock.unlock() }
        return requests[URL(string: baseURL)!.host!] ?? []
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    static func session() -> URLSession { URLSession(configuration: configuration()) }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasPrefix("stub-") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url!.host!
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        Self.lock.lock()
        let handler = Self.handlers[host]
        Self.requests[host, default: []].append((request, body))
        Self.lock.unlock()
        let response = handler?(request, body) ?? Response(status: 404)
        if let error = response.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let http = HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Length": String(response.chunks.reduce(0) { $0 + $1.count })])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        for chunk in response.chunks {
            client?.urlProtocol(self, didLoad: chunk)
            if response.chunkDelay > 0 { Thread.sleep(forTimeInterval: response.chunkDelay) }
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
