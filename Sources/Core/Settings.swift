import Foundation

// MARK: - A small TOML subset

/// The values settings.toml may hold: one `key = value` per line, with `#` comments.
enum TOMLValue: Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
}

/// Just enough TOML for a flat settings file: basic strings, integers, floats,
/// booleans, comments and blank lines. Tables, arrays and dates are rejected.
enum TOMLSubset {
    static func parse(_ text: String) throws -> [String: TOMLValue] {
        var values: [String: TOMLValue] = [:]
        for (index, rawLine) in text.components(separatedBy: "\n").enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let parsed = parseLine(line) else {
                throw SettingsError.syntax(index + 1, line.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            values[parsed.key] = parsed.value
        }
        return values
    }

    /// The text with `key`'s line replaced by `key = literal`, or that line appended.
    static func setting(_ key: String, to literal: String, in text: String) -> String {
        let line = "\(key) = \(literal)"
        var lines = text.components(separatedBy: "\n")
        if let index = lines.firstIndex(where: { parseKey($0) == key }) {
            lines[index] = line
            return lines.joined(separator: "\n")
        }
        var trimmed = text
        while trimmed.hasSuffix("\n") { trimmed.removeLast() }
        return trimmed + (trimmed.isEmpty ? "" : "\n") + line + "\n"
    }

    /// A TOML basic string for `value`.
    static func quoted(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    private static func parseKey(_ rawLine: String) -> String? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { return nil }
        let key = line[..<equals].trimmingCharacters(in: .whitespaces)
        return isBareKey(key) ? key : nil
    }

    private static func isBareKey(_ key: String) -> Bool {
        !key.isEmpty && key.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-"
        }
    }

    private static func parseLine(_ line: String) -> (key: String, value: TOMLValue)? {
        guard let key = parseKey(line), let equals = line.firstIndex(of: "=") else { return nil }
        let rest = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("\"") {
            guard let (string, remainder) = parseBasicString(rest) else { return nil }
            let tail = remainder.trimmingCharacters(in: .whitespaces)
            guard tail.isEmpty || tail.hasPrefix("#") else { return nil }
            return (key, .string(string))
        }
        let token = (rest.firstIndex(of: "#").map { String(rest[..<$0]) } ?? rest)
            .trimmingCharacters(in: .whitespaces)
        switch token {
        case "true": return (key, .bool(true))
        case "false": return (key, .bool(false))
        default: break
        }
        let digits = token.replacingOccurrences(of: "_", with: "")
        if let int = Int(digits), !token.hasPrefix("_"), !token.hasSuffix("_") { return (key, .int(int)) }
        if let double = Double(digits), digits.contains(where: { ".eE".contains($0) }),
           !digits.lowercased().contains("n") {  // no inf / nan spellings
            return (key, .double(double))
        }
        return nil
    }

    /// Parses `"…"` at the start of `text`: the string and what follows it.
    private static func parseBasicString(_ text: String) -> (String, Substring)? {
        var scalars = Substring(text).unicodeScalars.dropFirst()
        var out = String.UnicodeScalarView()
        while let scalar = scalars.first {
            scalars = scalars.dropFirst()
            switch scalar {
            case "\"":
                return (String(out), Substring(String(scalars)))
            case "\\":
                guard let escaped = scalars.first else { return nil }
                scalars = scalars.dropFirst()
                switch escaped {
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                case "u":
                    let hex = String(String.UnicodeScalarView(scalars.prefix(4)))
                    guard hex.count == 4, let value = UInt32(hex, radix: 16),
                          let decoded = Unicode.Scalar(value) else { return nil }
                    out.append(decoded)
                    scalars = scalars.dropFirst(4)
                default: return nil
                }
            default:
                out.append(scalar)
            }
        }
        return nil  // no closing quote
    }
}

// MARK: - Settings

enum SettingsError: LocalizedError, Equatable {
    case unknownKeys([String])
    case invalidValue(String, String)
    case syntax(Int, String)

    var errorDescription: String? {
        switch self {
        case .unknownKeys(let keys):
            return "Unknown setting(s) in settings.toml: \(keys.joined(separator: ", "))"
        case .invalidValue(let key, let value):
            return "Invalid value for \(key) in settings.toml: \(value)"
        case .syntax(let line, let text):
            return "settings.toml line \(line) isn't valid: \(text)"
        }
    }
}

/// NoteTaker's settings. Values come from, in increasing priority:
///   1. the defaults below
///   2. settings.toml in the NoteTaker folder (~/Library/Application Support/NoteTaker)
///   3. NOTETAKER_* environment variables (NOTETAKER_HOME moves the folder itself)
struct Settings {
    var homeDir: URL
    var settingsFile: URL
    var modelsDir: URL
    var logFile: URL

    var whisperModel: String
    var language: String
    var ollamaURL: String
    var ollamaModel: String   // "" = the newest model on the server
    var numCtx: Int
    var keepRecordings: Bool
    var chunkThreshold: Int
    var separateSpeakers: Bool
    var speakerThreshold: Double
    /// How alike two voice groups must be (0–1) to count as one person; see SpeakerMerger.
    var speakerMerge: Double
    var notesDir: URL
    var recordingsDir: URL
    var myName: String        // "" = not set; this name is "You" in notes

    /// Settings currently forced by NOTETAKER_* environment variables.
    var envOverrides: [String]

    static func defaults(homeDir: URL) -> [String: TOMLValue] {
        [
            "whisper_model": .string(ModelCatalog.defaultSpeechModelID),
            "language": .string("en"),
            "ollama_url": .string("http://localhost:11434"),
            "ollama_model": .string(""),
            "num_ctx": .int(32768),
            "keep_recordings": .bool(false),
            "chunk_threshold": .int(90000),
            "separate_speakers": .bool(true),
            "speaker_threshold": .double(0.5),
            "speaker_merge": .double(0.65),
            "notes_dir": .string("~/Documents/NoteTaker"),
            "recordings_dir": .string(homeDir.appendingPathComponent("recordings").path),
            "my_name": .string(""),
        ]
    }

    static func homeDir(environment: [String: String]) -> URL {
        if let home = environment["NOTETAKER_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: expandTilde(home), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NoteTaker", isDirectory: true)
    }

    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Settings {
        let home = homeDir(environment: environment)
        let file = home.appendingPathComponent("settings.toml")
        let defaults = defaults(homeDir: home)
        var values = defaults

        if FileManager.default.fileExists(atPath: file.path) {
            let fileValues = try TOMLSubset.parse(try String(contentsOf: file, encoding: .utf8))
            let unknown = Set(fileValues.keys).subtracting(defaults.keys).sorted()
            if !unknown.isEmpty { throw SettingsError.unknownKeys(unknown) }
            for (key, value) in fileValues {
                values[key] = try conform(value, to: defaults[key]!, key: key)
            }
        }

        var overridden: [String] = []
        for key in defaults.keys.sorted() {
            guard let raw = environment["NOTETAKER_\(key.uppercased())"] else { continue }
            values[key] = try coerce(raw, like: defaults[key]!, key: key)
            overridden.append(key)
        }

        func string(_ key: String) -> String { if case .string(let v) = values[key] { return v }; return "" }
        func int(_ key: String) -> Int { if case .int(let v) = values[key] { return v }; return 0 }
        func bool(_ key: String) -> Bool { if case .bool(let v) = values[key] { return v }; return false }
        func double(_ key: String) -> Double { if case .double(let v) = values[key] { return v }; return 0 }
        func directory(_ key: String) -> URL { URL(fileURLWithPath: expandTilde(string(key)), isDirectory: true) }

        var url = string("ollama_url")
        while url.hasSuffix("/") { url.removeLast() }

        return Settings(
            homeDir: home,
            settingsFile: file,
            modelsDir: home.appendingPathComponent("models", isDirectory: true),
            logFile: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/NoteTaker/notetaker.log"),
            whisperModel: ModelCatalog.migrateLegacySpeechModel(string("whisper_model")),
            language: string("language"),
            ollamaURL: url,
            ollamaModel: string("ollama_model"),
            numCtx: int("num_ctx"),
            keepRecordings: bool("keep_recordings"),
            chunkThreshold: int("chunk_threshold"),
            separateSpeakers: bool("separate_speakers"),
            speakerThreshold: double("speaker_threshold"),
            speakerMerge: double("speaker_merge"),
            notesDir: directory("notes_dir"),
            recordingsDir: directory("recordings_dir"),
            myName: string("my_name").trimmingCharacters(in: .whitespaces),
            envOverrides: overridden)
    }

    /// Sets one value in settings.toml, keeping the file's other lines and comments.
    static func write(_ key: String, _ value: String,
                      environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        let home = homeDir(environment: environment)
        guard let template = defaults(homeDir: home)[key] else { throw SettingsError.unknownKeys([key]) }
        let literal: String
        switch try coerce(value, like: template, key: key) {
        case .string(let v): literal = TOMLSubset.quoted(v)
        case .int(let v): literal = String(v)
        case .double(let v): literal = String(v)
        case .bool(let v): literal = v ? "true" : "false"
        }
        let file = home.appendingPathComponent("settings.toml")
        let existing = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let updated = TOMLSubset.setting(key, to: literal, in: existing)
        _ = try TOMLSubset.parse(updated)  // never write a file that won't load
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try updated.write(to: file, atomically: true, encoding: .utf8)
    }

    // MARK: Helpers

    private static func expandTilde(_ path: String) -> String {
        if path == "~" { return FileManager.default.homeDirectoryForCurrentUser.path }
        if path.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(String(path.dropFirst(2))).path
        }
        return path
    }

    /// A value from the file, checked against the default's type (ints are fine for floats).
    private static func conform(_ value: TOMLValue, to template: TOMLValue, key: String) throws -> TOMLValue {
        switch (template, value) {
        case (.string, .string), (.int, .int), (.bool, .bool), (.double, .double): return value
        case (.double, .int(let v)): return .double(Double(v))
        default: throw SettingsError.invalidValue(key, describe(value))
        }
    }

    /// A value typed as text (environment, menu), converted to the default's type.
    private static func coerce(_ raw: String, like template: TOMLValue, key: String) throws -> TOMLValue {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        switch template {
        case .string: return .string(raw)
        case .bool: return .bool(["1", "true", "yes", "on"].contains(trimmed.lowercased()))
        case .int:
            guard let v = Int(trimmed) else { throw SettingsError.invalidValue(key, raw) }
            return .int(v)
        case .double:
            guard let v = Double(trimmed), v.isFinite else { throw SettingsError.invalidValue(key, raw) }
            return .double(v)
        }
    }

    private static func describe(_ value: TOMLValue) -> String {
        switch value {
        case .string(let v): return TOMLSubset.quoted(v)
        case .int(let v): return String(v)
        case .double(let v): return String(v)
        case .bool(let v): return v ? "true" : "false"
        }
    }
}
