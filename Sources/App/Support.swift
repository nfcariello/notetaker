// Support.swift: paths, logging and small helpers shared by the app.

import Foundation

// MARK: - Paths

/// Where things live.
///   pipeline   the Python package, bundled in NoteTaker.app/Contents/Resources/python
///   support    ~/Library/Application Support/NoteTaker (settings.toml, recordings/)
///   notes      ~/Documents/NoteTaker by default (configurable)
///   log        ~/Library/Logs/NoteTaker/notetaker.log
struct AppPaths {
    let pipelineDir: URL
    let supportDir: URL
    let logFile: URL
    var python: URL?
    var notesDir: URL
    var recordingsDir: URL
    var settingsFile: URL

    static func resolve() -> AppPaths {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        // NOTETAKER_PIPELINE_DIR points at a source checkout, for development.
        let pipeline = env["NOTETAKER_PIPELINE_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? Bundle.main.resourceURL!.appendingPathComponent("python", isDirectory: true)
        let support = home.appendingPathComponent("Library/Application Support/NoteTaker", isDirectory: true)
        return AppPaths(
            pipelineDir: pipeline,
            supportDir: support,
            logFile: home.appendingPathComponent("Library/Logs/NoteTaker/notetaker.log"),
            python: nil,
            notesDir: home.appendingPathComponent("Documents/NoteTaker", isDirectory: true),
            recordingsDir: support.appendingPathComponent("recordings", isDirectory: true),
            settingsFile: support.appendingPathComponent("settings.toml"))
    }

    /// Environment for the Python pipeline. Apps launched from Finder get a bare
    /// PATH, so add the usual Homebrew locations (ffmpeg lives there).
    func pythonEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        var path = ["/opt/homebrew/bin", "/usr/local/bin"]
        for part in (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        where !path.contains(part) {
            path.append(part)
        }
        env["PATH"] = path.joined(separator: ":")
        env["PYTHONPATH"] = [pipelineDir.path, env["PYTHONPATH"]].compactMap { $0 }.joined(separator: ":")
        env["NOTETAKER_HOME"] = supportDir.path
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        // Keep .pyc files out of the signed app bundle.
        env["PYTHONPYCACHEPREFIX"] = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/NoteTaker/pycache").path
        return env
    }
}

// MARK: - Finding Python

/// Finds a python3 that has Whisper installed. Override with
/// `defaults write <bundle id> PythonPath /path/to/python3` or NOTETAKER_PYTHON.
enum PythonLocator {
    static func find() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        if let python = ProcessInfo.processInfo.environment["NOTETAKER_PYTHON"] { candidates.append(python) }
        if let python = UserDefaults.standard.string(forKey: "PythonPath") { candidates.append(python) }
        candidates += [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
            "\(home)/.pyenv/shims/python3",
            "\(home)/miniconda3/bin/python3",
            "\(home)/anaconda3/bin/python3",
            "/opt/miniconda3/bin/python3",
            "/opt/anaconda3/bin/python3",
            "/opt/homebrew/Caskroom/miniconda/base/bin/python3",
            "\(home)/.local/bin/python3",
            // Apple's Command Line Tools Python (not /usr/bin/python3, which can
            // pop up an installer dialog when the tools are missing).
            "/Library/Developer/CommandLineTools/usr/bin/python3",
        ]
        let existing = candidates.filter { FileManager.default.isExecutableFile(atPath: $0) }
        let withWhisper = existing.first { hasWhisper($0) }
        return (withWhisper ?? existing.first).map { URL(fileURLWithPath: $0) }
    }

    private static func hasWhisper(_ python: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-c", "import importlib.util as u, sys; sys.exit(0 if u.find_spec('whisper') else 3)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }
}

// MARK: - Logging

/// Appends timestamped lines to notetaker.log in the project folder.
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

// MARK: - Formatting

enum Format {
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        let mins = Int((seconds / 60).rounded())
        if mins < 1 { return "under a minute" }
        if mins < 60 { return "\(mins) min" }
        return String(format: "%d h %02d min", mins / 60, mins % 60)
    }

    /// A ten-segment meter for a 0...1 peak level, on a dB scale.
    static func meter(_ peak: Float) -> String {
        let db = 20 * log10(max(peak, 0.000_01))
        let filled = Int(((db + 60) / 60 * 10).rounded()).clamped(to: 0...10)
        return String(repeating: "▮", count: filled) + String(repeating: "▯", count: 10 - filled)
    }

    static let sessionFolder: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        return formatter
    }()

    static let friendlyDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, MMM d 'at' h:mm a"
        return formatter
    }()
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

/// Run `work` on the main actor, asynchronously.
func onMain(_ work: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(work) }
}
