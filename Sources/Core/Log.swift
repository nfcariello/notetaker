import Foundation

/// Appends timestamped lines to notetaker.log (~/Library/Logs/NoteTaker).
enum Log {
    private static let queue = DispatchQueue(label: "notetaker.log")
    private static var handle: FileHandle?
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func open(_ url: URL) {
        queue.sync {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Keep the log small: start over once it passes 5 MB.
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 5_000_000 {
                try? fm.removeItem(at: url)
            }
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
        }
    }

    static func write(_ message: String) {
        let line = "[\(stamp.string(from: Date()))] \(message)\n"
        queue.async {
            _ = try? handle?.seekToEnd()
            try? handle?.write(contentsOf: Data(line.utf8))
        }
    }

    /// A separate append-only handle, for a child process's stderr.
    static func appendingHandle(_ url: URL) -> FileHandle? {
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        return handle
    }
}
