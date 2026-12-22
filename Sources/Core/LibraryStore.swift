import Foundation

enum PropertyEdit: Equatable {
    case setType(String)
    case add(FacetKind, String)
    case remove(FacetKind, String)
    case setStatus(NoteProperties.Status)
    case setTitle(String)
}

struct NoteDetail {
    var summary: NoteSummary
    var document: NoteDocument
    /// Values this note has that no other note does, each with a similar existing value ("" if none).
    var newValues: [FacetKind: [String: String]]
}

struct OrganizeReport: Equatable {
    var organized: Int
    var failed: [String]
    var backup: URL?
    /// Why the run stopped before the end (Ollama went away), if it did.
    var stopped: String? = nil
}

struct LibraryCounts: Equatable {
    var review = 0
    var all = 0
    var openActions = 0
    var unorganized = 0
}

enum LibraryError: LocalizedError, Equatable {
    case noOrganizer
    case nothingToOrganize(String)
    case alreadyOrganizing
    var errorDescription: String? {
        switch self {
        case .noOrganizer: return "Organizing notes needs Ollama. Check Setup."
        case .nothingToOrganize(let name): return "\(name) has no summary, transcript or text to organize."
        case .alreadyOrganizing: return "Older notes are already being organized."
        }
    }
}

extension Settings {
    /// Copies of notes made before "Organize Older Notes" changes them.
    var backupsDir: URL { homeDir.appendingPathComponent("backups", isDirectory: true) }
}

/// Every read and edit the Library makes. Edits go through `NoteFile.update` (re-read,
/// targeted change, atomic write) and then refresh that note in the index.
actor LibraryStore {
    let settings: Settings
    private let index: NoteIndex
    private var organizingAll = false
    private let organizer: Organizing?
    private var vocabulary: Vocabulary
    /// Set when vocabulary.json exists but can't be read: it's then never overwritten.
    private(set) var vocabularyProblem: String?

    init(settings: Settings, organizer: Organizing?) throws {
        self.settings = settings
        self.organizer = organizer
        index = try NoteIndex(url: settings.indexFile)
        do {
            vocabulary = try Vocabulary.load(notesDir: settings.notesDir)
        } catch {
            vocabulary = .empty
            vocabularyProblem = "vocabulary.json can't be read (\(error.localizedDescription)), so name changes won't be remembered."
        }
    }

    // MARK: Reading

    func refresh() throws -> SyncReport {
        try index.sync(notesDir: settings.notesDir)
    }

    func counts() throws -> LibraryCounts {
        LibraryCounts(review: try index.count(.toReview), all: try index.count(.all),
                      openActions: try index.actions().count, unorganized: try index.unorganizedPaths().count)
    }

    func notes(_ filter: NoteFilter) throws -> [NoteSummary] { try index.notes(filter) }

    func search(_ query: String, filter: NoteFilter) throws -> [SearchHit] {
        try index.search(query, filter: filter)
    }

    func facets(_ kind: FacetKind) throws -> [ValueCount] { try index.facets(kind) }

    func actions(includeDone: Bool) throws -> [IndexedAction] { try index.actions(includeDone: includeDone) }

    func types() -> [String] { vocabulary.types }

    func detail(path: String) throws -> NoteDetail {
        let url = URL(fileURLWithPath: path)
        let doc = NoteDocument(text: try NoteFile.read(url).text, fileName: url.lastPathComponent)
        let key = NoteIndex.key(path)
        let summary = try index.notes(.all).first { $0.path == key }
            ?? NoteSummary(path: path, title: doc.title, date: doc.date, durationMin: doc.durationMin,
                           type: doc.properties?.type, summary: doc.properties?.summary ?? "",
                           status: doc.properties?.status, organized: doc.properties != nil, parseError: false)
        var newValues: [FacetKind: [String: String]] = [:]
        if let properties = doc.properties {
            for (kind, values) in [(FacetKind.person, properties.people), (.project, properties.projects), (.tag, properties.tags)] {
                let counts = try index.facets(kind)
                for value in values {
                    let uses = counts.first { $0.value.caseInsensitiveCompare(value) == .orderedSame }?.count ?? 0
                    guard uses <= 1 else { continue }
                    let others = counts.filter { $0.value.caseInsensitiveCompare(value) != .orderedSame }.map(\.value)
                    newValues[kind, default: [:]][value] = Vocabulary.similar(value, in: others) ?? ""
                }
            }
        }
        return NoteDetail(summary: summary, document: doc, newValues: newValues)
    }

    // MARK: Editing

    func edit(path: String, _ edit: PropertyEdit) throws {
        let vocabulary = self.vocabulary
        try changeProperties(path) { Self.apply(edit, to: &$0, vocabulary: vocabulary) }
    }

    func setAction(path: String, line: Int, task: String, done: Bool) throws {
        let url = URL(fileURLWithPath: path)
        try NoteFile.update(url) { NoteDocument(text: $0, fileName: url.lastPathComponent).withAction(line: line, expecting: task, done: done) }
        try index.index(fileAt: url)
    }

    /// Renames a value in every note that has it; for people and projects the old name
    /// is remembered as an alias. Returns how many notes changed.
    func rename(_ kind: FacetKind, from old: String, to new: String) throws -> Int {
        let target = kind == .tag ? Vocabulary.normalizedTag(new) : new.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return 0 }
        var changed = 0
        for note in try index.notes(NoteFilter(kind: kind, value: old)) where !note.parseError {
            try changeProperties(note.path) { properties in
                func renamed(_ values: [String]) -> [String] {
                    var out: [String] = []
                    for value in values {
                        let next = value.caseInsensitiveCompare(old) == .orderedSame ? target : value
                        if !out.contains(where: { $0.caseInsensitiveCompare(next) == .orderedSame }) { out.append(next) }
                    }
                    return out
                }
                switch kind {
                case .person: properties.people = renamed(properties.people)
                case .project: properties.projects = renamed(properties.projects)
                case .tag: properties.tags = renamed(properties.tags)
                case .type: if properties.type.caseInsensitiveCompare(old) == .orderedSame { properties.type = target }
                }
            }
            changed += 1
        }
        switch kind {
        case .person, .project:
            vocabulary.alias(old, to: target, kind)
        case .type:
            if let position = vocabulary.types.firstIndex(where: { $0.caseInsensitiveCompare(old) == .orderedSame }) {
                if vocabulary.types.contains(target) { vocabulary.types.remove(at: position) } else { vocabulary.types[position] = target }
            }
        case .tag:
            break
        }
        try saveVocabulary()
        return changed
    }

    /// Removes a suggested value from the note and never suggests it again.
    func reject(_ kind: FacetKind, _ value: String, path: String) throws {
        try edit(path: path, .remove(kind, value))
        vocabulary.dismiss(value, kind)
        try saveVocabulary()
    }

    func setTypes(_ types: [String]) throws {
        let cleaned = types.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        vocabulary.types = cleaned.isEmpty ? Vocabulary.defaultTypes : cleaned
        try saveVocabulary()
    }

    // MARK: Organizing

    /// Adds properties from the model to a note. Only the properties block changes.
    func organize(path: String) async throws {
        guard let organizer else { throw LibraryError.noOrganizer }
        let url = URL(fileURLWithPath: path)
        let doc = NoteDocument(text: try NoteFile.read(url).text, fileName: url.lastPathComponent)
        if case .invalid = doc.block { throw NoteEditError.invalidProperties(url.lastPathComponent) }
        let input = Organize.input(for: doc, known: try index.known(), vocabulary: vocabulary,
                                   myName: settings.myName, model: nil)
        guard !input.notes.isEmpty else { throw LibraryError.nothingToOrganize(url.lastPathComponent) }
        let extraction = try await organizer.extract(input)
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        try NoteFile.update(url) { text in
            let current = NoteDocument(text: text, fileName: url.lastPathComponent)
            var properties = Organize.properties(extraction, title: current.title, date: current.date ?? modified ?? Date(),
                                                 durationMin: current.durationMin)
            if case .valid(let block) = current.block { properties = properties.keepingValues(of: block) }
            return current.withProperties(properties)
        }
        try index.index(fileAt: url)
    }

    /// Organizes every note without properties, after copying them all to a backup folder.
    /// Stops at once if Ollama can't be reached; other failures are listed and skipped.
    func organizeAll(progress: @escaping @Sendable (Int, Int) -> Void) async throws -> OrganizeReport {
        guard organizer != nil else { throw LibraryError.noOrganizer }
        guard !organizingAll else { throw LibraryError.alreadyOrganizing }
        organizingAll = true
        defer { organizingAll = false }
        _ = try refresh()
        let paths = try index.unorganizedPaths()
        guard !paths.isEmpty else { return OrganizeReport(organized: 0, failed: [], backup: nil) }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let backup = NoteWriter.uniqueURL(settings.backupsDir.appendingPathComponent(formatter.string(from: Date()), isDirectory: true))
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        for path in paths {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.copyItem(at: url, to: backup.appendingPathComponent(url.lastPathComponent))
        }

        var organized = 0
        var failed: [String] = []
        for (offset, path) in paths.enumerated() {
            do {
                try await organize(path: path)
                organized += 1
            } catch let error as OllamaError {
                switch error {
                case .unreachable, .modelMissing, .noModels:  // the rest would fail the same way
                    return OrganizeReport(organized: organized, failed: failed, backup: backup,
                                          stopped: error.localizedDescription)
                default: failed.append(URL(fileURLWithPath: path).lastPathComponent)
                }
            } catch let error as URLError where [.timedOut, .cannotConnectToHost, .networkConnectionLost].contains(error.code) {
                return OrganizeReport(organized: organized, failed: failed, backup: backup,
                                      stopped: error.localizedDescription)
            } catch {
                failed.append(URL(fileURLWithPath: path).lastPathComponent)
            }
            progress(offset + 1, paths.count)
        }
        return OrganizeReport(organized: organized, failed: failed, backup: backup)
    }

    // MARK: Helpers

    /// Applies `change` to a note's properties (made from the note when it has none yet).
    private func changeProperties(_ path: String, _ change: (inout NoteProperties) -> Void) throws {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        if case .invalid = NoteDocument(text: try NoteFile.read(url).text, fileName: name).block {
            throw NoteEditError.invalidProperties(name)
        }
        try NoteFile.update(url) { text in
            let doc = NoteDocument(text: text, fileName: name)
            var properties = doc.properties ?? Self.freshProperties(doc)
            if doc.properties == nil, case .valid(let block) = doc.block { properties = properties.keepingValues(of: block) }
            change(&properties)
            return doc.withProperties(properties)
        }
        try index.index(fileAt: url)
    }

    private static func freshProperties(_ doc: NoteDocument) -> NoteProperties {
        NoteProperties(title: doc.title, date: doc.date.map { NoteDocument.propertyDateFormatter.string(from: $0) } ?? "",
                       durationMin: doc.durationMin, type: "Other", people: [], projects: [], tags: [],
                       summary: "", status: .review)
    }

    private static func apply(_ edit: PropertyEdit, to properties: inout NoteProperties, vocabulary: Vocabulary) {
        func adding(_ value: String, to values: [String]) -> [String] {
            values.contains { $0.caseInsensitiveCompare(value) == .orderedSame } || value.isEmpty ? values : values + [value]
        }
        func removing(_ value: String, from values: [String]) -> [String] {
            values.filter { $0.caseInsensitiveCompare(value) != .orderedSame }
        }
        switch edit {
        case .setType(let type):
            properties.type = vocabulary.canonical(type, .type)
        case .add(let kind, let raw):
            let value = vocabulary.canonical(raw, kind)
            switch kind {
            case .person: properties.people = adding(value, to: properties.people)
            case .project: properties.projects = adding(value, to: properties.projects)
            case .tag: properties.tags = adding(value, to: properties.tags)
            case .type: properties.type = value
            }
        case .remove(let kind, let value):
            switch kind {
            case .person: properties.people = removing(value, from: properties.people)
            case .project: properties.projects = removing(value, from: properties.projects)
            case .tag: properties.tags = removing(value, from: properties.tags)
            case .type: properties.type = "Other"
            }
        case .setStatus(let status):
            properties.status = status
            properties.otherStatus = nil
        case .setTitle(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { properties.title = trimmed }
        }
    }

    private func saveVocabulary() throws {
        guard vocabularyProblem == nil else { return }
        try vocabulary.save(notesDir: settings.notesDir)
    }
}
