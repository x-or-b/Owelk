import Foundation
import PDFKit
import UIKit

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
        /// The saved answer's ID (marks added from it remember it).
        var answerId = ""
    }

    /// Something sent with the next question, as on the desktop: a picture, or another paper read with this one.
    struct Attachment: Identifiable, Equatable {
        let id = UUID()
        /// A picture's name when it comes from the paper ("Page 3"; a photo has none), or the paper's title.
        let name: String
        var picture: Data?
        var paper: Paper?
    }

    @Published private(set) var turns: [Turn] = []
    @Published var draft = ""
    /// Pictures and papers for the next question (at most 6 pictures, as the desktop sends).
    @Published private(set) var pending: [Attachment] = []
    /// Other papers this chat reads: each question sends them with this paper until a new chat (as the desktop's
    /// chat goes on with the papers attached to it); a chat opened again reads those it is linked to.
    @Published private(set) var reading: [Paper] = []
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
        pending = []
        reading = (store.library.chatDocuments[id] ?? []).compactMap { store.library.document($0) }
            .filter { $0.id != paper.id }.reduce(into: [Paper]()) { papers, paper in
                if !papers.contains(where: { $0.id == paper.id }) { papers.append(paper) }
            }
        let chat = store.library.threads.first { $0.id == id }
        elsewhere = chat.flatMap { $0.paper == paper.id ? nil : store.library.place(of: $0) }
        self.turns = turns
    }

    /// A conversation's turns: each question with the answer after it.
    nonisolated static func turns(of messages: [AiMessage]) -> [Turn] {
        var turns: [Turn] = []
        for message in messages {
            if message.role == "user" {
                turns.append(Turn(asked: message.display.isEmpty ? message.content : message.display,
                                  sent: message.content, running: false, context: message.context))
            } else if message.role == "assistant", !turns.isEmpty {
                // Its marks for the paper stay in it: the answer shows them as a card (AnswerParts).
                turns[turns.count - 1].answer = message.content
                turns[turns.count - 1].answerId = message.id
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

    /// A reading guide for this paper, in a chat of its own ("Reading Guide · …"), as the desktop's.
    func guide() {
        guard !running, AiSettings.service != .apple else { return }
        clear()
        run(.guide, label: "Reading Guide")
    }

    func summarize() {
        // Apple Intelligence reads parts of the paper, and the saved question says so.
        run(.summary, label: AiSettings.service == .apple ? "Summarize this paper (from its first pages and conclusion)"
            : "Summarize this paper")
    }

    /// A picture for the next question, made a PNG of at most 1568 pixels on its long side (what vision models use).
    func attach(picture: UIImage, name: String = "") {
        guard pending.filter({ $0.picture != nil }).count < 6, let png = Self.png(picture) else { return }
        pending.append(Attachment(name: name, picture: png))
    }

    /// The page being read, as a picture for the next question.
    func attachPage() {
        let number = page()
        guard let page = document()?.page(at: number) else { return }
        let bounds = page.bounds(for: .cropBox)
        let scale = 1568 / max(bounds.width, bounds.height, 1)
        let picture = page.thumbnail(of: CGSize(width: bounds.width * scale, height: bounds.height * scale), for: .cropBox)
        attach(picture: picture, name: "Page \(number + 1)")
    }

    /// Another paper read whole with this one (a Library paper, or a PDF attached from Files).
    func attach(_ other: Paper) {
        guard other.id != paper.id, !pending.contains(where: { $0.paper?.id == other.id }),
              !reading.contains(where: { $0.id == other.id }) else { return }
        pending.append(Attachment(name: other.title, paper: other))
    }

    func detach(_ id: UUID) { pending.removeAll { $0.id == id } }

    /// Stops sending a paper with this chat's questions.
    func stopReading(_ other: Paper) { reading.removeAll { $0.id == other.id } }

    nonisolated static func png(_ image: UIImage, longest: CGFloat = 1568) -> Data? {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        let scale = min(1, longest / max(pixels.width, pixels.height))
        let size = CGSize(width: max(1, (pixels.width * scale).rounded()), height: max(1, (pixels.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func stop() { task?.cancel() }

    /// A new conversation (the one shown stays in the library).
    func clear() {
        task?.cancel()
        turns = []
        pending = []
        reading = []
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
        let guiding = if case .guide = action { true } else { false }
        let nameChat = asking && thread == nil && turns.isEmpty
        let webSearch = asking && AiSettings.webSearch(for: service)
        let done = turns.filter { !$0.running && $0.error == nil && !$0.answer.isEmpty }
        let history = done.suffix(6).flatMap { [("user", $0.sent.isEmpty ? $0.asked : $0.sent), ("assistant", $0.answer)] }
        // The on-device model has room for little: what was asked (not the excerpts sent with it) and the answers
        // (without the marks and notes a Mac answer may hold).
        let recent = done.suffix(2).map { (asked: $0.asked, answer: AnswerParts.of($0.answer).text) }
        // Pictures and other papers go with this question; Apple Intelligence reads only this paper.
        let attachments = pending
        if service == .apple, !attachments.isEmpty {
            var refused = Turn(asked: label, running: false)
            refused.error = "Apple Intelligence reads only this paper. Choose a Claude or OpenAI model to send pictures "
                + "or other papers, then ask again."
            turns.append(refused)
            return
        }
        pending = []
        let pictures = attachments.compactMap { attachment in attachment.picture.map { (attachment.name, $0) } }
        // Papers attached now join those the chat reads; all go with every question.
        let added = attachments.compactMap(\.paper)
        let before = reading
        let others = before + added
        reading = others
        // The pictures go to the sync folder now, so every computer shows them with the question.
        let files = pictures.compactMap { store?.saveChatPicture($0.1) }
        var asked: [String: Any] = webSearch ? ["webSearch": true] : [:]
        if !pictures.isEmpty || !added.isEmpty {
            asked["attachments"] = (pictures.isEmpty ? [] : ["image"]) + (added.isEmpty ? [] : ["papers"])
        }
        if !pictures.isEmpty {
            asked["images"] = pictures.map { $0.0.isEmpty ? "Image" : $0.0 }
            if files.count == pictures.count { asked["imageFiles"] = files.map { "file:///ai-attachments/" + $0 } }
        }
        if !added.isEmpty {
            asked["papers"] = added.map(\.title)
            asked["paperCount"] = others.count + 1
        }
        let turn = Turn(asked: label, context: asked)
        turns.append(turn)
        running = true
        let paper = paper, document = document(), current = page()
        let known = pages
        let sources = others.map { store?.fileURL(of: $0) }
        let conversation = history.reduce(0) { $0 + $1.1.count }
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
                    // Other papers each under their marker (P1 is this one), read off the main thread; one whose PDF
                    // gives no text is named as not read.
                    var text = AiPrompt.paperText(pages)
                    var markers: [String] = []
                    if !others.isEmpty {
                        let read = await Task.detached(priority: .userInitiated) {
                            sources.map { url in url.flatMap(PDFDocument.init(url:)).map { AiPrompt.paperText(of: $0) } ?? "" }
                        }.value
                        markers = ["P1: \(paper.title)"] + others.indices.map { "P\($0 + 2): \(others[$0].title)" }
                        text = "=== \(markers[0]) ===\n" + text + "\n"
                        for (index, other) in read.enumerated() where !other.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            text += "=== \(markers[index + 1]) ===\n" + other + "\n"
                        }
                        let unread = others.indices.filter { read[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        if !unread.isEmpty { self?.update(turn.id) { $0.context["unread"] = unread.map { others[$0].title } } }
                    }
                    let prompt = AiPrompt.build(action, title: paper.title, paperText: text, selection: selection,
                                                nameChat: nameChat, followUps: asking || guiding, webSearch: webSearch,
                                                markers: markers, budget: AiPrompt.room(for: service, conversation: conversation),
                                                images: pictures.map(\.0))
                    self?.update(turn.id) { $0.sent = prompt.text }
                    stream = AiClient.stream(AiRequest(service: service, model: model, key: AiSettings.key(for: service),
                                                       prompt: prompt, history: history, effort: effort,
                                                       webSearch: webSearch, images: pictures.map(\.1)))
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
                // What was attached waits for the question asked again.
                if !finished, let self, self.pending.isEmpty {
                    self.reading = before
                    self.pending = attachments
                }
            }
            // The chat's name and the questions to ask next are kept apart from the answer, as the desktop keeps them.
            var name = ""
            // Page citations become links to their papers' places, as the desktop stores them.
            let documents = [paper.documentId] + others.map(\.documentId)
            self?.update(turn.id) {
                $0.running = false
                $0.status = nil
                name = AnswerParts.takeTitle(&$0.answer)
                $0.followUps = AnswerParts.takeFollowUps(&$0.answer)
                if service != .apple { $0.answer = AiPrompt.withPageLinks($0.answer, documents: documents) }
            }
            self?.running = false
            // A finished answer is kept with its question, as the desktop keeps them.
            if finished, let self, let done = self.turns.first(where: { $0.id == turn.id }), !done.answer.isEmpty,
               let store = self.store {
                let title = guiding ? "Reading Guide · " + paper.title : name.isEmpty ? label : name
                self.thread = await store.saveTurn(in: self.thread, about: paper, title: title,
                                                   sent: done.sent, display: label, answer: done.answer,
                                                   selection: selection, cutOff: done.cutOff, provider: service.rawValue,
                                                   model: done.model.isEmpty ? model : done.model, asked: done.context,
                                                   followUps: done.followUps)
                if let thread = self.thread, !others.isEmpty { store.link(thread, to: others.map(\.documentId)) }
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
