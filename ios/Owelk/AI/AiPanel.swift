import PhotosUI
import SwiftUI

/// The AI over the paper, in a small window of its own: moved by its bar, sized from either bottom corner (unmarked),
/// and its conversation as see-through as the reader likes (the paper shows under it; the bar stays solid, so it can
/// always be found, moved and closed). Where it was, its size and its opacity are kept.
struct FloatingAiPanel: View {
    @EnvironmentObject private var store: LibraryStore
    @ObservedObject var model: ReaderModel
    /// Moved or sized by the reader (until then it sits at the top right).
    @AppStorage("ai.window.placed") private var placed = false
    @AppStorage("ai.window.x") private var x = 0.0
    @AppStorage("ai.window.y") private var y = 0.0
    @AppStorage("ai.window.width") private var width = 400.0
    @AppStorage("ai.window.height") private var height = 560.0
    @AppStorage("ai.window.opacity") private var opacity = 1.0
    /// A drag under way, measured on the screen (the window moving under the finger would otherwise feed back into
    /// the drag), and kept only when the finger lifts.
    @GestureState private var moving = CGSize.zero
    @GestureState private var sizing: Sizing?
    /// The list of chats is open over the conversation.
    @State private var listing = false

    static let smallest = CGSize(width: 300, height: 260)

    /// A bottom corner the window is sized from; the other side stays where it is.
    enum Corner { case left, right }

    struct Sizing {
        let corner: Corner
        let drag: CGSize
    }

    var body: some View {
        GeometryReader { space in
            let area = space.size
            let rest = Self.frame(in: area, at: placed ? CGPoint(x: x, y: y) : nil, width: width, height: height)
            let frame = sizing.map { Self.sized(rest, by: $0.drag, from: $0.corner, in: area) }
                ?? Self.moved(rest, by: moving, in: area)
            VStack(spacing: 0) {
                bar(rest, in: area)
                Divider()
                FloatingConversation(model: model)
                    .background(Color(uiColor: .systemBackground))
                    .compositingGroup()
                    .opacity(opacity)
                    .overlay {
                        if listing {
                            WindowChats(chat: model.ai, paper: model.paper) { id in
                                listing = false
                                Task { await model.ai.open(id) }
                            }
                            .background(Color(uiColor: .systemBackground))
                        }
                    }
            }
            .frame(width: frame.width, height: frame.height)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(uiColor: .separator)))
            .overlay(alignment: .bottomLeading) { grip(.left, rest, in: area) }
            .overlay(alignment: .bottomTrailing) { grip(.right, rest, in: area) }
            .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
            .offset(x: frame.minX, y: frame.minY)
        }
    }

    /// Where the window is in an area: as it was left, kept inside the area; at first, at the top right.
    static func frame(in area: CGSize, at origin: CGPoint?, width: Double, height: Double) -> CGRect {
        let size = CGSize(width: max(smallest.width, min(width, area.width - 16)),
                          height: max(smallest.height, min(height, area.height - 16)))
        let left = origin?.x ?? area.width - size.width - 16
        let top = origin?.y ?? 16
        return CGRect(x: max(8, min(left, area.width - size.width - 8)), y: max(8, min(top, area.height - size.height - 8)),
                      width: size.width, height: size.height)
    }

    /// The window moved by a drag, kept inside the area.
    static func moved(_ frame: CGRect, by drag: CGSize, in area: CGSize) -> CGRect {
        Self.frame(in: area, at: CGPoint(x: frame.minX + drag.width, y: frame.minY + drag.height),
                   width: frame.width, height: frame.height)
    }

    /// The window sized from a bottom corner: its top and its other side stay put, and it grows only into the room
    /// there is (a window at the right edge grows wider from its left corner).
    static func sized(_ frame: CGRect, by drag: CGSize, from corner: Corner, in area: CGSize) -> CGRect {
        let height = max(smallest.height, min(frame.height + drag.height, area.height - 8 - frame.minY))
        switch corner {
        case .right:
            let width = max(smallest.width, min(frame.width + drag.width, area.width - 8 - frame.minX))
            return CGRect(x: frame.minX, y: frame.minY, width: width, height: height)
        case .left:
            let width = max(smallest.width, min(frame.width - drag.width, frame.maxX - 8))
            return CGRect(x: frame.maxX - width, y: frame.minY, width: width, height: height)
        }
    }

    private func keep(_ frame: CGRect) {
        placed = true
        x = frame.minX
        y = frame.minY
        width = frame.width
        height = frame.height
    }

    private func bar(_ rest: CGRect, in area: CGSize) -> some View {
        HStack(spacing: 10) {
            // Every chat, this paper's first.
            Button {
                listing.toggle()
            } label: {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(listing ? Theme.accent : Color.primary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Chats")
            .accessibilityAddTraits(listing ? .isSelected : [])
            .padding(.leading, 10)
            // The handle: the window moves from here, not from the controls beside it.
            HStack(spacing: 10) {
                Text("AI").font(.headline)
                Spacer(minLength: 8)
            }
            .padding(.vertical, 10)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .updating($moving) { drag, moving, _ in moving = drag.translation }
                .onEnded { drag in keep(Self.moved(rest, by: drag.translation, in: area)) })
            Image(systemName: "circle.lefthalf.filled").foregroundStyle(.secondary).accessibilityHidden(true)
            Slider(value: $opacity, in: 0.35...1).frame(width: 90).accessibilityLabel("Opacity")
            Button {
                listing = false
                model.ai.clear()
            } label: {
                Label("New Chat", systemImage: "square.and.pencil")
            }
            .labelStyle(.iconOnly)
            .disabled(model.ai.turns.isEmpty || model.ai.running)
            Button {
                model.showsAI = false
            } label: {
                Label("Close", systemImage: "xmark")
            }
            .labelStyle(.iconOnly)
            .padding(.trailing, 14)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(uiColor: .systemBackground))
        .tint(.primary)
    }

    /// A bottom corner, unmarked, that sizes the window when dragged.
    private func grip(_ corner: Corner, _ rest: CGRect, in area: CGSize) -> some View {
        Color.clear
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($sizing) { drag, sizing, _ in sizing = Sizing(corner: corner, drag: drag.translation) }
                .onEnded { drag in keep(Self.sized(rest, by: drag.translation, from: corner, in: area)) })
            .accessibilityLabel("Resize")
    }
}

/// The chats the window can show: this paper's, those of the collections it is in, then every other one (the Mac's
/// among them). Those about something else are read in the window.
private struct WindowChats: View {
    @EnvironmentObject private var store: LibraryStore
    @ObservedObject var chat: AiChat
    let paper: Paper
    let open: (String) -> Void

    var body: some View {
        let library = store.library
        let collections = Set(paper.collections.map { "collection:" + $0 })
        let here = library.threads.filter { $0.paper == paper.id }
        let near = library.threads.filter { $0.paper != paper.id && collections.contains($0.folder) }
        let rest = library.threads.filter { $0.paper != paper.id && !collections.contains($0.folder) }
        List {
            group("This Paper", here, places: false)
            group("This Paper's Collections", near, places: true)
            group("Other Chats", rest, places: true)
        }
        .listStyle(.plain)
        .contentMargins(.horizontal, 12, for: .scrollContent)
        .overlay {
            if library.threads.isEmpty {
                Text("No chats yet.").foregroundStyle(.secondary)
            }
        }
        .disabled(chat.running)
    }

    @ViewBuilder
    private func group(_ title: String, _ chats: [AiThread], places: Bool) -> some View {
        if !chats.isEmpty {
            Section(title) {
                ForEach(chats) { item in
                    Button {
                        open(item.id)
                    } label: {
                        HStack {
                            ChatRow(chat: item, place: places ? store.library.place(of: item) : "")
                            Spacer(minLength: 8)
                            if item.id == chat.thread {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .accessibilityAddTraits(item.id == chat.thread ? .isSelected : [])
                    // The chat shown, gone to the Trash, leaves a new one.
                    .modifier(ChatActions(chat: item) { if item.id == chat.thread { chat.clear() } })
                }
            }
        }
    }
}

/// The window's conversation, apart from the window: moving or sizing the window, or turning pages, doesn't redraw
/// the answers (the chat redraws them as they change).
private struct FloatingConversation: View {
    let model: ReaderModel

    var body: some View {
        AiPanel(chat: model.ai)
    }
}

/// The AI's conversation about the paper: answers about it, a three-line summary, and explanations of selected text.
/// Places the answers cite ([p. 3: "…"]) are links the reader follows (`PaperLinks`).
struct AiPanel: View {
    @EnvironmentObject private var store: LibraryStore
    @ObservedObject var chat: AiChat
    @FocusState private var typing: Bool
    /// Adding to the next question: a photo, papers from the Library, a PDF from Files.
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var choosingPapers = false
    @State private var choosingFile = false
    @State private var composerWidth: CGFloat = 0
    /// The model the next question goes to, chosen here as on the desktop (for every chat).
    @State private var choice = Choice()
    @State private var picking = false

    struct Choice: Equatable {
        var service = AiSettings.service
        var model = AiSettings.model(for: AiSettings.service)
        var effort = ""
        var web = false

        @MainActor init() {
            effort = AiSettings.effort(for: service, model: AiModels.shared.model(model, of: service))
            web = AiSettings.webSearch(for: service)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if chat.turns.isEmpty { start }
                        ForEach(chat.turns) { turn in
                            TurnView(turn: turn, chat: chat.thread, paper: chat.paper,
                                     ask: turn.id == chat.turns.last?.id && chat.canAsk && chat.elsewhere == nil
                                         ? { chat.ask($0) } : nil)
                                .id(turn.id)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: chat.turns.last?.answer) { _, _ in
                    if let last = chat.turns.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Divider()
            composer
        }
        .tint(.primary)
    }

    private var start: some View {
        VStack(alignment: .leading, spacing: 12) {
            if chat.canAsk {
                Text("Ask about this paper, or select text and choose Explain or Ask AI.")
                    .foregroundStyle(.secondary)
                Button {
                    chat.summarize()
                } label: {
                    Label("Summarize This Paper", systemImage: "list.bullet")
                }
                .buttonStyle(.bordered)
                // What the paper is about, the order to read it in and its key passages marked (not on this iPad's
                // own model: it reads a few pages at a time).
                if choice.service != .apple {
                    Button {
                        chat.guide()
                    } label: {
                        Label("Reading Guide", systemImage: "highlighter")
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Text(chat.setUp + " Past chats, the Mac's among them, are under the menu button at the top left.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var composer: some View {
        if let elsewhere = chat.elsewhere, chat.attached == nil {
            // Asked here, a question carries this paper's text: kept in that chat, or in a copy kept with this paper.
            VStack(alignment: .leading, spacing: 10) {
                Text(elsewhere.isEmpty ? "This chat isn't about this paper." : "This chat is about “\(elsewhere)”.")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                HStack(spacing: 10) {
                    Button {
                        chat.goOn()
                    } label: {
                        Label("Continue", systemImage: "arrow.turn.down.right").frame(maxWidth: .infinity)
                    }
                    Button {
                        Task { await chat.fork() }
                    } label: {
                        Label("Fork for This Paper", systemImage: "arrow.triangle.branch").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(chat.running)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        } else {
            questionField
        }
    }

    private var questionField: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let attached = chat.attached {
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1).fill(.secondary).frame(width: 3)
                    Text(attached).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    Spacer()
                    Button {
                        chat.attached = nil
                    } label: {
                        Image(systemName: "xmark").imageScale(.small)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Remove the selection")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                if !chat.pending.isEmpty || !chat.reading.isEmpty { pendingChips }
                TextField(chat.attached == nil ? "Ask about this paper" : "Ask about the selection", text: $chat.draft,
                          axis: .vertical)
                    .lineLimit(1...6)
                    .focused($typing)
                    .onSubmit { chat.ask() }
                // The desktop's composer bar: context, model, reasoning effort, web search, then Send. A narrow
                // window shows the effort as a gauge instead of its name.
                composerBar(compact: composerWidth > 0 && composerWidth < 340)
            }
            .padding(10)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { composerWidth = $0 }
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
        .padding(12)
        .onChange(of: chat.attached) { _, attached in if attached != nil { typing = true } }
        .onAppear {
            if chat.attached != nil { typing = true }
            // Chosen in Settings meanwhile.
            choice = Choice()
        }
    }

    private func composerBar(compact: Bool) -> some View {
        HStack(spacing: 6) {
            if choice.service != .apple { attachMenu }
            modelChip
            effortChip(compact: compact)
            if choice.service != .apple { webToggle }
            Spacer(minLength: 4)
            if chat.running {
                Button {
                    chat.stop()
                } label: {
                    Image(systemName: "stop.circle.fill").font(.title2)
                }
                .accessibilityLabel("Stop")
            } else {
                Button {
                    chat.ask()
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .tint(Theme.accent)
                .disabled(chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send")
            }
        }
    }

    /// The desktop's "Add context" menu, as far as the iPad goes: pictures and other papers (Apple Intelligence
    /// reads only this paper, so it has none).
    private var attachMenu: some View {
        Menu {
            Button {
                choosingPhoto = true
            } label: {
                Label("Photo…", systemImage: "photo")
            }
            Button {
                chat.attachPage()
            } label: {
                Label("This Page as Picture", systemImage: "doc.richtext")
            }
            Divider()
            Button {
                choosingPapers = true
            } label: {
                Label("Papers…", systemImage: "doc.on.doc")
            }
            Button {
                choosingFile = true
            } label: {
                Label("PDF from Files…", systemImage: "folder")
            }
        } label: {
            Image(systemName: "paperclip")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add Context")
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let picture = UIImage(data: data) {
                    chat.attach(picture: picture)
                }
            }
        }
        .sheet(isPresented: $choosingPapers) {
            PaperChooser(except: chat.paper) { chat.attach($0) }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            guard case let .success(urls) = result else { return }
            Task {
                for url in urls {
                    if let paper = await store.attachFile(url) { chat.attach(paper) }
                }
            }
        }
    }

    /// What goes with the next question, each with a button to take it off.
    private var pendingChips: some View {
        ChipFlow(spacing: 6, leading: true) {
            // Papers the chat reads with every question.
            ForEach(chat.reading) { other in
                HStack(spacing: 5) {
                    Image(systemName: "doc.text").imageScale(.small)
                    Text("Paper · " + other.title).lineLimit(1)
                    Button {
                        chat.stopReading(other)
                    } label: {
                        Image(systemName: "xmark").imageScale(.small)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Reading")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
            ForEach(chat.pending) { item in
                HStack(spacing: 5) {
                    if let data = item.picture, let picture = UIImage(data: data) {
                        Image(uiImage: picture).resizable().scaledToFill().frame(width: 20, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    } else {
                        Image(systemName: "doc.text").imageScale(.small)
                    }
                    Text(item.paper != nil ? "Paper · " + item.name : item.name.isEmpty ? "Image" : item.name).lineLimit(1)
                    Button {
                        chat.detach(item.id)
                    } label: {
                        Image(systemName: "xmark").imageScale(.small)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
        }
    }

    private var modelChip: some View {
        Button {
            picking = true
        } label: {
            Self.chip(Text(AiModels.shared.model(choice.model, of: choice.service).shortName))
        }
        .buttonStyle(.plain)
        .layoutPriority(-1)
        .accessibilityLabel("Model")
        .accessibilityValue(AiModels.shared.model(choice.model, of: choice.service).name)
        .popover(isPresented: $picking) {
            ModelPicker(service: choice.service, model: choice.model) { service, model in
                AiSettings.choose(model, of: service)
                choice = Choice()
            }
            .presentationCompactAdaptation(.popover)
        }
    }

    /// The reasoning efforts the model takes (none: no control), as the desktop's effort chip.
    @ViewBuilder
    private func effortChip(compact: Bool) -> some View {
        let model = AiModels.shared.model(choice.model, of: choice.service)
        if !model.efforts.isEmpty {
            Menu {
                Picker("Reasoning Effort", selection: Binding(get: { choice.effort }, set: { value in
                    AiSettings.setEffort(value, for: choice.service)
                    choice = Choice()
                })) {
                    ForEach(model.efforts, id: \.self) { Text(AiModel.effortName($0)).tag($0) }
                }
            } label: {
                if compact {
                    Self.chip(Image(systemName: "gauge.with.dots.needle.50percent"))
                } else {
                    Self.chip(Text(AiModel.effortName(choice.effort)))
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Reasoning Effort")
        }
    }

    /// The service's own web search for typed questions, kept per service (off at first: each search is billed).
    private var webToggle: some View {
        Button {
            AiSettings.setWebSearch(!choice.web, for: choice.service)
            choice = Choice()
        } label: {
            Image(systemName: "globe")
                .font(.callout)
                .foregroundStyle(choice.web ? Theme.accent : Color.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search the Web")
        .accessibilityAddTraits(choice.web ? .isSelected : [])
    }

    /// A small control in the composer bar: its value and a chevron, on a neutral capsule.
    private static func chip(_ value: some View) -> some View {
        HStack(spacing: 3) {
            value.lineLimit(1)
            Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(.secondary)
        }
        .font(.footnote)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        .contentShape(Capsule())
    }
}

/// A question on the right, as in a messaging app, with what came with it; its answer across the column, with the
/// notes it proposes; a finished answer can be copied, and the last one offers the questions to ask next.
struct TurnView: View {
    let turn: AiChat.Turn
    /// The chat and the paper it is about, which a proposed note links to.
    var chat: String?
    var paper: Paper?
    /// Asks a suggested question (the last answer's, in a chat that can be asked).
    var ask: ((String) -> Void)?
    @State private var copied = false

    var body: some View {
        let parts = AnswerParts.of(turn.answer)
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .trailing, spacing: 6) {
                QuestionChips(context: turn.context, paper: paper?.title ?? "")
                Text(turn.asked)
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                    .textSelection(.enabled)
            }
            .padding(.leading, 40)
            .frame(maxWidth: .infinity, alignment: .trailing)
            if !parts.text.isEmpty { AnswerText(text: parts.text) }
            if !parts.marks.isEmpty {
                MarksCard(marks: parts.marks, origin: chat.flatMap { turn.answerId.isEmpty ? nil : "\($0)/\(turn.answerId)" },
                          paper: paper)
            }
            ForEach(Array(parts.notes.enumerated()), id: \.offset) { _, note in
                ProposedNote(note: note, chat: chat, paper: paper)
            }
            if turn.running, parts.text.isEmpty || parts.preparing {
                HStack(spacing: 8) {
                    ProgressView()
                    if let status = turn.status ?? (parts.preparing ? "Writing a note…" : nil) {
                        Text(status).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            if turn.cutOff { Text("The answer was cut off at its length limit.").font(.caption).foregroundStyle(.secondary) }
            if let error = turn.error { Text(error).font(.callout).foregroundStyle(.red) }
            if !turn.running, !parts.plain.isEmpty { copy(parts.plain) }
            if let ask, !turn.running, !turn.followUps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(turn.followUps, id: \.self) { question in
                        Button {
                            ask(question)
                        } label: {
                            Label(question, systemImage: "arrow.turn.down.right")
                                .font(.footnote)
                                .multilineTextAlignment(.leading)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// The answer as written, its formulas in LaTeX and its notes' Markdown in place (as the desktop's Copy answer):
    /// drawn formulas don't copy as text.
    private func copy(_ text: String) -> some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.callout)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(copied ? "Copied" : "Copy Answer")
    }
}

/// What came with a question, as the desktop's chips above it show it (`sentAttachments`): the paper, pages, the
/// selection, other papers, a collection, notes, pictures (shown small; a tap shows one whole) and web search.
struct QuestionChips: View {
    @EnvironmentObject private var store: LibraryStore
    let context: [String: Any]
    /// The chat's paper, named on its chip.
    var paper = ""
    @State private var shown: Shown?

    struct Shown: Identifiable {
        let id = UUID()
        let image: UIImage
        let name: String
    }

    struct Chip: Equatable {
        var icon: String
        var text: String
        /// A picture's file in the sync folder.
        var picture = ""
    }

    var body: some View {
        let chips = Self.chips(context, paper: paper)
        if !chips.isEmpty {
            ChipFlow(spacing: 6) {
                ForEach(Array(chips.enumerated()), id: \.offset) { _, chip in
                    if let picture = chip.picture.isEmpty ? nil : store.chatPicture(chip.picture) {
                        Button {
                            shown = Shown(image: picture, name: chip.text)
                        } label: {
                            Self.label(chip, picture: picture)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Self.label(chip, picture: nil)
                    }
                }
            }
            .sheet(item: $shown) { shown in
                NavigationStack {
                    Image(uiImage: shown.image).resizable().scaledToFit().padding()
                        .navigationTitle(shown.name).navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { self.shown = nil } } }
                }
            }
        }
    }

    private static func label(_ chip: Chip, picture: UIImage?) -> some View {
        HStack(spacing: 5) {
            if let picture {
                Image(uiImage: picture).resizable().scaledToFill().frame(width: 20, height: 16)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else {
                Image(systemName: chip.icon).imageScale(.small)
            }
            Text(chip.text).lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
    }

    static func chips(_ context: [String: Any], paper: String = "") -> [Chip] {
        func flat(_ text: Any?) -> String {
            let words = (text as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return words.count > 60 ? String(words.prefix(60)) + "…" : words
        }
        var chips: [Chip] = []
        for kind in context["attachments"] as? [String] ?? [] {
            switch kind {
            case "paper": chips.append(Chip(icon: "doc.text", text: "Paper" + (paper.isEmpty ? "" : " · " + paper)))
            case "selection": chips.append(Chip(icon: "text.quote", text: "Selection · " + flat(context["selection"])))
            case "quote": chips.append(Chip(icon: "text.quote", text: "Quote · " + flat(context["quote"])))
            case "papers":
                for name in context["papers"] as? [String] ?? [] { chips.append(Chip(icon: "doc.text", text: "Paper · " + name)) }
            case "collection":
                chips.append(Chip(icon: "folder", text: "Collection · \(context["collectionName"] as? String ?? "") · "
                                  + "\(context["paperCount"] as? Int ?? 0) papers in full"))
            case "library":
                let name = context["collectionName"] as? String ?? ""
                let searched = (context["searched"] as? [Any])?.count ?? 0
                chips.append(Chip(icon: "books.vertical", text: (context["tooLong"] as? Bool == true ? "Too long to send whole · " : "")
                                  + (!name.isEmpty ? "Collection · " + name
                                     : searched > 1 ? "Passages from \(searched) papers" : "Library passages")))
            case "notes":
                for title in context["notes"] as? [String] ?? [] { chips.append(Chip(icon: "note.text", text: "Note · " + title)) }
            case "image":
                let names = context["images"] as? [String] ?? []
                let files = (context["imageFiles"] as? [String] ?? []).map { URL(string: $0)?.lastPathComponent ?? "" }
                for index in 0..<max(1, names.count, files.count) {
                    chips.append(Chip(icon: "photo", text: index < names.count && !names[index].isEmpty ? names[index] : "Image",
                                      picture: index < files.count ? files[index] : ""))
                }
            default:
                if kind.hasPrefix("page ") { chips.append(Chip(icon: "doc.plaintext", text: "Page \(kind.dropFirst(5)) text")) }
            }
        }
        for name in context["unread"] as? [String] ?? [] { chips.append(Chip(icon: "doc.text", text: "Not read · " + name)) }
        if context["webSearch"] as? Bool == true { chips.append(Chip(icon: "globe", text: "Web search")) }
        return chips
    }
}

/// Chips in rows, wrapping at the column's edge, kept to the trailing side (above a question) or the leading one.
struct ChipFlow: Layout {
    var spacing: CGFloat = 6
    var leading = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            var x = leading ? bounds.minX : bounds.maxX - row.width
            for index in row.items {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
                x += min(size.width, bounds.width) + spacing
            }
            y += row.height + spacing
        }
    }

    private func rows(_ subviews: Subviews, width: CGFloat) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let item = min(size.width, width)
            if let last = rows.last, last.width + spacing + item <= width {
                rows[rows.count - 1].items.append(index)
                rows[rows.count - 1].width += spacing + item
                rows[rows.count - 1].height = max(last.height, size.height)
            } else {
                rows.append(([index], item, size.height))
            }
        }
        return rows
    }
}

/// The marks a reading guide proposes for its paper, as the desktop's card lists them: each with its colour (by
/// what it marks), its page and words, and its comment; a tap goes to that place. They are added on a Mac (the card
/// there has Add to Paper); once they are, every computer shows how many are on the paper.
private struct MarksCard: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.openURL) private var openURL
    let marks: [AnswerParts.Mark]
    /// The answer the marks came from ("<thread>/<message>"), as added marks remember it.
    let origin: String?
    let paper: Paper?
    @State private var all = false

    var body: some View {
        let added = origin.flatMap { store.library.aiMarks[$0] } ?? 0
        let size = UIFont.preferredFont(forTextStyle: .footnote).pointSize
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "highlighter").foregroundStyle(.secondary)
                Text("Marks for the Paper").font(.callout.weight(.semibold))
                Spacer(minLength: 6)
                Text("\(marks.count)").font(.caption).foregroundStyle(.tertiary)
            }
            HStack(spacing: 10) {
                ForEach(["claim", "term", "method", "result"], id: \.self) { type in
                    HStack(spacing: 4) {
                        Circle().fill(Self.color(type: type, kind: "")).frame(width: 7, height: 7)
                        Text(type.capitalized)
                    }
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
            ForEach(Array((all ? marks : Array(marks.prefix(4))).enumerated()), id: \.offset) { _, mark in
                Button {
                    open(mark)
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5).fill(Self.color(type: mark.type, kind: mark.kind)).frame(width: 3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("p. \(mark.page)  " + (mark.kind == "region" ? mark.figure : "“\(mark.quote)”"))
                                .font(.footnote).lineLimit(2)
                            if !mark.body.isEmpty {
                                let (masked, spans) = MathText.masked(mark.body)
                                MathText.text(AnswerText.inline(masked), spans: spans, size: size)
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(paper == nil)
            }
            if marks.count > 4, !all {
                Button("Show All \(marks.count)") { all = true }.font(.footnote)
            }
            Text(added > 0 ? "On the paper · \(added)" : "Add them to the paper from this chat on a Mac.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(uiColor: .separator)))
    }

    /// The desktop's annotation colours for what a mark is: a term blue, a claim yellow, a result green, a method
    /// violet; a margin label the last ink.
    static func color(type: String, kind: String) -> Color {
        let hex = kind == "text" ? PenTool.colors[5]
            : ["term": PenTool.colors[0], "claim": PenTool.colors[1], "result": PenTool.colors[2],
               "method": PenTool.colors[4]][type] ?? PenTool.colors[1]
        return Color(uiColor: UIColor(hex: hex) ?? .systemGray)
    }

    private func open(_ mark: AnswerParts.Mark) {
        guard let paper else { return }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let words = (mark.kind == "region" ? mark.figure : mark.quote).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        if let url = URL(string: "owelk://document/\(paper.documentId)#page=\(mark.page)&q=\(words)") { openURL(url) }
    }
}

/// A note an answer proposes: a new one, or changes to one of the reader's notes; nothing is written until the
/// reader creates or applies it (as the desktop's note card).
private struct ProposedNote: View {
    @EnvironmentObject private var store: LibraryStore
    let note: AnswerParts.Note
    let chat: String?
    let paper: Paper?
    @State private var done: String?

    var body: some View {
        let existing = note.id.isEmpty ? nil : store.library.notes.first { $0.id == note.id }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "note.text").foregroundStyle(.secondary)
                Text(existing.map { $0.title + (note.title.isEmpty || note.title == $0.title ? "" : " → " + note.title) }
                     ?? (note.title.isEmpty ? "New Note" : note.title))
                    .font(.callout.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 6)
                Text(existing == nil ? "New" : "Changes").font(.caption).foregroundStyle(.tertiary)
            }
            Text(note.body.replacingOccurrences(of: #"[#*_`>]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\n{2,}"#, with: "\n", options: .regularExpression))
                .font(.footnote).foregroundStyle(.secondary).lineLimit(4)
            if let done {
                Text(done).font(.footnote).foregroundStyle(.secondary)
            } else {
                Button(existing == nil ? "Create Note" : "Apply to Note") { apply(existing) }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(uiColor: .separator)))
    }

    /// Changes the note, or makes a new one linked to the chat and its paper (as the desktop's `applyNote`).
    private func apply(_ existing: Note?) {
        if let existing {
            store.saveNote(existing.id, title: note.title.isEmpty ? existing.title : note.title, body: note.body)
            done = "Applied"
            return
        }
        var lines = [note.body, "", "---"]
        let title = { (text: String) in text.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")") }
        if let chat, let thread = store.library.threads.first(where: { $0.id == chat }) {
            lines.append("- [\(title(thread.title.isEmpty ? "Chat" : thread.title))](owelk://ai/\(chat))")
        }
        if let paper { lines.append("- [\(title(paper.title))](owelk://document/\(paper.documentId))") }
        let name = note.title.isEmpty ? (paper?.title ?? "AI") : note.title
        Task { if await store.createNote(title: name, body: lines.joined(separator: "\n") + "\n") != nil { done = "Created" } }
    }
}

/// An answer's Markdown, line by line: headings bold, lists with their bullets or numbers, quotes, code, rules, inline
/// styles and links (page citations among them) as Markdown has them, and LaTeX math drawn (`MathText`), set apart or
/// in the line.
struct AnswerText: View {
    let text: String
    /// The column's width: a formula in the line wider than it gets a line of its own.
    @State private var width: CGFloat = 0

    var body: some View {
        // Formulas are taken out before the lines and the Markdown are read, and drawn back in.
        let (masked, spans) = MathText.masked(text)
        let size = UIFont.preferredFont(forTextStyle: .body).pointSize
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(AnswerBlock.blocks(masked).enumerated()), id: \.offset) { _, block in
                switch block {
                case let .line(line): Self.view(for: line, spans: spans, size: size, width: width)
                case let .table(table): AnswerTableView(table: table, spans: spans, width: width)
                case let .code(code): Self.code(MathText.unmasked(code, spans: spans))
                case let .quote(lines):
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Self.view(for: line, spans: spans, size: size, width: width - 14)
                        }
                    }
                    .foregroundStyle(.secondary)
                    .padding(.leading, 14)
                    .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 1.5).fill(.tertiary).frame(width: 3) }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    static func lines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").reduce(into: [String]()) { lines, line in
            // Blank lines between paragraphs only (not runs of them).
            if line.trimmingCharacters(in: .whitespaces).isEmpty, lines.last?.isEmpty ?? true { return }
            lines.append(line.trimmingCharacters(in: .whitespaces).isEmpty ? "" : line)
        }
    }

    @MainActor @ViewBuilder
    private static func view(for line: String, spans: [MathText.Span], size: CGFloat, width: CGFloat) -> some View {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            Color.clear.frame(height: 2)
        } else if trimmed.count == 1, let number = trimmed.first.flatMap(MathText.placeholder), number < spans.count,
                  spans[number].display {
            MathText.block(spans[number], size: size)
        } else if trimmed.hasPrefix("#") {
            MathText.text(inline(trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)), spans: spans,
                          size: size)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        } else if isRule(trimmed) {
            Divider().padding(.vertical, 4)
        } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("•")
                paragraph(String(trimmed.dropFirst(2)), spans: spans, size: size, width: width - 14)
            }
            .padding(.leading, indent(line))
        } else if let (number, item) = numbered(trimmed) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(number).monospacedDigit()
                paragraph(item, spans: spans, size: size, width: width - 24)
            }
            .padding(.leading, indent(line))
        } else {
            paragraph(trimmed, spans: spans, size: size, width: width)
        }
    }

    /// A list item's indent, by the spaces before it.
    private static func indent(_ line: String) -> CGFloat { CGFloat(line.prefix { $0 == " " }.count / 2) * 12 }

    /// A numbered list item (`1.` or `1)`): its number as written, and its text.
    static func numbered(_ line: String) -> (number: String, text: String)? {
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        let rest = line.dropFirst(digits.count)
        guard (1...9).contains(digits.count), let mark = rest.first, mark == "." || mark == ")",
              rest.dropFirst().first == " " else { return nil }
        return (String(digits) + String(mark), rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
    }

    /// A rule across the column: three or more of `-`, `*` or `_`, spaces between allowed.
    static func isRule(_ line: String) -> Bool {
        guard let mark = line.first, "-*_".contains(mark) else { return false }
        return line.allSatisfy { $0 == mark || $0 == " " } && line.filter { $0 == mark }.count >= 3
    }

    /// Code as written, in a fixed-width face on a panel, scrolled sideways when a line is wider than the column.
    @MainActor
    private static func code(_ text: String) -> some View {
        let code = Text(text)
            .font(.system(.callout, design: .monospaced))
            .fixedSize()
            .padding(.horizontal, 12).padding(.vertical, 10)
        return ViewThatFits(in: .horizontal) {
            code.frame(maxWidth: .infinity, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) { code }
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Text with its formulas, those too wide for the column on lines of their own.
    @MainActor @ViewBuilder
    private static func paragraph(_ text: String, spans: [MathText.Span], size: CGFloat, width: CGFloat) -> some View {
        let pieces = MathText.pieces(text, spans: spans, size: size, width: width)
        if pieces.count <= 1, case .text = pieces.first ?? .text("") {
            MathText.text(inline(text), spans: spans, size: size).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                    switch piece {
                    case let .text(words):
                        MathText.text(inline(words.trimmingCharacters(in: .whitespaces)), spans: spans, size: size)
                            .fixedSize(horizontal: false, vertical: true)
                    case let .formula(number):
                        MathText.block(spans[number], size: size)
                    }
                }
            }
        }
    }

    static func inline(_ text: String) -> AttributedString {
        let linked = AiPrompt.linkingPages(text)
        var attributed = (try? AttributedString(markdown: linked,
                                                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        boldLeftovers(&attributed)
        return attributed
    }

    /// `**…**` the Markdown reader left as written. CommonMark does not close it after punctuation when a letter
    /// follows (`**VGGT (…)**는`, as Korean particles do), but the answer meant it bold.
    static func boldLeftovers(_ text: inout AttributedString) {
        while true {
            let string = String(text.characters)
            guard let open = string.range(of: "**"),
                  let close = string.range(of: "**", range: open.upperBound..<string.endIndex),
                  close.lowerBound > open.upperBound else { return }
            func index(_ position: String.Index) -> AttributedString.Index {
                text.characters.index(text.startIndex, offsetBy: string.distance(from: string.startIndex, to: position))
            }
            let opening = index(open.lowerBound)..<index(open.upperBound)
            let closing = index(close.lowerBound)..<index(close.upperBound)
            // Asterisks in code are code.
            guard !text[opening].runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }),
                  !text[closing].runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true })
            else { return }
            for run in text[opening.upperBound..<closing.lowerBound].runs {
                text[run.range].inlinePresentationIntent = (run.inlinePresentationIntent ?? []).union(.stronglyEmphasized)
            }
            text.removeSubrange(closing)
            text.removeSubrange(opening)
        }
    }
}

/// Papers from the Library to read with this one: searched by title or author, chosen with a tap.
private struct PaperChooser: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let except: Paper
    let choose: (Paper) -> Void
    @State private var query = ""
    @State private var chosen: Set<String> = []

    var body: some View {
        let words = query.split(separator: " ").map(String.init)
        let papers = store.library.papers.filter { paper in
            paper.id != except.id && paper.hasFile
                && words.allSatisfy { paper.title.localizedStandardContains($0) || paper.authors.localizedStandardContains($0) }
        }.sorted { ($0.openedAt, $0.addedAt) > ($1.openedAt, $1.addedAt) }
        NavigationStack {
            List(papers) { paper in
                Button {
                    if chosen.contains(paper.id) { chosen.remove(paper.id) } else { chosen.insert(paper.id) }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(paper.title).lineLimit(2)
                            if !paper.authors.isEmpty {
                                Text(paper.authors).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 8)
                        if chosen.contains(paper.id) { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .searchable(text: $query, prompt: "Search Papers")
            .navigationTitle("Read With This Paper")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        for paper in papers where chosen.contains(paper.id) { choose(paper) }
                        dismiss()
                    }
                    .disabled(chosen.isEmpty)
                }
            }
        }
        .tint(.primary)
    }
}
