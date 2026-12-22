import Foundation

/// Values already used in the notes, with how many notes use each.
struct KnownValues: Equatable {
    var people: [ValueCount]
    var projects: [ValueCount]
    var tags: [ValueCount]

    static let none = KnownValues(people: [], projects: [], tags: [])
}

struct ExtractionInput {
    var notes: String            // summary sections, or a transcript excerpt for a note without a summary
    var actionLines: [String]    // the note's action items, numbered from 0 in the prompt
    var meetingDate: Date
    var myName: String
    var known: KnownValues
    var vocabulary: Vocabulary
    var model: String?           // nil → the configured or newest chat model
}

/// What the model said about one action item, by its number.
struct ActionDetail: Equatable {
    var index: Int
    var owner: String?
    var due: String?
}

struct Extraction: Equatable {
    var type: String
    var people: [String]
    var projects: [String]
    var tags: [String]
    var summary: String
    var actions: [ActionDetail]
}

protocol Organizing {
    func extract(_ input: ExtractionInput) async throws -> Extraction
}

enum ExtractionError: LocalizedError, Equatable {
    case badReply(String)

    var errorDescription: String? {
        switch self {
        case .badReply(let reply): return "The model's reply wasn't the JSON NoteTaker asked for: \(reply)"
        }
    }
}

/// Reads a meeting's notes with the chat model and returns its properties, in one
/// call whose reply Ollama constrains to a JSON schema. Everything the model says is
/// checked in code before it reaches a note (`clean`).
struct Extractor: Organizing {
    let client: OllamaClient
    let settings: Settings

    init(client: OllamaClient, settings: Settings) {
        self.client = client
        self.settings = settings
    }

    static var schema: [String: Any] {
        let strings: [String: Any] = ["type": "array", "items": ["type": "string"]]
        return [
            "type": "object",
            "properties": [
                "type": ["type": "string"],
                "people": strings,
                "projects": strings,
                "tags": strings,
                "summary": ["type": "string"],
                "actions": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "index": ["type": "integer"],
                            "owner": ["type": "string"],
                            "due": ["type": "string"],
                        ],
                        "required": ["index", "owner", "due"],
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
            "required": ["type", "people", "projects", "tags", "summary", "actions"],
        ]
    }

    func extract(_ input: ExtractionInput) async throws -> Extraction {
        let model: String
        if let chosen = input.model, !chosen.isEmpty {
            model = chosen
        } else {
            model = try await Summarizer(client: client, settings: settings).effectiveModel()
        }
        let messages = Self.messages(input)
        var format: Any = Self.schema
        var lastReply = ""
        for _ in 0..<2 {
            do {
                lastReply = try await client.chat(model: model, messages: messages, numCtx: settings.numCtx,
                                                  temperature: 0, format: format)
            } catch OllamaError.http(400, let body)
                        where format is [String: Any] && (body.lowercased().contains("format") || body.lowercased().contains("schema")) {
                // Servers from before structured outputs: plain JSON mode.
                format = "json"
                lastReply = try await client.chat(model: model, messages: messages, numCtx: settings.numCtx,
                                                  temperature: 0, format: format)
            }
            if let object = Self.jsonObject(lastReply) { return Self.clean(object, input: input) }
        }
        throw ExtractionError.badReply(String(lastReply.prefix(200)))
    }

    /// The reply as a JSON object, allowing for a ```json fence around it.
    static func jsonObject(_ reply: String) -> [String: Any]? {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
            if let fence = text.range(of: "```", options: .backwards) { text = String(text[..<fence.lowerBound]) }
        }
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: Prompt

    static func messages(_ input: ExtractionInput) -> [ChatMessage] {
        let types = input.vocabulary.types.joined(separator: ", ")
        let me = input.myName.isEmpty ? "" :
            " \(input.myName) is the person who recorded the meeting: they are \"You\", never one of the people."
        let system = """
        You organize meeting notes. Read the notes and reply with JSON only, following the schema.

        - type: one of: \(types). Use "Other" if none fits.
        - people: full names of the people who took part or were named. Never include speaker labels such as "You", "Them", "Speaker 1" or "Speaker 2".\(me) Use a known name when it's the same person.
        - projects: named projects, products or initiatives the meeting was about. Prefer known projects. Often there are none.
        - tags: at most 5 short lowercase topic tags. Prefer known tags; add a new tag only when none fits.
        - summary: one sentence of at most 25 words saying what happened or was decided.
        - actions: one entry per numbered action item: its number as index, its owner ("You" for the person who recorded the meeting, a person's name, or "" if unclear) and its due date as YYYY-MM-DD worked out from the meeting date ("" if none was given).

        Never invent anything that isn't in the notes. Never use a value listed under "Never use".
        """

        func counts(_ values: [ValueCount]) -> String {
            values.isEmpty ? "none yet" : values.prefix(100).map { "\($0.value) (\($0.count))" }.joined(separator: ", ")
        }
        var lines = ["Meeting date: \(promptDate.string(from: input.meetingDate))", ""]
        lines.append("Known people: \(counts(input.known.people))")
        lines.append("Known projects: \(counts(input.known.projects))")
        lines.append("Known tags: \(counts(input.known.tags))")
        let aliases = (input.vocabulary.people.merging(input.vocabulary.projects) { a, _ in a })
            .filter { !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
            .map { "\($0.key) (also called \($0.value.joined(separator: ", ")))" }
        if !aliases.isEmpty { lines.append("Same as: " + aliases.joined(separator: "; ")) }
        let dismissed = FacetKind.allCases.compactMap { kind -> String? in
            let values = input.vocabulary.dismissed[kind.rawValue] ?? []
            return values.isEmpty ? nil : "\(kind.rawValue): \(values.joined(separator: ", "))"
        }
        if !dismissed.isEmpty { lines.append("Never use: " + dismissed.joined(separator: "; ")) }
        lines.append("")
        lines.append("Action items:")
        if input.actionLines.isEmpty {
            lines.append("none")
        } else {
            for (index, line) in input.actionLines.enumerated() { lines.append("\(index). \(line)") }
        }
        lines.append("")
        lines.append("NOTES:")
        lines.append(input.notes)
        return [ChatMessage(role: "system", content: system),
                ChatMessage(role: "user", content: lines.joined(separator: "\n"))]
    }

    private static let promptDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd (EEEE)"
        return formatter
    }()

    // MARK: Checking the reply

    private static let speakerLabel = try! NSRegularExpression(
        pattern: #"^(speaker\s*\d+|you|them|me|everyone|unknown)$"#, options: .caseInsensitive)

    static func clean(_ reply: [String: Any], input: ExtractionInput) -> Extraction {
        let vocabulary = input.vocabulary
        let me = input.myName.trimmingCharacters(in: .whitespaces)
        let myFirstName = me.split(separator: " ").first.map(String.init) ?? ""

        func isLabel(_ value: String) -> Bool {
            speakerLabel.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        func isMe(_ value: String) -> Bool {
            guard !me.isEmpty else { return false }
            if value.caseInsensitiveCompare(me) == .orderedSame { return true }
            return !value.contains(" ") && !myFirstName.isEmpty && value.caseInsensitiveCompare(myFirstName) == .orderedSame
        }
        func strings(_ key: String) -> [String] {
            ((reply[key] as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        func unique(_ values: [String], _ kind: FacetKind, limit: Int) -> [String] {
            var out: [String] = []
            for value in values where !value.isEmpty {
                let canonical = vocabulary.canonical(value, kind)
                guard !canonical.isEmpty, !vocabulary.isDismissed(canonical, kind),
                      !out.contains(where: { $0.caseInsensitiveCompare(canonical) == .orderedSame }) else { continue }
                out.append(canonical)
                if out.count == limit { break }
            }
            return out
        }

        let people = unique(strings("people").filter { !isLabel($0) && !isMe($0) }, .person, limit: 10)
            .filter { !isMe($0) }
        let projects = unique(strings("projects"), .project, limit: 5)
        let tags = unique(strings("tags"), .tag, limit: 5)
        let rawType = (reply["type"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let type = rawType.isEmpty ? "Other" : vocabulary.canonical(rawType, .type)

        var summary = ((reply["summary"] as? String) ?? "")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        if summary.count > 200 {
            let cut = summary.prefix(200)
            summary = (cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)) + "…"
        }

        var actions: [ActionDetail] = []
        for case let item as [String: Any] in (reply["actions"] as? [Any]) ?? [] {
            let index: Int?
            if let number = item["index"] as? NSNumber { index = number.intValue }
            else if let text = item["index"] as? String { index = Int(text) }
            else { index = nil }
            guard let index, input.actionLines.indices.contains(index),
                  !actions.contains(where: { $0.index == index }) else { continue }
            let rawOwner = ((item["owner"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let owner: String?
            if rawOwner.isEmpty {
                owner = nil
            } else if ["me", "you", "myself", "i"].contains(rawOwner.lowercased()) || isMe(rawOwner) {
                owner = "You"
            } else if isLabel(rawOwner) {
                owner = nil
            } else {
                owner = vocabulary.canonical(rawOwner, .person)
            }
            let rawDue = ((item["due"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            actions.append(ActionDetail(index: index, owner: owner, due: ActionItem.isDate(rawDue) ? rawDue : nil))
        }

        return Extraction(type: type, people: people, projects: projects, tags: tags, summary: summary, actions: actions)
    }
}

/// Turning an extraction into a note's properties and annotated action items.
enum Organize {
    static func properties(_ extraction: Extraction, title: String, date: Date, durationMin: Int?) -> NoteProperties {
        NoteProperties(title: title, date: NoteDocument.propertyDateFormatter.string(from: date), durationMin: durationMin,
                       type: extraction.type, people: extraction.people, projects: extraction.projects,
                       tags: extraction.tags, summary: extraction.summary, status: .review)
    }

    /// Appends " — <owner>" to an item without an owner and " · due <date>" to one without
    /// a due date. The task text, and every other line, stays exactly as it was.
    static func annotate(_ text: String, items: [ActionItem], details: [ActionDetail]) -> String {
        var lines = text.components(separatedBy: "\n")
        for detail in details where items.indices.contains(detail.index) {
            let item = items[detail.index]
            guard lines.indices.contains(item.line) else { continue }
            if item.owner == nil, let owner = detail.owner, !owner.isEmpty { lines[item.line] += " — \(owner)" }
            if item.due == nil, let due = detail.due, !due.isEmpty { lines[item.line] += " · due \(due)" }
        }
        return lines.joined(separator: "\n")
    }

    /// What the model reads: the note's sections from "## Summary" on, or the start of
    /// the transcript when the note has no summary.
    static func input(for doc: NoteDocument, known: KnownValues, vocabulary: Vocabulary, myName: String,
                      model: String?, transcriptLimit: Int = 24_000) -> ExtractionInput {
        let lines = doc.body.components(separatedBy: "\n")
        let notes: String
        if !doc.summary.isEmpty, let start = lines.firstIndex(where: { $0.hasPrefix("## ") }) {
            notes = lines[start...].joined(separator: "\n")
        } else if !doc.transcript.isEmpty {
            notes = String(doc.transcript.prefix(transcriptLimit))
        } else {  // a note NoteTaker didn't make: its own text, without the heading and header lines
            let header = ["# ", "- **Recorded:**", "- **Duration:**", "- **Transcription:**", "> ⚠️"]
            notes = String(lines.filter { line in !header.contains { line.hasPrefix($0) } }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines).prefix(transcriptLimit))
        }
        return ExtractionInput(notes: notes, actionLines: doc.actionItems.map(\.task), meetingDate: doc.date ?? Date(),
                               myName: myName, known: known, vocabulary: vocabulary, model: model)
    }

    static func durationMinutes(_ seconds: Double) -> Int {
        max(1, Int((seconds / 60).rounded()))
    }
}
