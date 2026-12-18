// LibrarySelfTest.swift: `NoteTaker --selftest-library`. Drives the Library on three
// invented notes in a temporary folder (never the real notes folder), checks each
// change in the note files themselves, and renders the window to PNGs next to the log.

import AppKit

extension LibraryWindowController {
    /// Logs one "selftest-library: PASS|FAIL <check>" line per check.
    static func runSelfTest(logDir: URL) async -> (passed: Int, total: Int) {
        var passed = 0, total = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            total += 1
            if ok { passed += 1 }
            let extra = ok ? "" : detail()
            Log.write("selftest-library: \(ok ? "PASS" : "FAIL") \(name)\(extra.isEmpty ? "" : " (\(extra))")")
        }
        func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("notetaker-selftest-library-\(UUID().uuidString)", isDirectory: true)
        let notesDir = root.appendingPathComponent("Notes", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let model: LibraryModel
        let notes: Fixtures
        do {
            try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
            let settings = try Settings.load(environment: ["NOTETAKER_HOME": root.path, "NOTETAKER_NOTES_DIR": notesDir.path])
            guard settings.notesDir.standardizedFileURL == notesDir.standardizedFileURL else {
                check("uses a temporary notes folder", false, settings.notesDir.path)
                return (passed, total)
            }
            notes = try Fixtures(in: notesDir)
            model = try LibraryModel(settings: settings, organizer: nil, organizerReady: false)
        } catch {
            check("set up", false, error.localizedDescription)
            return (passed, total)
        }
        let controller = LibraryWindowController(model: model)
        controller.startWatching()
        defer { controller.stopWatching() }

        // 1. Counts.
        await model.reload()
        let counts = model.counts
        check("counts", counts.review == 1 && counts.all == 3 && counts.unorganized == 1, "\(counts)")

        // 2. Add a tag to the note waiting for review.
        await model.select(notes.review.path)
        await model.apply(.add(.tag, "hiring"))
        check("add tag", read(notes.review).contains("\n  - hiring\n"), model.error ?? "no tag line")

        // 3. Tick its first action item.
        if let item = model.detail?.document.actionItems.first {
            await model.tick(path: notes.review.path, line: item.line, task: item.task, done: true)
            let line = read(notes.review).components(separatedBy: "\n")[safe: item.line] ?? ""
            check("tick action item", line.hasPrefix("- [x] "), model.error ?? line)
        } else {
            check("tick action item", false, "no action items in the detail")
        }

        // 4. Looks Good.
        await model.apply(.setStatus(.done))
        check("looks good", model.counts.review == 0 && read(notes.review).contains("\nstatus: done\n"), "\(model.counts)")

        // 5. Rename the tag everywhere.
        await model.rename(.tag, from: "hiring", to: "recruiting")
        let renamed = read(notes.review)
        check("rename tag", renamed.contains("\n  - recruiting\n") && !renamed.contains("hiring"), model.error ?? "")

        // 6. Search.
        model.query = "budget"
        await model.refreshList()
        check("search", model.hits.count == 1 && model.hits.first?.note.path == NoteIndex.key(notes.review.path),
              model.hits.map(\.note.title).joined(separator: ", "))
        model.query = ""

        // 7. An edit made in another editor shows up (the folder watcher).
        model.section = .actions
        await model.refreshList()
        let edited = read(notes.done).replacingOccurrences(of: "## Action Items\n", with: "## Action Items\n- [ ] Added elsewhere\n")
        do { try edited.write(to: notes.done, atomically: true, encoding: .utf8) } catch {}
        var seen = false
        for _ in 0..<30 where !seen {
            try? await Task.sleep(nanoseconds: 100_000_000)
            seen = model.actions.contains { $0.task == "Added elsewhere" }
        }
        check("external edit appears", seen, model.actions.map(\.task).joined(separator: ", "))

        // 8. Render, with the reviewed note selected so the detail shows its tokens.
        model.section = .all
        await model.refreshList()
        await model.select(notes.review.path)
        let light = await renderForSelfTest(model: model, to: logDir.appendingPathComponent("selftest-library.png"), dark: false)
        let dark = await renderForSelfTest(model: model, to: logDir.appendingPathComponent("selftest-library-dark.png"), dark: true)
        model.section = .actions
        await model.refreshList()
        let actions = await renderForSelfTest(model: model, to: logDir.appendingPathComponent("selftest-library-actions.png"), dark: false)
        check("render", light && dark && actions)
        return (passed, total)
    }

    /// Three notes with invented names: one organized and waiting for review (two open
    /// action items), one organized and reviewed, and one from before 0.5.
    private struct Fixtures {
        let review: URL
        let done: URL
        let older: URL

        init(in dir: URL) throws {
            let calendar = Calendar.current
            func date(_ day: Int, _ hour: Int) -> Date {
                calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
            }
            func note(_ title: String, _ when: Date, body: String, properties: NoteProperties?) -> String {
                let text = NoteWriter.noteText(title: title, recorded: NoteWriter.recordedLine(when), duration: "31:40",
                                               speechModel: "medium.en-q5_0", summaryBy: "Ollama `selftest`", warnings: [],
                                               body: body, transcript: "[00:01] You: shall we start?\n[00:04] Speaker 1: yes")
                guard let properties else { return text }
                return NoteDocument(text: text, fileName: "\(title).md").withProperties(properties) ?? text
            }
            func props(_ title: String, _ when: Date, people: [String], projects: [String], tags: [String],
                       status: NoteProperties.Status) -> NoteProperties {
                NoteProperties(title: title, date: NoteDocument.propertyDateFormatter.string(from: when), durationMin: 32,
                               type: "Team meeting", people: people, projects: projects, tags: tags,
                               summary: "About \(title.lowercased()).", status: status)
            }
            review = dir.appendingPathComponent("2026-12-10 1000 Budget review.md")
            try note("Budget review", date(10, 10), body: """
                ## Summary
                We went through the launch budget line by line.

                ## Action Items
                - [ ] Send the revised budget — You · due 2026-12-12
                - [ ] Book the venue — Alex Kim
                """, properties: props("Budget review", date(10, 10), people: ["Alex Kim"], projects: ["Launch"],
                                       tags: ["finance"], status: .review))
                .write(to: review, atomically: true, encoding: .utf8)
            done = dir.appendingPathComponent("2026-12-08 1400 Design sync.md")
            try note("Design sync", date(8, 14), body: """
                ## Summary
                We reviewed the new onboarding screens.

                ## Action Items
                - [x] Share the mock-ups — Priya Nair
                """, properties: props("Design sync", date(8, 14), people: ["Priya Nair"], projects: ["Launch"],
                                       tags: ["design"], status: .done))
                .write(to: done, atomically: true, encoding: .utf8)
            older = dir.appendingPathComponent("2026-12-01 0900 Weekly planning.md")
            try note("Weekly planning", date(1, 9), body: """
                ## Summary
                Plans for the coming week.

                ## Action Items
                - [ ] Draft the agenda — You
                """, properties: nil)
                .write(to: older, atomically: true, encoding: .utf8)
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
