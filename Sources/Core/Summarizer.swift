import Foundation

protocol Summarizing {
    func summarize(_ transcript: String) async throws -> (markdown: String, model: String)
}

/// Turns a transcript into meeting notes with a chat model on Ollama.
/// The prompts and the chunking match NoteTaker 0.3.1 exactly.
struct Summarizer: Summarizing {
    let client: OllamaClient
    let settings: Settings

    init(client: OllamaClient, settings: Settings) {
        self.client = client
        self.settings = settings
    }

    static let systemPrompt = #"""
    You are a meticulous meeting assistant. You will receive a transcript of a meeting with [mm:ss] timestamps. Produce clear, structured meeting notes in Markdown.

    Lines are labeled with who spoke. "You" is the person who recorded the meeting and will read these notes; address them as "you". "Speaker 1", "Speaker 2"… are distinct people on the call; "Them" is everyone on the call when their voices weren't told apart. When the transcript reveals someone's name (people greet or address each other), use that name instead of the speaker label. Speaker labels come from automatic voice matching and can occasionally be wrong at a change of speaker.

    Start your response with a line in exactly this format:
    TITLE: <a short descriptive title for the meeting, max 8 words>

    Then produce these sections:
    ## Summary
    (2-4 sentences capturing the purpose and outcome of the meeting)

    ## Key Points
    (bullet points of the main discussion topics and what was said about them)

    ## Decisions
    (bullet points of decisions that were made; write "None noted" if there were none)

    ## Action Items
    (checklist items in the form "- [ ] task — owner"; the owner is "You", a name from the transcript, or omitted if unclear; write "None noted" if there were none)

    ## Open Questions
    (bullet points of unresolved questions or follow-ups; write "None noted" if there were none)

    Rules:
    - Be concise and faithful to the transcript. Never invent details.
    - Use the same language as the transcript.
    - If the transcript is empty or unintelligible, say so plainly in the Summary.

    """#

    static let partialPrompt = #"""
    You are summarizing part of a longer meeting transcript. Lines labeled "You:" are the person who recorded the meeting; "Speaker 1", "Speaker 2"… are distinct people on the call, and "Them" is everyone on the call. Use names when the transcript reveals them, and note which speaker label each name belongs to. Produce brief bullet notes of the key points, decisions, and action items (with owners) in this part only. Do not invent details.

    """#

    static let mergePrompt = #"""
    You are merging partial notes from several parts of one long meeting into a single set of final meeting notes. Remove duplicates, keep everything important, and produce the same Markdown structure you would produce for a single transcript: start with a line "TITLE: <short title, max 8 words>", then ## Summary, ## Key Points, ## Decisions, ## Action Items, ## Open Questions. Never invent details.

    """#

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
        if transcript.unicodeScalars.count > settings.chunkThreshold {
            return (try await summarizeChunked(transcript, model: model), model)
        }
        let markdown = try await client.chat(model: model, messages: [
            ChatMessage(role: "system", content: Self.systemPrompt),
            ChatMessage(role: "user", content: "TRANSCRIPT:\n" + transcript),
        ], numCtx: settings.numCtx)
        return (markdown, model)
    }

    /// A very long transcript: notes for each part, then one merged set.
    private func summarizeChunked(_ transcript: String, model: String) async throws -> String {
        var partials: [String] = []
        for chunk in Self.chunks(transcript) {
            partials.append(try await client.chat(model: model, messages: [
                ChatMessage(role: "system", content: Self.partialPrompt),
                ChatMessage(role: "user", content: chunk),
            ], numCtx: settings.numCtx, temperature: 0.1))
        }
        let combined = partials.enumerated().map { "### Part \($0.offset + 1)\n\($0.element)" }
            .joined(separator: "\n\n")
        return try await client.chat(model: model, messages: [
            ChatMessage(role: "system", content: Self.mergePrompt),
            ChatMessage(role: "user", content: "PARTIAL NOTES:\n" + combined),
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
