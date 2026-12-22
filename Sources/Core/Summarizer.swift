import Foundation

protocol Summarizing {
    func summarize(_ transcript: String) async throws -> (markdown: String, model: String)
}

/// Turns a transcript into meeting notes with a chat model on Ollama.
///
/// The transcript goes first, in tags, and the instruction is repeated after it: models,
/// small ones above all, follow the last thing they read, and a long transcript otherwise
/// buries the format. Consecutive lines from one speaker are joined first, which cuts
/// about a third of the text (and of the time the model takes to read it). A transcript
/// still longer than `chunk_threshold` characters is summarized in parts, then merged.
struct Summarizer: Summarizing {
    let client: OllamaClient
    let settings: Settings

    init(client: OllamaClient, settings: Settings) {
        self.client = client
        self.settings = settings
    }

    private static let aboutTranscript = #"""
    About the transcript:
    - Each turn starts with a [mm:ss] time and who spoke. "You" is the person who recorded. "Speaker 1", "Speaker 2"… are other people on the call, told apart by voice; "Them" is everyone on the call when voices weren't told apart.
    - When people are named (greetings, introductions, "thanks, Priya"), use their names instead of speaker labels.
    - Speech recognition mishears some words, and speaker labels can be wrong where speakers change. Read for the intended meaning; don't build anything on a single garbled word.
    """#

    private static let actionItemsGuide = #"""
    Every task someone took on, was given, or agreed to do, however small: things a person said they'd do ("I'll send the deck round", "let me check with legal"), work handed to a person, a role or a group ("can you two pair on the pricing page", "everyone read the draft before Thursday"), and preparation for the next meeting. Next steps are usually handed out near the end of a meeting, so read the last part closely.
    """#

    /// The note format; `source` is what the notes are drawn from.
    private static func notesFormat(source: String) -> String {
        #"""
        Write the notes in exactly this format:

        TITLE: <a specific title for this meeting, at most 8 words>

        ## Summary
        3–5 sentences: what the meeting was for, what was concluded or decided, and what happens next. Be specific (names, numbers, dates) and skip filler like "the team discussed various topics".

        ## Key Points
        The discussion grouped by topic, in the order it happened. One bullet per topic, "- **Topic:** what was said": the facts, options and numbers raised, who raised them, concerns, and where it landed. Use indented sub-bullets for detail. Cover every substantive topic.

        ## Decisions
        One bullet per decision that was actually agreed (not just proposed), with the reason if one was given. Write "None noted" if there were none.

        ## Action Items

        """#
            + actionItemsGuide
            + #"""
         One per line, as "- [ ] Task starting with a verb — Owner". Put any deadline in the task ("by Friday"). The owner is "You", a person's name, their speaker label, or the group ("Everyone"); leave it out only if no one was named. Write "None noted" if there were none.

        ## Open Questions
        Questions left unanswered and topics put off to a later meeting. Write "None noted" if there were none.

        Rules:
        - Only what the 
        """# + source
            + #"""
         supports. Never invent names, numbers, dates, decisions or tasks.
        - Write in the language of the 
        """# + source
            + #"""
        .
        - Output only the TITLE line and the five sections: no preamble and no closing remarks.
        """#
    }

    static let systemPrompt = #"""
    You write meeting notes from a transcript. The notes are for the person who recorded the meeting ("You" in the transcript); write to them as "you".


    """#
        + aboutTranscript + "\n\n" + notesFormat(source: "transcript")

    static let closingInstruction = #"""
    Write the meeting notes for this transcript now, in the format above: the TITLE line, then ## Summary, ## Key Points, ## Decisions, ## Action Items and ## Open Questions. Include every decision and every action item.
    """#

    static let partialPrompt = #"""
    You take notes on one part of a longer meeting transcript. The notes will later be combined with the notes on the other parts into the final meeting notes, so keep every detail that matters and nothing else.


    """#
        + aboutTranscript
        + #"""


    Write these four headings, in this order, with bullets under each:
    ### Topics
    What was discussed in this part: facts, options and numbers raised, who raised them, concerns, and where each topic landed.
    ### Decisions
    What was actually agreed (not just proposed), with the reason if one was given.
    ### Action Items

    """#
        + #"""
    Every task someone took on, was given, or agreed to do, however small: things a person said they'd do ("I'll send the deck round", "let me check with legal"), work handed to a person, a role or a group ("can you two pair on the pricing page", "everyone read the draft before Thursday"), and preparation for the next meeting.
    """#
        + #"""
     One per line, as "- [ ] Task starting with a verb — Owner", with any deadline in the task.
    ### Open Questions
    Questions left unanswered and topics put off.

    Write "None" under a heading with nothing. Only what this part of the transcript supports; never invent details. When you learn someone's name, say which speaker label it belongs to ("Priya (Speaker 2)").
    """#

    static let partialClosingInstruction = #"""
    Write the notes for this part now, under ### Topics, ### Decisions, ### Action Items and ### Open Questions.
    """#

    static let mergePrompt = #"""
    You combine notes taken on consecutive parts of one long meeting into the final meeting notes. The parts are in order. The notes are for the person who recorded the meeting ("You"); write to them as "you".

    - The same topic, decision or task noted in two parts appears once.
    - Keep every distinct decision and every action item. A task done or replaced later in the meeting appears in its final form.
    - Use people's names consistently: when a part says which speaker label a name belongs to, use the name throughout.


    """#
        + notesFormat(source: "partial notes")

    static let mergeClosingInstruction = #"""
    Write the final meeting notes from these partial notes now, in the format above: the TITLE line, then ## Summary, ## Key Points, ## Decisions, ## Action Items and ## Open Questions. Include every decision and every action item.
    """#

    /// A joined turn stops growing past this many characters, so long monologues can
    /// still be split into parts.
    static let maxTurnLength = 2000

    private static let turnLine = try! NSRegularExpression(pattern: #"^\[([0-9:]+)\] ([^:\n]{1,40}): (.*)$"#)

    /// The transcript with consecutive lines from one speaker joined into one turn, at the
    /// first line's time. Blank lines go; other lines stay as they are.
    static func compact(_ transcript: String) -> String {
        var turns: [(time: String?, speaker: String?, text: String)] = []
        for raw in transcript.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let range = NSRange(line.startIndex..., in: line)
            guard let match = turnLine.firstMatch(in: line, range: range),
                  let time = Range(match.range(at: 1), in: line),
                  let speaker = Range(match.range(at: 2), in: line),
                  let text = Range(match.range(at: 3), in: line) else {
                turns.append((nil, nil, line))
                continue
            }
            let who = String(line[speaker])
            if let last = turns.last, last.speaker == who, last.text.count < maxTurnLength {
                turns[turns.count - 1].text += " " + line[text]
            } else {
                turns.append((String(line[time]), who, String(line[text])))
            }
        }
        return turns.map { turn in
            guard let time = turn.time, let speaker = turn.speaker else { return turn.text }
            return "[\(time)] \(speaker): \(turn.text)"
        }.joined(separator: "\n")
    }

    /// The configured model, else the newest model on the server that isn't an embedding model.
    func effectiveModel() async throws -> String {
        if !settings.ollamaModel.isEmpty { return settings.ollamaModel }
        let newest = try await client.models()
            .filter { !$0.name.contains("embed") }
            .sorted { $0.modifiedAt > $1.modifiedAt }
            .first
        guard let newest else { throw OllamaError.noModels(client.baseURL) }
        return newest.name
    }

    func summarize(_ transcript: String) async throws -> (markdown: String, model: String) {
        let model = try await effectiveModel()
        let text = Self.compact(transcript)
        if text.unicodeScalars.count > settings.chunkThreshold {
            return (try await summarizeChunked(text, model: model), model)
        }
        let markdown = try await client.chat(model: model, messages: [
            ChatMessage(role: "system", content: Self.systemPrompt),
            ChatMessage(role: "user", content: "<transcript>\n" + text + "\n</transcript>\n\n" + Self.closingInstruction),
        ], numCtx: settings.numCtx)
        return (markdown, model)
    }

    /// A very long transcript: notes for each part, then one merged set.
    private func summarizeChunked(_ transcript: String, model: String) async throws -> String {
        var partials: [String] = []
        for chunk in Self.chunks(transcript) {
            partials.append(try await client.chat(model: model, messages: [
                ChatMessage(role: "system", content: Self.partialPrompt),
                ChatMessage(role: "user", content: "<transcript_part>\n" + chunk + "\n</transcript_part>\n\n" + Self.partialClosingInstruction),
            ], numCtx: settings.numCtx, temperature: 0.1))
        }
        let combined = partials.enumerated().map { "### Part \($0.offset + 1)\n\($0.element)" }
            .joined(separator: "\n\n")
        return try await client.chat(model: model, messages: [
            ChatMessage(role: "system", content: Self.mergePrompt),
            ChatMessage(role: "user", content: "<partial_notes>\n" + combined + "\n</partial_notes>\n\n" + Self.mergeClosingInstruction),
        ], numCtx: settings.numCtx)
    }

    /// Whole lines, at most `limit` characters per chunk (a longer single line stands alone).
    static func chunks(_ transcript: String, limit: Int = 60_000) -> [String] {
        var lines = transcript.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        var chunks: [String] = [], current: [String] = [], length = 0
        for line in lines {
            let count = line.unicodeScalars.count
            if length + count > limit && !current.isEmpty {
                chunks.append(current.joined(separator: "\n"))
                current = []
                length = 0
            }
            current.append(line)
            length += count + 1
        }
        if !current.isEmpty { chunks.append(current.joined(separator: "\n")) }
        return chunks
    }

    /// The text after the first "TITLE:" line, without trailing dashes.
    static func extractTitle(_ markdown: String) -> String? {
        for line in markdown.components(separatedBy: "\n") {
            let stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.uppercased().hasPrefix("TITLE:") {
                let value = stripped[stripped.index(after: stripped.firstIndex(of: ":")!)...]
                return value.trimmingCharacters(in: CharacterSet(charactersIn: " -—"))
            }
        }
        return nil
    }

    /// The notes without their first "TITLE:" line.
    static func stripTitleLine(_ markdown: String) -> String {
        var out: [String] = [], skipped = false
        for line in markdown.components(separatedBy: "\n") {
            if !skipped && line.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("TITLE:") {
                skipped = true
                continue
            }
            out.append(line)
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
