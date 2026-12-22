import Foundation
import SQLite3

struct NoteFilter: Equatable {
    var status: NoteProperties.Status? = nil
    var kind: FacetKind? = nil
    var value: String? = nil

    static let all = NoteFilter()
    static let toReview = NoteFilter(status: .review)
}

struct NoteSummary: Equatable, Identifiable, Codable {
    var path: String
    var title: String
    var date: Date?
    var durationMin: Int?
    var type: String?
    var summary: String
    var status: NoteProperties.Status?
    var organized: Bool
    var parseError: Bool
    var id: String { path }
}

struct IndexedAction: Equatable, Identifiable {
    var path: String
    var noteTitle: String
    var noteDate: Date?
    var line: Int
    var task: String
    var owner: String?
    var due: String?
    var done: Bool
    var id: String { "\(path)#\(line)" }
}

struct SearchHit: Equatable, Identifiable {
    var note: NoteSummary
    var snippet: String
    var id: String { note.path }
}

struct SyncReport: Equatable {
    var added = 0, updated = 0, removed = 0, unchanged = 0
    var skipped: [String] = []
}

enum IndexError: LocalizedError {
    case sqlite(String)
    var errorDescription: String? {
        switch self { case .sqlite(let message): return "The search index failed: \(message)" }
    }
}

extension Settings {
    /// The search index: a cache rebuilt from the notes, so deleting it loses nothing.
    var indexFile: URL { homeDir.appendingPathComponent("index.sqlite") }
}

/// The search index over the notes folder: properties, people, projects, tags, action
/// items and full text, in SQLite. It only ever mirrors the files and can be rebuilt
/// from them at any time. Safe to use from several threads and processes.
final class NoteIndex: @unchecked Sendable {
    static let schemaVersion = 2

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open"
            sqlite3_close(db)
            db = nil
            throw IndexError.sqlite(message)
        }
        sqlite3_busy_timeout(db, 5000)
        try exec("PRAGMA journal_mode=WAL")
        try exec("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT)")
        let version = try rows("SELECT value FROM meta WHERE key = 'schema_version'") { $0.text(0) }.first
        if version != String(Self.schemaVersion) { try rebuildSchema() }
    }

    deinit { sqlite3_close_v2(db) }

    /// Empties the index in place (other connections keep working), ready for `sync`.
    func reset() throws { try rebuildSchema() }

    private func rebuildSchema() throws {
        try transaction {
            for table in ["notes", "facets", "actions", "notes_fts"] { try exec("DROP TABLE IF EXISTS \(table)") }
            try exec("""
            CREATE TABLE notes(path TEXT PRIMARY KEY, size INTEGER, mtime REAL, hash TEXT, title TEXT, date REAL,
                               duration INTEGER, type TEXT, status TEXT, summary TEXT, organized INTEGER, parse_error INTEGER)
            """)  // organized: 1 yes, 0 can be, 2 not NoteTaker's or nothing to read
            try exec("CREATE TABLE facets(path TEXT, kind TEXT, value TEXT)")
            try exec("CREATE INDEX facets_path ON facets(path)")
            try exec("CREATE INDEX facets_kind_value ON facets(kind, value)")
            try exec("CREATE TABLE actions(path TEXT, line INTEGER, task TEXT, owner TEXT, due TEXT, done INTEGER)")
            try exec("CREATE INDEX actions_path ON actions(path)")
            try exec("""
            CREATE VIRTUAL TABLE notes_fts USING fts5(path UNINDEXED, title, summary, body, transcript,
                                                      tokenize='porter unicode61')
            """)
            try run("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', ?)", [String(Self.schemaVersion)])
        }
    }

    // MARK: Writing

    /// The one form a note's path takes in the index (a folder listing can name the same
    /// file through a symlink, e.g. /private/var vs /var).
    static func key(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    func upsert(path rawPath: String, document doc: NoteDocument, size: Int64, modified: Double, hash: String) throws {
        let path = Self.key(rawPath)
        let properties = doc.properties
        let parseError: Bool
        if case .invalid = doc.block { parseError = true } else { parseError = false }
        var summary = properties?.summary ?? ""
        if summary.isEmpty {
            summary = doc.summary.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
            if summary.count > 200 { summary = String(summary.prefix(200)) + "…" }
        }
        try transaction {
            try deleteRows(path)
            try run("""
                INSERT INTO notes(path, size, mtime, hash, title, date, duration, type, status, summary, organized, parse_error)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [path, size, modified, hash, doc.title, doc.date?.timeIntervalSince1970, doc.durationMin,
                      properties?.type, properties?.status.rawValue, summary,
                      properties != nil ? 1 : doc.isOrganizable ? 0 : 2, parseError])
            if let properties {
                var facets: [(FacetKind, String)] = properties.people.map { (.person, $0) }
                facets += properties.projects.map { (.project, $0) }
                facets += properties.tags.map { (.tag, $0) }
                if !properties.type.isEmpty { facets.append((.type, properties.type)) }
                for (kind, value) in facets {
                    try run("INSERT INTO facets(path, kind, value) VALUES(?, ?, ?)", [path, kind.rawValue, value])
                }
            }
            for item in doc.actionItems {
                try run("INSERT INTO actions(path, line, task, owner, due, done) VALUES(?, ?, ?, ?, ?, ?)",
                        [path, item.line, item.task, item.owner, item.due, item.done])
            }
            let header = ["- **Recorded:**", "- **Duration:**", "- **Transcription:**"]
            let body = doc.body.components(separatedBy: "\n")
                .filter { line in !header.contains { line.hasPrefix($0) } }.joined(separator: "\n")
            try run("INSERT INTO notes_fts(path, title, summary, body, transcript) VALUES(?, ?, ?, ?, ?)",
                    [path, doc.title, summary, body, doc.transcript])
        }
    }

    func index(fileAt url: URL) throws {
        let snapshot = try NoteFile.read(url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        try upsert(path: url.path, document: NoteDocument(text: snapshot.text, fileName: url.lastPathComponent),
                   size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                   modified: (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                   hash: snapshot.hash)
    }

    func remove(path: String) throws {
        try transaction { try deleteRows(Self.key(path)) }
    }

    private func deleteRows(_ path: String) throws {
        for table in ["notes", "facets", "actions", "notes_fts"] {
            try run("DELETE FROM \(table) WHERE path = ?", [path])
        }
    }

    /// Brings the index in line with the folder's top-level .md files. Files that can't
    /// be read (not UTF-8, not downloaded from iCloud yet) are skipped, not fatal.
    func sync(notesDir: URL) throws -> SyncReport {
        var report = SyncReport()
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: notesDir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension.lowercased() == "md" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let known = Dictionary(uniqueKeysWithValues: try rows("SELECT path, size, mtime, hash FROM notes") {
            ($0.text(0) ?? "", (size: $0.int(1), mtime: $0.double(2), hash: $0.text(3) ?? ""))
        })
        var seen = Set<String>()
        for url in files {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let path = Self.key(url.path)
            seen.insert(path)
            let size = Int64(values.fileSize ?? 0)
            let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let row = known[path], row.size == size, row.mtime == mtime {
                report.unchanged += 1
                continue
            }
            guard let snapshot = try? NoteFile.read(url) else {
                report.skipped.append(url.lastPathComponent)
                continue
            }
            if let row = known[path], row.hash == snapshot.hash {
                try run("UPDATE notes SET size = ?, mtime = ? WHERE path = ?", [size, mtime, path])
                report.unchanged += 1
                continue
            }
            try upsert(path: path, document: NoteDocument(text: snapshot.text, fileName: url.lastPathComponent),
                       size: size, modified: mtime, hash: snapshot.hash)
            if known[path] == nil { report.added += 1 } else { report.updated += 1 }
        }
        for path in known.keys where !seen.contains(path) {
            try remove(path: path)
            report.removed += 1
        }
        return report
    }

    // MARK: Reading

    private static let noteColumns = "n.path, n.title, n.date, n.duration, n.type, n.summary, n.status, n.organized, n.parse_error"

    private static func summary(_ row: Row) -> NoteSummary {
        NoteSummary(path: row.text(0) ?? "", title: row.text(1) ?? "",
                    date: row.isNull(2) ? nil : Date(timeIntervalSince1970: row.double(2)),
                    durationMin: row.isNull(3) ? nil : Int(row.int(3)), type: row.text(4), summary: row.text(5) ?? "",
                    status: row.text(6).flatMap(NoteProperties.Status.init(rawValue:)),
                    organized: row.int(7) == 1, parseError: row.int(8) != 0)
    }

    /// SQL conditions and arguments for a filter, on notes aliased `n`.
    private static func conditions(_ filter: NoteFilter) -> (sql: String, args: [Any?]) {
        var sql = "", args: [Any?] = []
        if let status = filter.status {
            sql += " AND n.status = ?"
            args.append(status.rawValue)
        }
        if let kind = filter.kind, let value = filter.value {
            sql += " AND EXISTS(SELECT 1 FROM facets f WHERE f.path = n.path AND f.kind = ? AND f.value = ? COLLATE NOCASE)"
            args += [kind.rawValue, value]
        }
        return (sql, args)
    }

    func notes(_ filter: NoteFilter) throws -> [NoteSummary] {
        let (sql, args) = Self.conditions(filter)
        return try rows("SELECT \(Self.noteColumns) FROM notes n WHERE 1 = 1\(sql) ORDER BY n.date IS NULL, n.date DESC, n.path",
                        args, Self.summary)
    }

    func count(_ filter: NoteFilter) throws -> Int {
        let (sql, args) = Self.conditions(filter)
        return try rows("SELECT COUNT(*) FROM notes n WHERE 1 = 1\(sql)", args) { Int($0.int(0)) }.first ?? 0
    }

    func facets(_ kind: FacetKind) throws -> [ValueCount] {
        try rows("""
            SELECT value, COUNT(DISTINCT path) AS uses FROM facets WHERE kind = ?
            GROUP BY value ORDER BY uses DESC, value COLLATE NOCASE
            """, [kind.rawValue]) { ValueCount($0.text(0) ?? "", Int($0.int(1))) }
    }

    func known() throws -> KnownValues {
        KnownValues(people: try facets(.person), projects: try facets(.project), tags: try facets(.tag))
    }

    func actions(includeDone: Bool = false) throws -> [IndexedAction] {
        try rows("""
            SELECT a.path, n.title, n.date, a.line, a.task, a.owner, a.due, a.done
            FROM actions a JOIN notes n ON n.path = a.path
            \(includeDone ? "" : "WHERE a.done = 0")
            ORDER BY a.due IS NULL, a.due, n.date DESC, a.line
            """) { row in
            IndexedAction(path: row.text(0) ?? "", noteTitle: row.text(1) ?? "",
                          noteDate: row.isNull(2) ? nil : Date(timeIntervalSince1970: row.double(2)),
                          line: Int(row.int(3)), task: row.text(4) ?? "", owner: row.text(5), due: row.text(6),
                          done: row.int(7) != 0)
        }
    }

    private static let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+"#)

    /// Keyword search. Every word must appear (as a prefix); titles count most.
    func search(_ query: String, filter: NoteFilter = .all, limit: Int = 50) throws -> [SearchHit] {
        let words = Self.wordPattern.matches(in: query, range: NSRange(query.startIndex..., in: query))
            .compactMap { Range($0.range, in: query).map { String(query[$0]) } }
        guard !words.isEmpty else { return [] }
        let match = words.map { "\"\($0)\"*" }.joined(separator: " ")
        let (sql, args) = Self.conditions(filter)
        return try rows("""
            SELECT \(Self.noteColumns), snippet(notes_fts, -1, '', '', '…', 12)
            FROM notes_fts JOIN notes n ON n.path = notes_fts.path
            WHERE notes_fts MATCH ?\(sql)
            ORDER BY bm25(notes_fts, 0, 10, 5, 2, 1) LIMIT ?
            """, [match] + args + [limit]) { row in
            SearchHit(note: Self.summary(row), snippet: row.text(9) ?? "")
        }
    }

    func unorganizedPaths() throws -> [String] {
        try rows("SELECT path FROM notes WHERE organized = 0 AND parse_error = 0 ORDER BY date IS NULL, date") { $0.text(0) ?? "" }
    }

    // MARK: SQLite

    struct Row {
        let statement: OpaquePointer
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }
        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func error() -> IndexError { IndexError.sqlite(String(cString: sqlite3_errmsg(db))) }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    private func prepare(_ sql: String, _ args: [Any?]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error() }
        for (offset, arg) in args.enumerated() {
            let index = Int32(offset + 1)
            switch arg {
            case nil: sqlite3_bind_null(statement, index)
            case let value as String: sqlite3_bind_text(statement, index, value, -1, Self.transient)
            case let value as Bool: sqlite3_bind_int64(statement, index, value ? 1 : 0)
            case let value as Int: sqlite3_bind_int64(statement, index, Int64(value))
            case let value as Int64: sqlite3_bind_int64(statement, index, value)
            case let value as Double: sqlite3_bind_double(statement, index, value)
            default: sqlite3_bind_text(statement, index, String(describing: arg!), -1, Self.transient)
            }
        }
        return statement
    }

    private func run(_ sql: String, _ args: [Any?] = []) throws {
        lock.lock(); defer { lock.unlock() }
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error() }
    }

    private func rows<T>(_ sql: String, _ args: [Any?] = [], _ map: (Row) -> T) throws -> [T] {
        lock.lock(); defer { lock.unlock() }
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }
        var out: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW { out.append(map(Row(statement: statement))); continue }
            if step == SQLITE_DONE { return out }
            throw error()
        }
    }

    /// Runs `work` in one write transaction (BEGIN IMMEDIATE, so writers queue on the busy timeout).
    private func transaction(_ work: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            try work()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}
