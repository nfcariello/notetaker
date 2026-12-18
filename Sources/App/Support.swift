// Support.swift: paths, logging and small helpers shared by the app.

import Foundation

// MARK: - Paths

/// Where things live (all from settings.toml and NOTETAKER_* variables, see Settings):
///   support    ~/Library/Application Support/NoteTaker (settings.toml, models/, recordings/)
///   notes      ~/Documents/NoteTaker by default (configurable)
///   log        ~/Library/Logs/NoteTaker/notetaker.log
struct AppPaths {
    var supportDir: URL
    var logFile: URL
    var notesDir: URL
    var recordingsDir: URL
    var settingsFile: URL

    init(settings: Settings) {
        supportDir = settings.homeDir
        logFile = settings.logFile
        notesDir = settings.notesDir
        recordingsDir = settings.recordingsDir
        settingsFile = settings.settingsFile
    }

    /// From the current settings; the default locations when settings.toml can't be read.
    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppPaths {
        if let settings = try? Settings.load(environment: environment) { return AppPaths(settings: settings) }
        let home = Settings.homeDir(environment: environment)
        let user = FileManager.default.homeDirectoryForCurrentUser
        return AppPaths(supportDir: home,
                        logFile: user.appendingPathComponent("Library/Logs/NoteTaker/notetaker.log"),
                        notesDir: user.appendingPathComponent("Documents/NoteTaker", isDirectory: true),
                        recordingsDir: home.appendingPathComponent("recordings", isDirectory: true),
                        settingsFile: home.appendingPathComponent("settings.toml"))
    }

    private init(supportDir: URL, logFile: URL, notesDir: URL, recordingsDir: URL, settingsFile: URL) {
        self.supportDir = supportDir
        self.logFile = logFile
        self.notesDir = notesDir
        self.recordingsDir = recordingsDir
        self.settingsFile = settingsFile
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
