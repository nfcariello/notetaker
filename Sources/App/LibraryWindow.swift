// LibraryWindow.swift: the "NoteTaker Library" window. A sidebar (To Review, All
// Notes, Action Items, then people, projects, types and tags), a list of notes, and
// the selected note: its properties to review and edit, and its body with tickable
// action items. Every change goes through LibraryStore, which edits the note file.

import AppKit
import SwiftUI

// MARK: - Model

@MainActor
final class LibraryModel: ObservableObject {
    enum Section: Hashable {
        case review, all, actions
        case facet(FacetKind, String)
    }

    @Published var section: Section = .review {
        didSet { if section != oldValue { Task { await refreshList() } } }
    }
    @Published var query = ""
    @Published var mineOnly = false
    @Published var selection: String? {
        didSet { if selection != oldValue { Task { await loadDetail() } } }
    }
    @Published var organizerReady: Bool
    @Published var error: String?
    @Published private(set) var notes: [NoteSummary] = []
    @Published private(set) var hits: [SearchHit] = []
    @Published private(set) var actions: [IndexedAction] = []
    @Published private(set) var facets: [FacetKind: [ValueCount]] = [:]
    @Published private(set) var counts = LibraryCounts()
    @Published private(set) var types: [String] = Vocabulary.defaultTypes
    @Published private(set) var detail: NoteDetail?
    @Published private(set) var organizing: (done: Int, total: Int)?
    @Published private(set) var vocabularyProblem: String?
    /// "kind:value" suggestions the user kept this session (their "new" badge is hidden).
    @Published private(set) var kept: Set<String> = []

    // Window state. It lives here because this app builds without Xcode, and SwiftUI's
    // State property wrapper is a macro whose plugin only ships with Xcode.
    @Published var searchDraft = ""
    @Published var renaming: (kind: FacetKind, value: String)?
    @Published var renameText = ""
    @Published var typesText: String?
    @Published var adding: [FacetKind: String] = [:]
    /// Whether the note detail shows the full transcript.
    @Published var transcriptExpanded = false

    let settings: Settings
    let store: LibraryStore
    var onCheckSetup: () -> Void = {}

    init(settings: Settings, organizer: Organizing?, organizerReady: Bool = true) throws {
        self.settings = settings
        self.organizerReady = organizerReady
        store = try LibraryStore(settings: settings, organizer: organizer)
    }

    var filter: NoteFilter {
        switch section {
        case .review: return .toReview
        case .all, .actions: return .all
        case .facet(let kind, let value): return NoteFilter(kind: kind, value: value)
        }
    }

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var reloadGeneration = 0

    /// Re-reads the folder, then everything the window shows. Reloads overlap (each edit
    /// and the folder watcher start one); only the newest one's results are shown.
    func reload() async {
        reloadGeneration += 1
        let generation = reloadGeneration
        do {
            _ = try await store.refresh()
            let counts = try await store.counts()
            var facets: [FacetKind: [ValueCount]] = [:]
            for kind in FacetKind.allCases { facets[kind] = try await store.facets(kind) }
            let types = await store.types()
            let problem = await store.vocabularyProblem
            guard generation == reloadGeneration else { return }
            self.counts = counts
            self.facets = facets
            self.types = types
            vocabularyProblem = problem
            try await loadList()
            await loadDetail()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func refreshList() async {
        do { try await loadList() } catch { self.error = error.localizedDescription }
    }

    private func loadList() async throws {
        if isSearching {
            // Search covers every note, whatever the sidebar shows (the search bar sits
            // above all the columns).
            hits = try await store.search(query, filter: .all)
            return
        }
        hits = []
        switch section {
        case .actions:
            actions = try await store.actions(includeDone: false)
        case .facet(.person, _):
            notes = try await store.notes(filter)
            actions = try await store.actions(includeDone: false)
        default:
            notes = try await store.notes(filter)
        }
    }

    func loadDetail() async {
        guard let selection else { detail = nil; return }
        do {
            detail = try await store.detail(path: selection)
        } catch {
            detail = nil
            self.error = error.localizedDescription
        }
    }

    /// Selects a note (nil clears) and waits for its detail to load.
    func select(_ path: String?) async {
        selection = path.map(NoteIndex.key)
        await loadDetail()
    }

    /// Shows a note: in To Review when it's waiting there, else in All Notes.
    func show(note path: String) async {
        query = ""
        let key = NoteIndex.key(path)
        _ = try? await store.refresh()
        let waiting = (try? await store.notes(.toReview))?.contains { $0.path == key } ?? false
        section = waiting ? .review : .all
        selection = key
        await reload()
    }

    // MARK: Action items

    var visibleActions: [IndexedAction] { mineOnly ? actions.filter { $0.owner == "You" } : actions }

    static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    func actionGroups(today: Date = Date()) -> [(title: String, items: [IndexedAction])] {
        let start = Calendar.current.startOfDay(for: today)
        let week = Calendar.current.date(byAdding: .day, value: 7, to: start)!
        var groups: [String: [IndexedAction]] = [:]
        for item in visibleActions {
            guard let due = item.due.flatMap(Self.day.date(from:)) else { groups["No Date", default: []].append(item); continue }
            let title = due < start ? "Overdue" : due < week ? "This Week" : "Later"
            groups[title, default: []].append(item)
        }
        return ["Overdue", "This Week", "Later", "No Date"].compactMap { title in
            groups[title].map { (title, $0) }
        }
    }

    func personActions(_ person: String) -> (owned: [IndexedAction], mine: [IndexedAction]) {
        let paths = Set(notes.map(\.path))
        return (actions.filter { $0.owner?.caseInsensitiveCompare(person) == .orderedSame },
                actions.filter { $0.owner == "You" && paths.contains($0.path) })
    }

    // MARK: Changes

    func apply(_ edit: PropertyEdit) async {
        guard let path = selection else { return }
        await perform { try await self.store.edit(path: path, edit) }
    }

    func tick(path: String, line: Int, task: String, done: Bool) async {
        await perform { try await self.store.setAction(path: path, line: line, task: task, done: done) }
    }

    func rename(_ kind: FacetKind, from old: String, to new: String) async {
        await perform { _ = try await self.store.rename(kind, from: old, to: new) }
        if section == .facet(kind, old) {
            section = .facet(kind, kind == .tag ? Vocabulary.normalizedTag(new) : new.trimmingCharacters(in: .whitespaces))
        }
    }

    func reject(_ kind: FacetKind, _ value: String) async {
        guard let path = selection else { return }
        await perform { try await self.store.reject(kind, value, path: path) }
    }

    func keep(_ kind: FacetKind, _ value: String) { kept.insert("\(kind.rawValue):\(value)") }

    func isNew(_ kind: FacetKind, _ value: String) -> Bool {
        detail?.document.properties?.status == .review && !kept.contains("\(kind.rawValue):\(value)")
            && detail?.newValues[kind]?[value] != nil
    }

    func setTypes(_ list: [String]) async {
        await perform { try await self.store.setTypes(list) }
    }

    func organizeSelected() async {
        guard let path = selection else { return }
        await perform { try await self.store.organize(path: path) }
    }

    func organizeAll() async -> OrganizeReport? {
        guard organizing == nil else { return nil }
        organizing = (0, counts.unorganized)
        defer { organizing = nil }
        do {
            let report = try await store.organizeAll { done, total in
                Task { @MainActor in self.organizing = (done, total) }
            }
            error = nil
            await reload()
            return report
        } catch {
            self.error = error.localizedDescription
            await reload()
            return nil
        }
    }

    private func perform(_ work: () async throws -> Void) async {
        do {
            try await work()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        await reload()
    }
}

// MARK: - Formatting

enum LibraryFormat {
    static let date: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    static func meta(type: String?, date: Date?, minutes: Int?) -> String {
        [type.flatMap { $0.isEmpty ? nil : $0 },
         date.map { Self.date.string(from: $0) },
         minutes.map { "\($0) min" }].compactMap { $0 }.joined(separator: " · ")
    }

    static func symbol(_ kind: FacetKind) -> String {
        switch kind {
        case .person: return "person"
        case .project: return "folder"
        case .type: return "square.stack"
        case .tag: return "number"
        }
    }

    static func title(_ kind: FacetKind) -> String {
        switch kind {
        case .person: return "People"
        case .project: return "Projects"
        case .type: return "Types"
        case .tag: return "Tags"
        }
    }
}

// MARK: - Views

struct LibraryView: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(model: model)
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
        } content: {
            NoteListColumn(model: model)
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 460)
        } detail: {
            if let detail = model.detail {
                NoteDetailView(model: model, detail: detail)
            } else {
                ContentUnavailableView("No Note Selected", systemImage: "doc.text",
                                       description: Text("Choose a note to review it."))
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { LibraryBanner(model: model) }
        .frame(minWidth: 820, minHeight: 480)
    }
}

struct LibraryBanner: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        let items = rows
        if !items.isEmpty {
            VStack(spacing: 0) {
                Divider()
                ForEach(items.indices, id: \.self) { items[$0] }
            }
            .background(.bar)
        }
    }

    private var rows: [AnyView] {
        var rows: [AnyView] = []
        if let progress = model.organizing {
            rows.append(AnyView(HStack {
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                    .frame(width: 160)
                Text("Organizing \(min(progress.done + 1, progress.total)) of \(progress.total)…")
                Spacer()
            }.padding(.horizontal, 14).padding(.vertical, 8)))
        }
        if let error = model.error {
            rows.append(AnyView(HStack {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Spacer()
                Button("Dismiss") { model.error = nil }.buttonStyle(.link)
            }.padding(.horizontal, 14).padding(.vertical, 8)))
        }
        if let problem = model.vocabularyProblem {
            rows.append(AnyView(Label(problem, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 8)))
        }
        if !model.organizerReady {
            rows.append(AnyView(HStack {
                Label("Organizing notes needs Ollama and a summary model.", systemImage: "exclamationmark.circle")
                Spacer()
                Button("Check Setup…") { model.onCheckSetup() }
            }.padding(.horizontal, 14).padding(.vertical, 8)))
        }
        return rows
    }
}

struct LibrarySidebar: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        List(selection: Binding<LibraryModel.Section?>(get: { model.section }, set: { if let section = $0 { model.section = section } })) {
            Section("Library") {
                Label("To Review", systemImage: "tray").badge(model.counts.review).tag(LibraryModel.Section.review)
                Label("All Notes", systemImage: "doc.text").badge(model.counts.all).tag(LibraryModel.Section.all)
                Label("Action Items", systemImage: "checklist").badge(model.counts.openActions).tag(LibraryModel.Section.actions)
            }
            ForEach([FacetKind.person, .project, .type, .tag], id: \.self) { kind in
                let values = model.facets[kind] ?? []
                if !values.isEmpty {
                    Section(LibraryFormat.title(kind)) {
                        ForEach(values, id: \.value) { item in
                            Label(item.value, systemImage: LibraryFormat.symbol(kind))
                                .badge(item.count)
                                .tag(LibraryModel.Section.facet(kind, item.value))
                                .contextMenu {
                                    Button("Rename…") {
                                        model.renameText = item.value
                                        model.renaming = (kind, item.value)
                                    }
                                    if kind == .type {
                                        Button("Edit Types…") { model.typesText = model.types.joined(separator: "\n") }
                                    }
                                }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .sheet(isPresented: Binding(get: { model.renaming != nil }, set: { if !$0 { model.renaming = nil } })) {
            if let renaming = model.renaming {
                RenameSheet(kind: renaming.kind, old: renaming.value, name: $model.renameText) { name in
                    Task { await model.rename(renaming.kind, from: renaming.value, to: name) }
                    model.renaming = nil
                } cancel: { model.renaming = nil }
            }
        }
        .sheet(isPresented: Binding(get: { model.typesText != nil }, set: { if !$0 { model.typesText = nil } })) {
            TypesSheet(text: Binding(get: { model.typesText ?? "" }, set: { model.typesText = $0 })) { list in
                Task { await model.setTypes(list) }
                model.typesText = nil
            } cancel: { model.typesText = nil }
        }
    }
}

struct RenameSheet: View {
    let kind: FacetKind
    let old: String
    @Binding var name: String
    let done: (String) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename “\(old)”").font(.headline)
            Text(kind == .person || kind == .project
                 ? "Every note that lists “\(old)” changes. Use an existing name to merge them; “\(old)” is remembered as another name for it."
                 : "Every note that lists “\(old)” changes. Use an existing name to merge them.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("New name", text: $name).onSubmit { submit() }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Rename") { submit() }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || name == old)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func submit() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != old else { return }
        done(trimmed)
    }
}

struct TypesSheet: View {
    @Binding var text: String
    let done: ([String]) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Meeting Types").font(.headline)
            Text("One per line. The model picks from these; anything else becomes “Other”.")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $text).font(.body).frame(height: 160).border(.separator)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save") { done(text.components(separatedBy: "\n")) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

struct NoteListColumn: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search notes", text: $model.searchDraft).textFieldStyle(.plain)
                if !model.searchDraft.isEmpty {
                    Button { model.searchDraft = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(7)
            .background(RoundedRectangle(cornerRadius: 7).fill(.quaternary.opacity(0.6)))
            .padding(10)
            .task(id: model.searchDraft) {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, model.query != model.searchDraft else { return }
                model.query = model.searchDraft
                await model.refreshList()
            }
            Divider()
            content
        }
        .navigationTitle(title)
    }

    private var title: String {
        switch model.section {
        case .review: return "To Review"
        case .all: return "All Notes"
        case .actions: return "Action Items"
        case .facet(_, let value): return value
        }
    }

    @ViewBuilder private var content: some View {
        if model.isSearching {
            if model.hits.isEmpty {
                ContentUnavailableView.search(text: model.query)
            } else {
                List(selection: $model.selection) {
                    ForEach(model.hits) { hit in
                        NoteRow(note: hit.note, snippet: hit.snippet).tag(hit.note.path)
                    }
                }
            }
        } else if model.section == .actions {
            ActionList(model: model)
        } else {
            List(selection: $model.selection) {
                if case .facet(.person, let person) = model.section {
                    PersonActions(model: model, person: person)
                }
                ForEach(model.notes) { NoteRow(note: $0, snippet: nil).tag($0.path) }
            }
            .overlay {
                if model.notes.isEmpty {
                    ContentUnavailableView(model.section == .review ? "Nothing to Review" : "No Notes",
                                           systemImage: model.section == .review ? "checkmark.circle" : "doc.text",
                                           description: Text(model.section == .review
                                                             ? "New notes wait here until you mark them Looks Good." : ""))
                }
            }
        }
    }
}

struct NoteRow: View {
    let note: NoteSummary
    let snippet: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(note.status == .review ? Color.accentColor : .clear).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title).font(.headline).lineLimit(1)
                Text(LibraryFormat.meta(type: note.type, date: note.date, minutes: note.durationMin))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let snippet, !snippet.isEmpty {
                    Text(snippet).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                } else if !note.summary.isEmpty {
                    Text(note.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                if note.parseError {
                    Label("Properties can't be read", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                } else if !note.organized {
                    Text("Not organized yet").font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

struct ActionRow: View {
    @ObservedObject var model: LibraryModel
    let item: IndexedAction

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle("", isOn: Binding(get: { item.done }, set: { done in
                Task { await model.tick(path: item.path, line: item.line, task: item.task, done: done) }
            })).toggleStyle(.checkbox).labelsHidden()
            VStack(alignment: .leading, spacing: 2) {
                Text(item.task).lineLimit(2)
                Text([item.owner, item.due.map { "due \($0)" }, item.noteTitle].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { model.selection = item.path }
    }
}

struct ActionList: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $model.mineOnly) {
                Text("Everyone").tag(false)
                Text("Mine").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().padding(10)
            List {
                ForEach(model.actionGroups(), id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.items) { ActionRow(model: model, item: $0) }
                    }
                }
            }
            .overlay {
                if model.visibleActions.isEmpty {
                    ContentUnavailableView("No Open Action Items", systemImage: "checkmark.circle")
                }
            }
        }
    }
}

struct PersonActions: View {
    @ObservedObject var model: LibraryModel
    let person: String

    var body: some View {
        let items = model.personActions(person)
        if !items.owned.isEmpty {
            Section("\(person) owes") { ForEach(items.owned) { ActionRow(model: model, item: $0) } }
        }
        if !items.mine.isEmpty {
            Section("You owe, from meetings with \(person)") { ForEach(items.mine) { ActionRow(model: model, item: $0) } }
        }
        if !items.owned.isEmpty || !items.mine.isEmpty {
            Section("Meetings") { EmptyView() }
        }
    }
}

// MARK: Note detail

struct NoteDetailView: View {
    @ObservedObject var model: LibraryModel
    let detail: NoteDetail

    private var doc: NoteDocument { detail.document }
    private var properties: NoteProperties? { doc.properties }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(doc.title).font(.title2.bold()).textSelection(.enabled)
                    Text(LibraryFormat.meta(type: properties?.type, date: doc.date, minutes: doc.durationMin))
                        .foregroundStyle(.secondary)
                }
                if case .invalid(let reason) = doc.block {
                    Label("NoteTaker can't read this note's properties, so it won't change them. \(reason)",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if let properties {
                    PropertiesEditor(model: model, properties: properties)
                } else {
                    HStack {
                        Text("This note hasn't been organized yet.").foregroundStyle(.secondary)
                        Button("Organize") { Task { await model.organizeSelected() } }
                            .disabled(!model.organizerReady)
                            .help(model.organizerReady ? "Ask the model for this note's type, people, projects and tags"
                                                       : "Needs Ollama: Check Setup")
                    }
                }
                HStack {
                    if properties?.status == .review {
                        Button("Looks Good") { Task { await model.apply(.setStatus(.done)) } }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                    Button("Open in Editor") { NSWorkspace.shared.open(URL(fileURLWithPath: detail.summary.path)) }
                    Spacer()
                }
                Divider()
                NoteBody(model: model, doc: doc, path: detail.summary.path)
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
        }
    }
}

struct PropertiesEditor: View {
    @ObservedObject var model: LibraryModel
    let properties: NoteProperties

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                Text("Type").foregroundStyle(.secondary)
                Picker("Type", selection: Binding(get: { properties.type }, set: { type in
                    Task { await model.apply(.setType(type)) }
                })) {
                    ForEach(typeChoices, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            TokenRow(model: model, kind: .person, title: "People", values: properties.people)
            TokenRow(model: model, kind: .project, title: "Projects", values: properties.projects)
            TokenRow(model: model, kind: .tag, title: "Tags", values: properties.tags)
            if !properties.summary.isEmpty {
                GridRow {
                    Text("Summary").foregroundStyle(.secondary)
                    Text(properties.summary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var typeChoices: [String] {
        model.types.contains(properties.type) || properties.type.isEmpty ? model.types : model.types + [properties.type]
    }
}

struct TokenRow: View {
    @ObservedObject var model: LibraryModel
    let kind: FacetKind
    let title: String
    let values: [String]

    var body: some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            FlowLayout(spacing: 6) {
                ForEach(values, id: \.self) { value in token(value) }
                TextField("+ Add", text: Binding(get: { model.adding[kind] ?? "" }, set: { model.adding[kind] = $0 }))
                    .textFieldStyle(.plain)
                    .frame(width: 90)
                    .onSubmit {
                        let value = (model.adding[kind] ?? "").trimmingCharacters(in: .whitespaces)
                        model.adding[kind] = nil
                        guard !value.isEmpty else { return }
                        Task { await model.apply(.add(kind, value)) }
                    }
            }
        }
    }

    @ViewBuilder private func token(_ value: String) -> some View {
        let isNew = model.isNew(kind, value)
        let similar = model.detail?.newValues[kind]?[value] ?? ""
        HStack(spacing: 4) {
            Text(kind == .tag ? "#\(value)" : value)
            if isNew {
                Text("new").font(.caption2.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 4).background(Capsule().fill(Color.accentColor))
                if !similar.isEmpty {
                    Button("Same as \(kind == .tag ? "#" : "")\(similar)?") {
                        Task { await model.rename(kind, from: value, to: similar) }
                    }.buttonStyle(.link).font(.caption)
                }
                Button { model.keep(kind, value) } label: { Image(systemName: "checkmark") }
                    .buttonStyle(.plain).help("Keep it")
                Button { Task { await model.reject(kind, value) } } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Remove it and don't suggest it again")
            } else {
                Button { Task { await model.apply(.remove(kind, value)) } } label: {
                    Image(systemName: "xmark").font(.caption2)
                }.buttonStyle(.plain).foregroundStyle(.secondary).help("Remove")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(.quaternary.opacity(isNew ? 1 : 0.7)))
    }
}

/// Lays children out left to right, wrapping to new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// The note's body: headings, bullets, tickable checklists and links, with the
/// transcript collapsed. Read-only apart from the checkboxes.
struct NoteBody: View {
    @ObservedObject var model: LibraryModel
    let doc: NoteDocument
    let path: String

    private enum Block: Identifiable {
        case heading(Int, String)
        case bullet(Int, String)
        case check(Int, ActionItem)
        case warning(Int, String)
        case text(Int, String)
        var id: Int {
            switch self {
            case .heading(let i, _), .bullet(let i, _), .check(let i, _), .warning(let i, _), .text(let i, _): return i
            }
        }
    }

    private var blocks: [Block] {
        let lines = doc.text.components(separatedBy: "\n")
        let items = Dictionary(uniqueKeysWithValues: doc.actionItems.map { ($0.line, $0) })
        var out: [Block] = []
        for index in doc.bodyStart..<min(doc.transcriptStart, lines.count) {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" || trimmed.hasPrefix("# ") || trimmed.hasPrefix("<") { continue }
            if trimmed.hasPrefix("- **Recorded:**") || trimmed.hasPrefix("- **Duration:**") || trimmed.hasPrefix("- **Transcription:**") {
                continue
            }
            if let item = items[index] {
                out.append(.check(index, item))
            } else if trimmed.hasPrefix("#") {
                out.append(.heading(index, trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)))
            } else if trimmed.hasPrefix("> ") {
                out.append(.warning(index, String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                out.append(.bullet(index, String(trimmed.dropFirst(2))))
            } else {
                out.append(.text(index, trimmed))
            }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let text):
                    Text(text).font(.headline).padding(.top, 8)
                case .bullet(_, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        Text(markdown(text)).fixedSize(horizontal: false, vertical: true)
                    }
                case .check(_, let item):
                    Toggle(isOn: Binding(get: { item.done }, set: { done in
                        Task { await model.tick(path: path, line: item.line, task: item.task, done: done) }
                    })) {
                        Text(markdown(ActionItem.format(task: item.task, owner: item.owner, due: item.due, done: false)
                            .dropFirst(6).description)).fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.checkbox)
                case .warning(_, let text):
                    Text(markdown(text)).foregroundStyle(.orange)
                case .text(_, let text):
                    Text(markdown(text)).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !doc.transcript.isEmpty {
                DisclosureGroup("Full transcript", isExpanded: $model.transcriptExpanded) {
                    TranscriptText(text: doc.transcript)
                        .frame(maxWidth: .infinity, minHeight: 200, idealHeight: 420, maxHeight: 420)
                        .padding(.top, 6)
                }
                .padding(.top, 10)
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            // Links between notes are relative .md paths: open them here.
            if url.scheme == nil, url.path.hasSuffix(".md") {
                let target = model.settings.notesDir.appendingPathComponent(url.path.removingPercentEncoding ?? url.path)
                Task { await model.show(note: target.path) }
                return .handled
            }
            return .systemAction
        })
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// The transcript in a native text view with its own scrolling: TextKit lays out only
/// what's visible, where a SwiftUI Text lays out every line on every redraw (seconds for
/// a long meeting). Selectable, with Find (⌘F); timestamps dimmed, speakers in bold.
struct TranscriptText: NSViewRepresentable {
    let text: String

    final class Coordinator { var shown: String? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.usesFindBar = true
            view.isIncrementalSearchingEnabled = true
            view.textContainerInset = NSSize(width: 0, height: 4)
            view.layoutManager?.allowsNonContiguousLayout = true
            view.setAccessibilityLabel("Full transcript")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard context.coordinator.shown != text, let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.shown = text
        view.textStorage?.setAttributedString(Self.styled(text))
        view.scroll(.zero)
    }

    /// "[12:34] Speaker 2: words" with the time dimmed and the speaker in bold.
    static func styled(_ text: String) -> NSAttributedString {
        let font = NSFont.preferredFont(forTextStyle: .callout)
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 3
        let out = NSMutableAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ])
        let pattern = try! NSRegularExpression(pattern: #"^(\[[0-9:]+\]) ?([^:\n]{1,40}:)?"#, options: .anchorsMatchLines)
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: out.length)) {
            out.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: match.range(at: 1))
            if match.range(at: 2).location != NSNotFound {
                out.addAttribute(.font, value: bold, range: match.range(at: 2))
            }
        }
        return out
    }
}

// MARK: - Window

@MainActor
final class LibraryWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private(set) static var current: LibraryWindowController?

    let model: LibraryModel
    private var watcher: FolderWatcher?
    private var onClose: () -> Void = {}

    static var isOpen: Bool { current != nil }

    /// Shows the Library (or brings it forward), optionally with a note selected.
    static func show(settings: Settings, organizer: Organizing?, organizerReady: Bool, select path: String? = nil,
                     onCheckSetup: @escaping () -> Void, onClose: @escaping () -> Void) {
        if let current {
            current.model.organizerReady = organizerReady
            current.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task { if let path { await current.model.show(note: path) } else { await current.model.reload() } }
            return
        }
        let model: LibraryModel
        do {
            model = try LibraryModel(settings: settings, organizer: organizer, organizerReady: organizerReady)
        } catch {
            let alert = NSAlert()
            alert.messageText = "The Library couldn't open"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        model.onCheckSetup = onCheckSetup
        let controller = LibraryWindowController(model: model)
        controller.onClose = onClose
        current = controller
        AppMainMenu.install()
        NSApp.setActivationPolicy(.regular)
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.startWatching()
        Task { if let path { await model.show(note: path) } else { await model.reload() } }
    }

    /// Reloads whenever a file in the notes folder changes (edits made elsewhere).
    func startWatching() {
        watcher = FolderWatcher(url: model.settings.notesDir) { [weak model] in
            Task { await model?.reload() }
        }
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
    }

    init(model: LibraryModel) {
        self.model = model
        let window = Self.makeWindow(model: model)
        super.init(window: window)
        window.delegate = self
        window.setFrameAutosaveName("Library")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    static func makeWindow(model: LibraryModel) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "NoteTaker Library"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 820, height: 480)
        window.contentView = NSHostingView(rootView: LibraryView(model: model))
        window.center()
        return window
    }

    func windowWillClose(_ notification: Notification) {
        stopWatching()
        Self.current = nil
        AppMainMenu.windowClosed()
        onClose()
    }

    /// Library ▸ Organize Older Notes…: backs up, then organizes every note without properties.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(organizeOlderNotes(_:)) ? model.organizing == nil : true
    }

    @objc func organizeOlderNotes(_ sender: Any?) {
        guard model.organizing == nil else { return }  // one run at a time (the menu item is disabled too)
        Task { @MainActor in
            await model.reload()
            let count = model.counts.unorganized
            let alert = NSAlert()
            guard count > 0 else {
                alert.messageText = "Every note is organized"
                alert.runModal()
                return
            }
            guard model.organizerReady else {
                alert.messageText = "Organizing notes needs Ollama"
                alert.informativeText = "Check Setup to start Ollama or choose a summary model."
                alert.addButton(withTitle: "Check Setup…")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn { model.onCheckSetup() }
                return
            }
            alert.messageText = "Organize \(count) older note\(count == 1 ? "" : "s")?"
            alert.informativeText = """
            The summary model on \(model.settings.ollamaURL) reads each note's summary and adds its type, \
            people, projects and tags at the top. The rest of each note stays as it is.

            Copies of the notes are saved first, in \(model.settings.backupsDir.path).
            """
            alert.addButton(withTitle: "Organize")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            guard let report = await model.organizeAll() else { return }
            let done = NSAlert()
            var info = report.failed.isEmpty ? "" : "Couldn't organize: \(report.failed.joined(separator: ", ")).\n\n"
            if let stopped = report.stopped {
                done.messageText = "Organized \(report.organized) of \(count) notes, then stopped"
                info = "\(stopped) The notes after that weren't changed; run Organize Older Notes again later.\n\n" + info
            } else {
                done.messageText = "Organized \(report.organized) of \(report.organized + report.failed.count) notes"
            }
            if let backup = report.backup { info += "The originals are in \(backup.path)." }
            done.informativeText = info
            done.addButton(withTitle: "OK")
            if report.backup != nil { done.addButton(withTitle: "Show Backups") }
            if done.runModal() == .alertSecondButtonReturn, let backup = report.backup {
                NSWorkspace.shared.activateFileViewerSelecting([backup])
            }
        }
    }

    /// Seconds the main thread is blocked while a shown (but invisible) window opens the
    /// transcript as a click does, then while the note is scrolled 30 steps.
    static func interactionSecondsForSelfTest(model: LibraryModel) async -> (open: Double, scroll: Double) {
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1040, height: 660),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: LibraryView(model: model))
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let frame: UInt64 = 16_000_000
        func frames(_ count: Int) async -> Double {   // wall time beyond the frames' own waiting
            let start = Date()
            for _ in 0..<count { try? await Task.sleep(nanoseconds: frame) }
            return max(0, Date().timeIntervalSince(start) - Double(count) * Double(frame) / 1e9)
        }
        _ = await frames(20)
        withAnimation { model.transcriptExpanded = true }
        let open = await frames(30)
        func scrollViews(_ v: NSView) -> [NSScrollView] {
            (v as? NSScrollView).map { [$0] } ?? [] + v.subviews.flatMap(scrollViews)
        }
        var scroll = 0.0
        if let detail = scrollViews(view).max(by: {
            ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0)
        }) {
            for step in 1...30 {
                let start = Date()
                detail.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 60))
                detail.reflectScrolledClipView(detail.contentView)
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                scroll += Date().timeIntervalSince(start)
                scroll += await frames(1)
            }
        }
        return (open, scroll)
    }

    /// Developer check: renders the window off-screen to a PNG. SwiftUI fills the split
    /// view's columns over a few run-loop turns, so it waits for them before capturing.
    static func renderForSelfTest(model: LibraryModel, to url: URL, dark: Bool) async -> Bool {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // A real window paints its background behind the columns; a capture doesn't.
        let view = NSHostingView(rootView: LibraryView(model: model).background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1040, height: 660)
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }
}

/// The main menu while a NoteTaker window is open (the app has no menu bar of its own
/// otherwise): Organize Older Notes, Edit for text fields, Close and Quit.
@MainActor
enum AppMainMenu {
    static func install() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Organize Older Notes…",
                        action: #selector(LibraryWindowController.organizeOlderNotes(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit NoteTaker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    /// Back to a menu-bar-only app once no NoteTaker window is open.
    static func windowClosed() {
        DispatchQueue.main.async {
            let open = NSApp.windows.contains { window in
                window.isVisible && (window.title == "NoteTaker Library" || window.title == "NoteTaker Setup")
            }
            if !open { NSApp.setActivationPolicy(.accessory) }
        }
    }
}
