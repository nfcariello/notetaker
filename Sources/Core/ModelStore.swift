import CryptoKit
import Foundation

enum ModelStoreError: LocalizedError, Equatable {
    case checksumMismatch(String)
    case sizeMismatch(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .checksumMismatch(let name): return "The download of \(name) was damaged (checksum mismatch). Try again."
        case .sizeMismatch(let name): return "The download of \(name) was incomplete. Try again."
        case .http(let status, let name): return "Couldn't download \(name) (HTTP \(status))."
        }
    }
}

/// Downloads models into NoteTaker's models folder. A file only appears under its
/// final name once its size and SHA-256 match the catalog, so a failed or partial
/// download never counts as installed.
final class ModelStore {
    let directory: URL
    private let configuration: URLSessionConfiguration

    init(directory: URL, configuration: URLSessionConfiguration = .default) {
        self.directory = directory
        self.configuration = configuration
    }

    func location(of file: ModelFile) -> URL {
        directory.appendingPathComponent(file.fileName)
    }

    func isInstalled(_ file: ModelFile) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: location(of: file).path))?[.size] as? Int64
        return size == file.bytes
    }

    /// Downloads, verifies and installs `file`. `progress` gets 0…1 (on a background queue).
    func install(_ file: ModelFile, progress: @escaping (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let partial = directory.appendingPathComponent(file.fileName + ".part")
        let download = StreamingDownload(file: file, destination: partial, configuration: configuration,
                                         progress: progress)
        do {
            let digest = try await download.run()
            let size = (try? FileManager.default.attributesOfItem(atPath: partial.path))?[.size] as? Int64
            guard size == file.bytes else { throw ModelStoreError.sizeMismatch(file.fileName) }
            guard digest == file.sha256 else { throw ModelStoreError.checksumMismatch(file.fileName) }
            let final = location(of: file)
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: partial, to: final)
            progress(1.0)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }
}

/// Which download progress to report: every advance of at least 1%.
struct ProgressSteps {
    let total: Int64
    private var lastReported = -1.0

    init(total: Int64) { self.total = total }

    /// The fraction to report now that `received` bytes are in, or nil.
    mutating func received(_ received: Int64) -> Double? {
        guard total > 0 else { return nil }
        let fraction = min(1.0, Double(received) / Double(total))
        let finished = fraction == 1.0 && lastReported < 1.0
        guard finished || fraction - lastReported >= 0.01 - 1e-9 else { return nil }
        lastReported = fraction
        return fraction
    }
}

/// One HTTP download written to disk chunk by chunk, hashing as it goes.
private final class StreamingDownload: NSObject, URLSessionDataDelegate {
    private let file: ModelFile
    private let destination: URL
    private let configuration: URLSessionConfiguration
    private let progress: (Double) -> Void
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var received: Int64 = 0
    private var steps: ProgressSteps
    private var failure: Error?
    private var continuation: CheckedContinuation<String, Error>?
    private var task: URLSessionDataTask?

    init(file: ModelFile, destination: URL, configuration: URLSessionConfiguration,
         progress: @escaping (Double) -> Void) {
        self.file = file
        self.destination = destination
        self.configuration = configuration
        self.progress = progress
        self.steps = ProgressSteps(total: file.bytes)
    }

    /// The hex SHA-256 of what was written.
    func run() async throws -> String {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        handle = try FileHandle(forWritingTo: destination)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let task = session.dataTask(with: file.url)
                self.task = task
                task.resume()
            }
        } onCancel: { [weak self] in
            self?.task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            failure = ModelStoreError.http(http.statusCode, file.fileName)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
        } catch {
            failure = error
            dataTask.cancel()
            return
        }
        hasher.update(data: data)
        received += Int64(data.count)
        if let fraction = steps.received(received) { progress(fraction) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if let failure = failure ?? error {
            continuation?.resume(throwing: failure)
        } else {
            continuation?.resume(returning: digest)
        }
        continuation = nil
    }
}
