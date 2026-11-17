import Foundation
import FoundationModels

/// Apple Intelligence on this iPad: the on-device Foundation Model. It needs no key, nothing leaves the iPad, and it
/// costs nothing, but it reads only a few thousand tokens at a time. So it is given the part of the paper a request is
/// about: the selected passage on its page, the page being read (with the paper's start), or the start and the
/// conclusion for a summary, measured with the model's own token count.
enum AppleModel {
    /// The model's id, kept with the conversations it writes.
    static let id = "apple-on-device"

    enum State: Equatable {
        case ready, off, downloading, notEligible, tooOld

        var text: String {
            switch self {
            case .ready: "Ready. Answers are written on this iPad, and nothing is sent anywhere."
            case .off: "Turn on Apple Intelligence in the iPad's Settings › Apple Intelligence & Siri."
            case .downloading: "Apple Intelligence is still downloading its model. Try again later."
            case .notEligible: "This iPad cannot run Apple Intelligence."
            case .tooOld: "Apple Intelligence here needs iPadOS 26.4 or later."
            }
        }
    }

    static var state: State {
        guard #available(iOS 26.4, *) else { return .tooOld }
        switch SystemLanguageModel.default.availability {
        case .available: return .ready
        case .unavailable(.appleIntelligenceNotEnabled): return .off
        case .unavailable(.modelNotReady): return .downloading
        default: return .notEligible
        }
    }

    // MARK: What the model reads

    /// A piece of a page the model reads, kept around `anchor` (the passage asked about) when it is shortened.
    struct Excerpt: Equatable {
        /// The page, counted from 1.
        let page: Int
        var text: String
        var anchor: Int?

        func shortened(to length: Int) -> Excerpt {
            guard text.count > length else { return self }
            guard length > 0 else { return Excerpt(page: page, text: "", anchor: nil) }
            let start = max(0, min(text.count - length, (anchor ?? 0) - length / 2))
            let from = text.index(text.startIndex, offsetBy: anchor == nil ? 0 : start)
            return Excerpt(page: page, text: String(text[from...].prefix(length)), anchor: anchor.map { $0 - start })
        }
    }

    /// The parts of the paper a request is about: the selection's page around it (or the page being read when the
    /// passage is not found); for a summary the paper's start and its conclusion; otherwise the start of the paper
    /// (title, abstract) and the pages being read.
    static func excerpts(for action: AiPrompt.Action, pages: [String], current: Int, selection: String) -> [Excerpt] {
        func page(_ index: Int) -> Excerpt? {
            guard pages.indices.contains(index), !pages[index].isEmpty else { return nil }
            return Excerpt(page: index + 1, text: pages[index])
        }
        let current = min(max(0, current), max(0, pages.count - 1))
        if !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let (index, offset) = find(selection, in: pages) {
                return [Excerpt(page: index + 1, text: pages[index], anchor: offset)]
            }
            return [page(current)].compactMap { $0 }
        }
        if case .summary = action {
            var parts = [page(0), page(1)].compactMap { $0 }
            // The conclusion, from its heading on.
            if let last = pages.indices.reversed().first(where: { $0 > 1 && pages[$0].range(of: "Conclusion", options: .caseInsensitive) != nil }),
               let heading = pages[last].range(of: "Conclusion", options: .caseInsensitive) {
                parts.append(Excerpt(page: last + 1, text: String(pages[last][heading.lowerBound...])))
            }
            return parts
        }
        var parts: [Excerpt] = []
        if current > 0, let start = page(0) { parts.append(start.shortened(to: 1500)) }
        parts += [page(current), page(current + 1)].compactMap { $0 }
        return parts
    }

    /// Where a passage is in the pages (its page and character offset), its spacing aside; by its first words when
    /// the page breaks it otherwise.
    static func find(_ passage: String, in pages: [String]) -> (page: Int, offset: Int)? {
        let words = passage.split(whereSeparator: \.isWhitespace)
        for count in [words.count, 8, 4] where count > 0 && count <= words.count {
            let wanted = words.prefix(count).joined(separator: " ")
            for (index, text) in pages.enumerated() {
                let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard let found = flat.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
                // The offset in the flattened text is near enough the one in the page.
                let offset = flat.distance(from: flat.startIndex, to: found.lowerBound)
                return (index, min(offset, max(0, text.count - 1)))
            }
        }
        return nil
    }

    // MARK: The request

    /// A request ready for the model: its instructions, the prompt, and the room left for the answer (tokens).
    struct Prepared {
        let instructions: String
        let prompt: String
        let answer: Int
    }

    static func instructions(for action: AiPrompt.Action, language: String = AiSettings.language,
                             level: String = AiSettings.level) -> String {
        var text = "You are a reading assistant in Owelk, a paper reader. Answer from the paper excerpts given. If they "
            + "do not hold the answer, say so in one sentence and mark anything else as general knowledge. Keep "
            + "technical terms and symbols exact. Be brief: short Markdown, no preamble. Write math as LaTeX ($...$). "
            + "When a statement uses an excerpt, cite its page as [p. N]."
        let target = AiPrompt.languageName(language)
        if case let .ask(question) = action, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text += " Answer in the language of the reader's question."
        } else {
            text += target.isEmpty ? " Answer in the language of the paper." : " Answer in \(target)."
        }
        text += level == "brief" ? " The reader knows the basics: the key point first."
            : " The reader is a student new to the field: plain words, and define each term."
        return text
    }

    /// The prompt: the excerpts, the last turns of the conversation, the selection and the task, shortened (excerpts
    /// first, then the earlier turns, then the selection) until it fits in `room` tokens as `count` measures them.
    static func prompt(for action: AiPrompt.Action, title: String, excerpts: [Excerpt], selection: String,
                       earlier: [(asked: String, answer: String)], language: String = AiSettings.language,
                       room: Int, count: (String) async throws -> Int) async throws -> String {
        var excerpts = excerpts
        var earlier = earlier.map { (asked: String($0.asked.prefix(300)), answer: String($0.answer.prefix(600))) }
        var selection = String(selection.prefix(1500))
        var text = compose(action, title: title, excerpts: excerpts, selection: selection, earlier: earlier,
                           language: language)
        for _ in 0..<6 {
            let used = try await count(text)
            if used <= room { return text }
            let ratio = max(0.1, Double(room) / Double(used) * 0.9)
            let material = excerpts.reduce(0) { $0 + $1.text.count }
            if material > 400 {
                excerpts = excerpts.map { $0.shortened(to: Int(Double($0.text.count) * ratio)) }
            } else if !earlier.isEmpty {
                earlier.removeFirst()
            } else {
                excerpts = []
                selection = String(selection.prefix(Int(Double(selection.count) * ratio)))
            }
            text = compose(action, title: title, excerpts: excerpts, selection: selection, earlier: earlier,
                           language: language)
        }
        return text
    }

    static func compose(_ action: AiPrompt.Action, title: String, excerpts: [Excerpt], selection: String,
                        earlier: [(asked: String, answer: String)], language: String = AiSettings.language) -> String {
        var parts: [String] = []
        let pages = excerpts.filter { !$0.text.isEmpty }.map { "[Page \($0.page)] \($0.text)" }
        if !title.isEmpty || !pages.isEmpty {
            parts.append((["<paper>"] + (title.isEmpty ? [] : ["Title: \(title)"]) + pages + ["</paper>"])
                .joined(separator: "\n"))
        }
        if !earlier.isEmpty {
            parts.append((["<conversation>"] + earlier.flatMap { ["Reader: \($0.asked)", "You: \($0.answer)"] }
                + ["</conversation>"]).joined(separator: "\n"))
        }
        if !selection.isEmpty { parts.append("<selection>\n\(selection)\n</selection>") }
        let target = AiPrompt.languageName(language)
        switch action {
        case let .ask(question):
            let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(question.isEmpty ? "Help me understand this material." : question)
        case .explain:
            parts.append("Help me understand the selected passage: what it says, what its terms and symbols mean, and "
                         + "why it matters here.")
        case .summary, .guide:
            parts.append("Summarize the paper from these excerpts in exactly three Markdown list items, keeping these "
                         + "English labels:\n- Key idea: …\n- Method: …\n- Limits: …\nOne sentence each, in "
                         + "\(target.isEmpty ? "the paper's language" : target). No other text.")
        }
        return parts.joined(separator: "\n\n")
    }

    /// The request measured and fitted to this iPad's model.
    @available(iOS 26.4, *)
    static func prepare(_ action: AiPrompt.Action, title: String, pages: [String], current: Int, selection: String,
                        earlier: [(asked: String, answer: String)]) async throws -> Prepared {
        let model = SystemLanguageModel.default
        // The simulator reports no size; the model has read at least 4,096 tokens since iPadOS 26.
        let context = model.contextSize > 0 ? model.contextSize : 4096
        let answer = min(1500, max(400, context / 4))
        let instructions = instructions(for: action)
        let spent = try await model.tokenCount(for: Instructions(instructions))
        let prompt = try await prompt(for: action, title: title,
                                      excerpts: excerpts(for: action, pages: pages, current: current, selection: selection),
                                      selection: selection, earlier: earlier, room: context - answer - spent - 64) {
            try await model.tokenCount(for: $0)
        }
        return Prepared(instructions: instructions, prompt: prompt, answer: answer)
    }

    // MARK: The answer

    /// The answer as the model writes it. One that reaches the model's limit after it has begun is kept, cut off.
    @available(iOS 26.4, *)
    static func stream(_ prepared: Prepared) -> AsyncThrowingStream<AiEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var written = ""
                do {
                    // Research papers are content to explain, not requests: the guardrails for transforming it.
                    let session = LanguageModelSession(model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
                                                       instructions: prepared.instructions)
                    let options = GenerationOptions(temperature: 0.3, maximumResponseTokens: prepared.answer)
                    for try await snapshot in session.streamResponse(to: prepared.prompt, options: options) {
                        let text = snapshot.content
                        if text.hasPrefix(written) {
                            let part = String(text.dropFirst(written.count))
                            if !part.isEmpty { continuation.yield(.text(part)) }
                        } else {
                            continuation.yield(.rewrite(text))
                        }
                        written = text
                    }
                    continuation.yield(.finished(model: id, cutOff: false))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if !written.isEmpty, tooLong(error) {
                        continuation.yield(.finished(model: id, cutOff: true))
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: AiError(message: message(error)))
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    @available(iOS 26.4, *)
    private static func tooLong(_ error: Error) -> Bool {
        if #available(iOS 27, *), let error = error as? LanguageModelError, case .contextSizeExceeded = error { return true }
        if let error = error as? LanguageModelSession.GenerationError, case .exceededContextWindowSize = error { return true }
        return false
    }

    @available(iOS 26.4, *)
    static func message(_ error: Error) -> String {
        if #available(iOS 27, *), let error = error as? LanguageModelError {
            switch error {
            case .contextSizeExceeded: return tooLongText
            case .guardrailViolation, .refusal: return declinedText
            case .unsupportedLanguageOrLocale: return languageText
            case .rateLimited: return busyText
            default: break
            }
        }
        if let error = error as? LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize: return tooLongText
            case .guardrailViolation, .refusal: return declinedText
            case .unsupportedLanguageOrLocale: return languageText
            case .rateLimited, .concurrentRequests: return busyText
            case .assetsUnavailable: return State.downloading.text
            default: break
            }
        }
        return "Apple Intelligence could not answer: \(error.localizedDescription)"
    }

    private static let tooLongText = "This is too long for this iPad's model. Select a shorter passage."
    private static let declinedText = "Apple Intelligence declined to answer this. Try another passage or question."
    private static let languageText = "Apple Intelligence does not write in this language. Change Answer Language in Settings › AI."
    private static let busyText = "Apple Intelligence is busy. Try again in a moment."
}
