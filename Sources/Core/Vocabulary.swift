import Foundation

/// The kinds of values a note's properties list.
enum FacetKind: String, Codable, CaseIterable {
    case person, project, tag, type
}

struct ValueCount: Equatable, Codable {
    var value: String
    var count: Int

    init(_ value: String, _ count: Int) {
        self.value = value
        self.count = count
    }
}

/// What can't be read back from the notes themselves: who is who (aliases), the
/// meeting types, and suggestions the user turned down. Stored as
/// `<notes folder>/.notetaker/vocabulary.json`, so it travels with the notes.
struct Vocabulary: Codable, Equatable {
    var people: [String: [String]]       // canonical name → aliases
    var projects: [String: [String]]
    var types: [String]
    var dismissed: [String: [String]]    // FacetKind.rawValue → values never to suggest

    static let defaultTypes = ["Interview", "1:1", "Team meeting", "Class", "Call", "Other"]
    static let empty = Vocabulary(people: [:], projects: [:], types: defaultTypes, dismissed: [:])

    init(people: [String: [String]], projects: [String: [String]], types: [String], dismissed: [String: [String]]) {
        self.people = people
        self.projects = projects
        self.types = types
        self.dismissed = dismissed
    }

    /// Missing fields take their defaults, so a hand-edited file keeps working.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        people = try container.decodeIfPresent([String: [String]].self, forKey: .people) ?? [:]
        projects = try container.decodeIfPresent([String: [String]].self, forKey: .projects) ?? [:]
        let types = try container.decodeIfPresent([String].self, forKey: .types) ?? []
        self.types = types.isEmpty ? Self.defaultTypes : types
        dismissed = try container.decodeIfPresent([String: [String]].self, forKey: .dismissed) ?? [:]
    }

    static func fileURL(notesDir: URL) -> URL {
        notesDir.appendingPathComponent(".notetaker", isDirectory: true).appendingPathComponent("vocabulary.json")
    }

    static func load(notesDir: URL) throws -> Vocabulary {
        let url = fileURL(notesDir: notesDir)
        guard FileManager.default.fileExists(atPath: url.path) else { return .empty }
        return try JSONDecoder().decode(Vocabulary.self, from: Data(contentsOf: url))
    }

    func save(notesDir: URL) throws {
        let url = Self.fileURL(notesDir: notesDir)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    // MARK: Names

    /// The form a value is stored in: the canonical name for a known person or project
    /// (or one of its aliases), a normalized tag, or a type from the list ("Other" if none).
    func canonical(_ value: String, _ kind: FacetKind) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .person: return Self.canonicalName(trimmed, in: people)
        case .project: return Self.canonicalName(trimmed, in: projects)
        case .tag: return Self.normalizedTag(trimmed)
        case .type:
            return types.first { $0.caseInsensitiveCompare(trimmed) == .orderedSame } ?? "Other"
        }
    }

    static func normalizedTag(_ value: String) -> String {
        var tag = value.lowercased()
        while tag.hasPrefix("#") { tag.removeFirst() }
        tag = tag.replacingOccurrences(of: "[\\s_]+", with: "-", options: .regularExpression)
        return tag.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// A name's canonical form: an exact entry first, else the entry listing it as an
    /// alias (in a fixed order, so every run picks the same one).
    private static func canonicalName(_ value: String, in table: [String: [String]]) -> String {
        if let key = table.keys.sorted().first(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) { return key }
        for key in table.keys.sorted()
        where table[key]!.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            return key
        }
        return value
    }

    func isDismissed(_ value: String, _ kind: FacetKind) -> Bool {
        (dismissed[kind.rawValue] ?? []).contains { $0.caseInsensitiveCompare(value) == .orderedSame }
    }

    mutating func dismiss(_ value: String, _ kind: FacetKind) {
        guard !isDismissed(value, kind) else { return }
        dismissed[kind.rawValue, default: []].append(value)
    }

    /// `old` (and its own aliases) become aliases of `new`. People and projects only.
    mutating func alias(_ old: String, to new: String, _ kind: FacetKind) {
        switch kind {
        case .person: Self.alias(old, to: new, in: &people)
        case .project: Self.alias(old, to: new, in: &projects)
        case .tag, .type: break
        }
    }

    private static func alias(_ old: String, to target: String, in table: inout [String: [String]]) {
        // Renaming to a name that is itself an alias means renaming to that alias's entry.
        let new = canonicalName(target, in: table)
        var moved: [String] = []
        if let key = table.keys.first(where: { $0.caseInsensitiveCompare(old) == .orderedSame }), key != new {
            moved = table.removeValue(forKey: key) ?? []
        }
        for key in table.keys where key != new {  // a name is an alias of one entry only
            table[key]!.removeAll { name in ([old] + moved).contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
        }
        var aliases = table[new] ?? []
        for name in [old] + moved where name.caseInsensitiveCompare(new) != .orderedSame
            && !aliases.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            aliases.append(name)
        }
        table[new] = aliases
    }

    // MARK: Near-duplicates

    /// An existing value `value` is probably a variant of: different case, a plural,
    /// or a typo. Never `value` itself; both must be at least 4 characters.
    static func similar(_ value: String, in existing: [String]) -> String? {
        let a = value.lowercased()
        guard a.count >= 4 else { return nil }
        var best: (value: String, score: Int)?
        for candidate in existing where candidate != value {
            let b = candidate.lowercased()
            guard b.count >= 4 else { continue }
            let score: Int
            if a == b {
                score = 0
            } else if a == b + "s" || b == a + "s" || a == b + "es" || b == a + "es" {
                score = 1
            } else {
                let limit = a.count >= 8 && b.count >= 8 ? 2 : 1
                let distance = editDistance(a, b, limit: limit)
                guard distance <= limit else { continue }
                score = distance + 1
            }
            if best == nil || score < best!.score { best = (candidate, score) }
        }
        return best?.value
    }

    /// Levenshtein distance, stopping early once it's over `limit`.
    private static func editDistance(_ a: String, _ b: String, limit: Int) -> Int {
        let x = Array(a), y = Array(b)
        if abs(x.count - y.count) > limit { return limit + 1 }
        var previous = Array(0...y.count)
        for i in 1...x.count {
            var current = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...y.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            if current.min()! > limit { return limit + 1 }
            previous = current
        }
        return previous[y.count]
    }
}
