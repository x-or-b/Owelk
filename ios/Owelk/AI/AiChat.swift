import Foundation
import PDFKit

/// A conversation with the AI about the paper open in the reader, kept in the library as the desktop keeps its chats
/// (`ai_threads`, `ai_messages`), so it goes on on any computer. Opening the paper goes on with its latest one.
@MainActor
final class AiChat: ObservableObject {
    struct Turn: Identifiable {
        let id = UUID()
        /// What was asked, as the reader sees it.
        let asked: String
        /// The request as it was sent (what follow-up questions carry).
        var sent = ""
        var answer = ""
        var running = true
        var error: String?
        var cutOff = false
        var model = ""
        /// What the service is doing before it writes (a web search).
        var status: String?
        /// Questions the answer suggests asking next (shown under the last answer).
        var followUps: [String] = []
        /// What came with the question (`context_json`): attachments, web search.
        var context: [String: Any] = [:]
    }

    @Published private(set) var turns: [Turn] = []
    @Published var draft = ""
    /// Selected text the next question is about.
    @Published var attached: String?
    @Published private(set) var running = false
    /// The conversation shown (nil: a new one, made with its first answer).
    @Published private(set) var thread: String?
    /// The conversation shown is about something else (another paper, a collection, nothing in particular): what it
    /// is about ("" when nothing). It is read here until the reader goes on with it (`goOn`) or forks it (`fork`); a
    /// question asked before that (Explain, Summarize) starts a new conversation about this paper.
    @Published private(set) var elsewhere: String?
    private var task: Task<Void, Never>?
    /// The paper's text page by page, read once.
    private var pages: [String]?
    let paper: Paper
    private let document: () -> PDFDocument?
    /// The page being read (from 0): Apple Intelligence reads around it.
    private let page: () -> Int
    private weak var store: LibraryStore?

    init(paper: Paper, document: @escaping () -> PDFDocument?, page: @escaping () -> Int = { 0 }) {
        self.paper = paper
        self.document = document
        self.page = page
    }

    /// The service can be asked: Apple Intelligence ready on this iPad, or a key for the others.
    var canAsk: Bool { AiSettings.ready(AiSettings.service) }

    /// What to do before asking, when `canAsk` is false.
    var setUp: String {
        let service = AiSettings.service
        guard service.needsKey else { return AppleModel.state.text }
        return "Add your Claude or OpenAI API key in Settings (the gear in the library), or choose Apple Intelligence "
            + "with the model button below. The paper's text and your question go to that service when you ask."
    }

    /// The library the conversation is kept in; the conversation chosen in the library is shown, or else the paper's
    /// latest one.
    func keep(in store: LibraryStore, showing chosen: String? = nil) async {
        self.store = store
        guard turns.isEmpty,
              let id = chosen ?? store.library.threads.first(where: { $0.paper == paper.id })?.id else { return }
        await open(id)
    }

    /// Shows a conversation (from any computer), to go on with it.
    func open(_ id: String) async {
        guard !running, let store else { return }
        let turns = Self.turns(of: await store.messages(of: id))
        thread = id
        let chat = store.library.threads.first { $0.id == id }
        elsewhere = chat.flatMap { $0.paper == paper.id ? nil : store.library.place(of: $0) }
        self.turns = turns
    }

    /// An answer without the marks a Mac chat proposed for its paper (a reading guide), which are added on the Mac.
    nonisolated static func withoutMarks(_ text: String) -> String {
        guard text.contains("<marks>") else { return text }
        return text.replacingOccurrences(of: "<marks>[\\s\\S]*?(</marks>|$)", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A conversation's turns: each question with the answer after it.
    nonisolated static func turns(of messages: [AiMessage]) -> [Turn] {
        var turns: [Turn] = []
        for message in messages {
            if message.role == "user" {
                turns.append(Turn(asked: message.display.isEmpty ? message.content : message.display,
                                  sent: message.content, running: false, context: message.context))
            } else if message.role == "assistant", !turns.isEmpty {
                turns[turns.count - 1].answer = withoutMarks(message.content)
                turns[turns.count - 1].model = message.model
                let context = message.context
                turns[turns.count - 1].followUps = (context["followUps"] as? [String] ?? []).filter { !$0.isEmpty }
                turns[turns.count - 1].cutOff = context["cutOff"] as? Bool ?? false
            }
        }
        return turns
    }

    /// Goes on with the conversation about something else, as it is: questions are kept in it, with this paper's
    /// text sent along.
    func goOn() { elsewhere = nil }

    /// Goes on with a copy of the conversation about something else, kept with this paper ("Branch · …").
    func fork() async {
        guard !running, let store, let thread, let copy = await store.forkThread(thread, about: paper) else { return }
        await open(copy)
        elsewhere = nil
    }

    /// A question the last answer suggested.
    func ask(_ question: String) {
        draft = question
        ask()
    }

    /// The question typed (about the attached selection, if any).
    func ask() {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        let selection = attached ?? ""
        draft = ""
        attached = nil
        run(.ask(question), label: selection.isEmpty ? question : "“\(Self.short(selection))” — \(question)",
            selection: selection)
    }

    func explain(_ selection: String) {
        run(.explain, label: "Explain “\(Self.short(selection))”", selection: selection)
    }

    func summarize() {
        // Apple Intelligence reads parts of the paper, and the saved question says so.
        run(.summary, label: AiSettings.service == .apple ? "Summarize this paper (from its first pages and conclusion)"
            : "Summarize this paper")
    }

    func stop() { task?.cancel() }

    /// A new conversation (the one shown stays in the library).
    func clear() {
        task?.cancel()
        turns = []
        thread = nil
        elsewhere = nil
    }

    private func run(_ action: AiPrompt.Action, label: String, selection: String = "") {
        guard !running else { return }
        // A question about this paper isn't added to a conversation about something else.
        if elsewhere != nil {
            turns = []
            thread = nil
            elsewhere = nil
        }
        let service = AiSettings.service
        // A typed question names a new chat with its answer and asks for questions to follow; it may search the web.
        let asking = if case .ask = action { true } else { false }
        let nameChat = asking && thread == nil && turns.isEmpty
        let webSearch = asking && AiSettings.webSearch(for: service)
        let done = turns.filter { !$0.running && $0.error == nil && !$0.answer.isEmpty }
        let history = done.suffix(6).flatMap { [("user", $0.sent.isEmpty ? $0.asked : $0.sent), ("assistant", $0.answer)] }
        // The on-device model has room for little: what was asked (not the excerpts sent with it) and the answers.
        let recent = done.suffix(2).map { (asked: $0.asked, answer: $0.answer) }
        let turn = Turn(asked: label, context: webSearch ? ["webSearch": true] : [:])
        turns.append(turn)
        running = true
        let paper = paper, document = document(), current = page()
        let known = pages
        task = Task { [weak self] in
            // The paper's text, once per paper, read off the main thread.
            let pages: [String]
            if let known {
                pages = known
            } else if let document {
                let shared = SharedDocument(document)
                pages = await Task.detached(priority: .userInitiated) { AiPrompt.pages(of: shared.document) }.value
            } else {
                pages = []
            }
            self?.pages = pages
            var finished = false
            // The model, effort and web search chosen in the chat (the desktop's, kept per service).
            let model = AiSettings.model(for: service)
            let effort = AiSettings.effort(for: service, model: AiModels.shared.model(model, of: service))
            do {
                let stream: AsyncThrowingStream<AiEvent, Error>
                if service == .apple {
                    guard #available(iOS 26.4, *) else { throw AiError(message: AppleModel.State.tooOld.text) }
                    let prepared = try await AppleModel.prepare(action, title: paper.title, pages: pages,
                                                                current: current, selection: selection, earlier: recent)
                    self?.update(turn.id) { $0.sent = prepared.prompt }
                    stream = AppleModel.stream(prepared)
                } else {
                    let prompt = AiPrompt.build(action, title: paper.title, paperText: AiPrompt.paperText(pages),
                                                selection: selection, nameChat: nameChat, followUps: asking,
                                                webSearch: webSearch)
                    self?.update(turn.id) { $0.sent = prompt.text }
                    stream = AiClient.stream(AiRequest(service: service, model: model, key: AiSettings.key(for: service),
                                                       prompt: prompt, history: history, effort: effort,
                                                       webSearch: webSearch))
                }
                for try await event in stream {
                    switch event {
                    case let .text(part): self?.update(turn.id) { $0.answer += part; $0.status = nil }
                    case let .rewrite(whole): self?.update(turn.id) { $0.answer = whole; $0.status = nil }
                    case let .status(doing): self?.update(turn.id) { $0.status = doing }
                    case let .finished(model, cutOff):
                        finished = true
                        self?.update(turn.id) { $0.model = model; $0.cutOff = cutOff }
                    }
                }
            } catch {
                self?.update(turn.id) { $0.error = error.localizedDescription }
            }
            // The chat's name and the questions to ask next are kept apart from the answer, as the desktop keeps them.
            var name = ""
            self?.update(turn.id) {
                $0.running = false
                $0.status = nil
                name = AnswerParts.takeTitle(&$0.answer)
                $0.followUps = AnswerParts.takeFollowUps(&$0.answer)
            }
            self?.running = false
            // A finished answer is kept with its question, as the desktop keeps them.
            if finished, let self, let done = self.turns.first(where: { $0.id == turn.id }), !done.answer.isEmpty,
               let store = self.store {
                let asked: [String: Any] = webSearch ? ["webSearch": true] : [:]
                self.thread = await store.saveTurn(in: self.thread, about: paper, title: name.isEmpty ? label : name,
                                                   sent: done.sent, display: label, answer: done.answer,
                                                   selection: selection, cutOff: done.cutOff, provider: service.rawValue,
                                                   model: done.model.isEmpty ? model : done.model, asked: asked,
                                                   followUps: done.followUps)
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout Turn) -> Void) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        change(&turns[index])
    }

    private static func short(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > 60 ? String(flat.prefix(60)) + "…" : flat
    }
}

/// A PDF read off the main thread (PDFKit reads pages' text from any thread).
private struct SharedDocument: @unchecked Sendable {
    let document: PDFDocument
    init(_ document: PDFDocument) { self.document = document }
}
