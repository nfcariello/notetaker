import Foundation

/// A note's properties block: the YAML between a "---" first line and the next "---"
/// line, the format Obsidian also reads and writes.
///
/// Only a small subset of YAML is understood, and only for the keys NoteTaker reads.
/// Every other key keeps its raw lines, so values NoteTaker doesn't know (nested maps,
/// comments, odd quoting) survive any change byte for byte.
struct Frontmatter: Equatable {
    /// One top-level key and its raw lines: the `key:` line plus the indented, list,
    /// blank and comment lines under it.
    struct Entry: Equatable {
        var key: String
        var lines: [String]
    }

    enum Parsed: Equatable {
        case absent
        case valid(Frontmatter)
        case invalid(String)
    }

    var entries: [Entry]

    /// Keys NoteTaker reads; a block whose value for one of these can't be read is invalid.
    static let scalarKeys: Set<String> = ["title", "date", "duration_min", "type", "summary", "status", "notetaker"]
    static let listKeys: Set<String> = ["people", "projects", "tags"]

    /// Splits a note ("\n" line endings) into its properties block and the text after it.
    static func parse(_ note: String) -> (block: Parsed, body: String) {
        guard note.hasPrefix("---\n") || note == "---" else { return (.absent, note) }
        var lines = note.components(separatedBy: "\n")
        lines.removeFirst()
        guard let close = lines.firstIndex(where: { isFence($0) }) else {
            return (.invalid("The properties block has no closing ---."), note)
        }
        let body = lines[(close + 1)...].joined(separator: "\n")
        var entries: [Entry] = []
        for line in lines[..<close] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("#")
                || line.hasPrefix(" ") || line.hasPrefix("\t") || line == "-" || line.hasPrefix("- ") {
                let indented = line.hasPrefix(" ") || line.hasPrefix("\t") || line == "-" || line.hasPrefix("- ")
                if entries.isEmpty {
                    if indented { return (.invalid("A properties line isn't under any key: \(line)"), note) }
                    entries.append(Entry(key: "", lines: [line]))  // leading blank or comment lines
                } else {
                    entries[entries.count - 1].lines.append(line)
                }
                continue
            }
            guard let key = keyOf(line) else {
                return (.invalid("A properties line isn't `key: value`: \(line)"), note)
            }
            entries.append(Entry(key: key, lines: [line]))
        }
        let block = Frontmatter(entries: entries)
        for entry in entries {
            if scalarKeys.contains(entry.key) && block.scalar(entry.key) == nil {
                return (.invalid("The value of \(entry.key) can't be read."), note)
            }
            if listKeys.contains(entry.key) && block.list(entry.key) == nil {
                return (.invalid("The value of \(entry.key) can't be read."), note)
            }
        }
        return (.valid(block), body)
    }

    // MARK: Reading

    /// A single-line value; nil when the key is missing or its value isn't one scalar.
    func scalar(_ key: String) -> String? {
        guard let entry = entries.first(where: { $0.key == key }) else { return nil }
        guard entry.lines.dropFirst().allSatisfy(Self.isIgnorable) else { return nil }
        let value = Self.value(of: entry.lines[0])
        if value.hasPrefix("[") || value.hasPrefix("{") || value == "|" || value == ">" { return nil }
        return Self.parseScalar(value)?.value
    }

    /// A block list, a [flow] list, or a scalar read as a one-item list.
    func list(_ key: String) -> [String]? {
        guard let entry = entries.first(where: { $0.key == key }) else { return nil }
        let value = Self.value(of: entry.lines[0])
        let rest = entry.lines.dropFirst()
        if value.hasPrefix("[") {
            guard rest.allSatisfy(Self.isIgnorable) else { return nil }
            return Self.parseFlowList(value)
        }
        if value.isEmpty || value.hasPrefix("#") {
            var items: [String] = []
            for line in rest {
                if Self.isIgnorable(line) { continue }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed == "-" || trimmed.hasPrefix("- ") else { return nil }
                let item = trimmed == "-" ? "" : String(trimmed.dropFirst(2))
                guard let parsed = Self.parseScalar(item.trimmingCharacters(in: .whitespaces)) else { return nil }
                if !parsed.value.isEmpty { items.append(parsed.value) }
            }
            return items
        }
        guard rest.allSatisfy(Self.isIgnorable), let parsed = Self.parseScalar(value) else { return nil }
        return parsed.value.isEmpty ? [] : [parsed.value]
    }

    // MARK: Writing

    mutating func set(_ key: String, scalar: String?) {
        guard let scalar else {
            entries.removeAll { $0.key == key }
            return
        }
        replace(key, with: ["\(key): \(Self.render(scalar))"])
    }

    mutating func set(_ key: String, list: [String]) {
        replace(key, with: list.isEmpty ? ["\(key): []"] : ["\(key):"] + list.map { "  - \(Self.render($0))" })
    }

    var text: String {
        let lines = entries.flatMap(\.lines)
        return "---\n" + lines.map { $0 + "\n" }.joined() + "---\n"
    }

    private mutating func replace(_ key: String, with lines: [String]) {
        if let index = entries.firstIndex(where: { $0.key == key }) {
            entries[index].lines = lines
        } else {
            entries.append(Entry(key: key, lines: lines))
        }
    }

    // MARK: Helpers

    private static func isFence(_ line: String) -> Bool {
        line.hasPrefix("---") && line.dropFirst(3).allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
    }

    private static func isIgnorable(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix("#")
    }

    /// The key of a `key:` or `key: value` line.
    private static func keyOf(_ line: String) -> String? {
        var searchStart = line.startIndex
        while let colon = line[searchStart...].firstIndex(of: ":") {
            let after = line.index(after: colon)
            if after == line.endIndex || line[after] == " " || line[after] == "\t" {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces)
                if key.isEmpty || key.hasPrefix("\"") || key.hasPrefix("'") { return nil }
                return key
            }
            searchStart = after
        }
        return nil
    }

    /// The text after "key:" on an entry's first line, trimmed.
    private static func value(of line: String) -> String {
        guard let key = keyOf(line), let range = line.range(of: key) else { return "" }
        let rest = line[range.upperBound...].dropFirst()  // the colon
        return rest.trimmingCharacters(in: .whitespaces)
    }

    /// A plain, 'single' or "double" quoted scalar, and the text after it.
    static func parseScalar(_ text: String) -> (value: String, rest: Substring)? {
        if text.hasPrefix("\"") {
            var out = ""
            var index = text.index(after: text.startIndex)
            while index < text.endIndex {
                let char = text[index]
                if char == "\"" {
                    let rest = text[text.index(after: index)...]
                    return isTrailer(rest) ? (out, rest) : nil
                }
                if char == "\\" {
                    index = text.index(after: index)
                    guard index < text.endIndex else { return nil }
                    switch text[index] {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "/": out.append("/")
                    default: out.append("\\"); out.append(text[index])
                    }
                } else {
                    out.append(char)
                }
                index = text.index(after: index)
            }
            return nil
        }
        if text.hasPrefix("'") {
            var out = ""
            var index = text.index(after: text.startIndex)
            while index < text.endIndex {
                let char = text[index]
                if char == "'" {
                    let next = text.index(after: index)
                    if next < text.endIndex && text[next] == "'" {
                        out.append("'")
                        index = text.index(after: next)
                        continue
                    }
                    let rest = text[next...]
                    return isTrailer(rest) ? (out, rest) : nil
                }
                out.append(char)
                index = text.index(after: index)
            }
            return nil
        }
        // Plain: up to a " #" comment.
        var value = Substring(text)
        if let comment = text.range(of: " #") { value = text[..<comment.lowerBound] }
        if text.hasPrefix("#") { value = "" }
        return (value.trimmingCharacters(in: .whitespaces), "")
    }

    /// Nothing, or only spaces and a comment.
    private static func isTrailer(_ rest: Substring) -> Bool {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix("#")
    }

    private static func parseFlowList(_ text: String) -> [String]? {
        var items: [String] = []
        var rest = Substring(text.dropFirst()).drop { $0 == " " }
        if rest.hasPrefix("]") { return isTrailer(rest.dropFirst()) ? [] : nil }
        while true {
            rest = rest.drop { $0 == " " }
            let item: String
            if rest.hasPrefix("\"") || rest.hasPrefix("'") {
                // Quoted item: find its end by parsing, then expect , or ].
                guard let (value, after) = parseQuotedPrefix(String(rest)) else { return nil }
                item = value
                rest = after.drop { $0 == " " }
            } else {
                guard let end = rest.firstIndex(where: { $0 == "," || $0 == "]" }) else { return nil }
                item = rest[..<end].trimmingCharacters(in: .whitespaces)
                rest = rest[end...]
            }
            if !item.isEmpty { items.append(item) }
            if rest.hasPrefix(",") { rest = rest.dropFirst(); continue }
            if rest.hasPrefix("]") { return isTrailer(rest.dropFirst()) ? items : nil }
            return nil
        }
    }

    /// A quoted scalar at the start of `text`, and the text after the closing quote.
    private static func parseQuotedPrefix(_ text: String) -> (String, Substring)? {
        let quote = text.first!
        var index = text.index(after: text.startIndex)
        var out = ""
        while index < text.endIndex {
            let char = text[index]
            if quote == "\"" && char == "\\" {
                index = text.index(after: index)
                guard index < text.endIndex else { return nil }
                switch text[index] {
                case "n": out.append("\n")
                case "t": out.append("\t")
                default: out.append(text[index])
                }
            } else if char == quote {
                let next = text.index(after: index)
                if quote == "'" && next < text.endIndex && text[next] == "'" {
                    out.append("'")
                    index = text.index(after: next)
                    continue
                }
                return (out, text[next...])
            } else {
                out.append(char)
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// A value as YAML: plain when that reads back the same, else double-quoted.
    static func render(_ value: String) -> String {
        let special: Set<Character> = ["-", "?", ":", ",", "[", "]", "{", "}", "#", "&", "*", "!", "|", ">",
                                       "'", "\"", "%", "@", "`", " "]
        let needsQuotes = value.isEmpty
            || value.contains(": ") || value.contains(" #") || value.contains("\"")
            || special.contains(value.first!) || value.hasSuffix(" ") || value.hasSuffix(":")
            || value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        guard needsQuotes else { return value }
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F { out += " " } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
}

/// The properties NoteTaker writes into a note.
struct NoteProperties: Equatable {
    enum Status: String, Codable { case review, done }

    static let schemaVersion = 1

    var title: String
    var date: String            // "yyyy-MM-dd'T'HH:mm", local time
    var durationMin: Int?
    var type: String
    var people: [String]
    var projects: [String]
    var tags: [String]
    var summary: String
    var status: Status

    init(title: String, date: String, durationMin: Int?, type: String, people: [String],
         projects: [String], tags: [String], summary: String, status: Status) {
        self.title = title
        self.date = date
        self.durationMin = durationMin
        self.type = type
        self.people = people
        self.projects = projects
        self.tags = tags
        self.summary = summary
        self.status = status
    }

    /// The properties of a block NoteTaker wrote (one with a `notetaker` key).
    init?(_ block: Frontmatter) {
        guard block.scalar("notetaker") != nil else { return nil }
        title = block.scalar("title") ?? ""
        date = block.scalar("date") ?? ""
        durationMin = block.scalar("duration_min").flatMap { Int($0) }
        type = block.scalar("type") ?? ""
        people = block.list("people") ?? []
        projects = block.list("projects") ?? []
        tags = block.list("tags") ?? []
        summary = block.scalar("summary") ?? ""
        status = block.scalar("status").flatMap(Status.init(rawValue:)) ?? .review
    }

    /// Sets NoteProperties' keys in `block`; keys it didn't have are added in schema order.
    func write(into block: inout Frontmatter) {
        block.set("title", scalar: title)
        block.set("date", scalar: date)
        block.set("duration_min", scalar: durationMin.map(String.init))
        block.set("type", scalar: type)
        block.set("people", list: people)
        block.set("projects", list: projects)
        block.set("tags", list: tags)
        block.set("summary", scalar: summary)
        block.set("status", scalar: status.rawValue)
        block.set("notetaker", scalar: String(Self.schemaVersion))
    }
}
