import SwiftUI
import UniformTypeIdentifiers

/// Which papers the list shows.
enum Shelf: Hashable {
    case all, favorites, reading, annotated, notes, chats
    case collection(String)
    case tag(String)
}

/// The shelves under All Papers in the library's left column, in the order and with the visibility the reader set
/// in Settings › Sidebar.
enum SidebarItem: String, CaseIterable, Identifiable {
    case favorites, reading, annotated, notes, chats

    var id: String { rawValue }

    var shelf: Shelf {
        switch self {
        case .favorites: .favorites
        case .reading: .reading
        case .annotated: .annotated
        case .notes: .notes
        case .chats: .chats
        }
    }

    var name: String {
        switch self {
        case .favorites: "Favorites"
        case .reading: "Reading"
        case .annotated: "Annotated"
        case .notes: "Notes"
        case .chats: "Chats"
        }
    }

    var icon: String {
        switch self {
        case .favorites: "star"
        case .reading: "book"
        case .annotated: "highlighter"
        case .notes: "note.text"
        case .chats: "bubble.left.and.bubble.right"
        }
    }

    /// Kept as `@AppStorage` text: the order, then the hidden ones.
    static let orderKey = "sidebar.order"
    static let hiddenKey = "sidebar.hidden"

    /// The order kept (names), with any shelf it doesn't name after it in the usual order.
    static func order(_ kept: String) -> [SidebarItem] {
        let named = kept.split(separator: ",").compactMap { SidebarItem(rawValue: String($0)) }
        var seen = Set<SidebarItem>()
        let ordered = named.filter { seen.insert($0).inserted }
        return ordered + allCases.filter { !seen.contains($0) }
    }

    static func hidden(_ kept: String) -> Set<SidebarItem> {
        Set(kept.split(separator: ",").compactMap { SidebarItem(rawValue: String($0)) })
    }

    static func keep(_ items: [SidebarItem]) -> String { items.map(\.rawValue).joined(separator: ",") }
}

/// A paper being read, as it was opened: from the list, from a chat (shown beside it), or from a link (at its place).
private struct Opening: Identifiable {
    let id = UUID()
    let paper: Paper
    var chat: String?
    var link: PaperLink?
}

enum PaperOrder: String, CaseIterable, Identifiable {
    case lastOpened = "Last Opened", title = "Title", added = "Date Added"
    var id: String { rawValue }
}

struct LibraryView: View {
    @EnvironmentObject private var store: LibraryStore
    @Binding var choosingFolder: Bool
    @State private var shelf: Shelf? = .all
    @State private var query = ""
    @State private var order = PaperOrder.lastOpened
    /// A paper to open (from the list, the notice, the web search).
    @State private var opened: Paper?
    /// The paper being read, as it was opened.
    @State private var opening: Opening?
    @State private var addingFiles = false
    @State private var searching = false
    /// A paper to open once the web search has closed.
    @State private var openAfterSearch: Paper?
    @State private var dropping = false

    var body: some View {
        NavigationSplitView {
            Sidebar(shelf: $shelf, choosingFolder: $choosingFolder)
        } detail: {
            Group {
                if shelf == .notes {
                    NotesScreen()
                } else if shelf == .chats {
                    ChatsScreen { paper, chat, link in opening = Opening(paper: paper, chat: chat, link: link) }
                } else {
                    papersPane
                }
            }
            // A note's or an answer's link to a paper opens it at the place.
            .modifier(PaperLinks(reading: nil) { _ in } open: { paper, link in
                opening = Opening(paper: paper, link: link)
            })
        }
        .onChange(of: opened) { _, paper in
            guard let paper else { return }
            opening = Opening(paper: paper)
            opened = nil
        }
        .fullScreenCover(isPresented: $searching, onDismiss: {
            if let paper = openAfterSearch {
                openAfterSearch = nil
                opened = paper
            }
        }) {
            let (collection, tag) = destination
            WebSearchScreen(collection: collection, tag: tag, openAfter: $openAfterSearch).environmentObject(store)
        }
        // A link in the paper to another paper opens that one in its place.
        .fullScreenCover(item: $opening) { opening in
            ReaderScreen(paper: opening.paper, chat: opening.chat, link: opening.link) { paper, link in
                self.opening = Opening(paper: paper, link: link)
            }
            .environmentObject(store)
        }
    }

    private var papersPane: some View {
            PaperList(papers: papers, empty: emptyText, opened: $opened)
                .navigationTitle(title)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Titles")
                .refreshable { await store.refresh() }
                .onDrop(of: [.pdf], isTargeted: $dropping) { providers in
                    let (collection, tag) = destination
                    Task { await store.add(await Self.incoming(providers), collection: collection, tag: tag) }
                    return true
                }
                .overlay {
                    if dropping {
                        RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.accent, lineWidth: 2).padding(8)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottom) { NoticeBar { opened = $0 } }
                .fileImporter(isPresented: $addingFiles, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
                    let (collection, tag) = destination
                    switch result {
                    case let .success(urls): Task { await store.addFiles(urls, collection: collection, tag: tag) }
                    case let .failure(error): store.notice = .init(text: error.localizedDescription, failed: true)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                addingFiles = true
                            } label: {
                                Label("Add PDFs from Files…", systemImage: "folder")
                            }
                            Button {
                                searching = true
                            } label: {
                                Label("Search the Web…", systemImage: "globe")
                            }
                        } label: {
                            Label("Add", systemImage: "plus")
                        }
                        .tint(.primary)
                        .disabled(!store.hasFolder)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Picker("Sort By", selection: $order) {
                                ForEach(PaperOrder.allCases) { Text($0.rawValue).tag($0) }
                            }
                        } label: {
                            Label("Sort", systemImage: "arrow.up.arrow.down")
                        }
                        .tint(.primary)
                    }
                }
    }

    private var title: String {
        switch shelf ?? .all {
        case .all: "All Papers"
        case .favorites: "Favorites"
        case .reading: "Reading"
        case .annotated: "Annotated"
        case .notes: "Notes"
        case .chats: "Chats"
        case let .collection(id): store.library.collections.first { $0.id == id }?.name ?? "Collection"
        case let .tag(name): name
        }
    }

    /// The collection or tag (IDs) a paper added now goes into: the one shown.
    private var destination: (collection: String?, tag: String?) {
        switch shelf ?? .all {
        case let .collection(id): (id, nil)
        case let .tag(name): (nil, store.library.tags.first { $0.name == name }?.id)
        default: (nil, nil)
        }
    }

    /// The PDFs dropped on the list. A dropped file's copy lasts only while it is being read, so it is read there.
    private static func incoming(_ providers: [NSItemProvider]) async -> [LibraryStore.Incoming] {
        var items: [LibraryStore.Incoming] = []
        for provider in providers {
            let name = provider.suggestedName ?? "Paper"
            var data = await withCheckedContinuation { (done: CheckedContinuation<Data?, Never>) in
                _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.pdf.identifier) { url, _ in
                    done.resume(returning: url.flatMap { try? Data(contentsOf: $0) })
                }
            }
            if data == nil { // Some apps offer the bytes only.
                data = await withCheckedContinuation { (done: CheckedContinuation<Data?, Never>) in
                    _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.pdf.identifier) { data, _ in
                        done.resume(returning: data)
                    }
                }
            }
            items.append(LibraryStore.Incoming(name: name, data: data))
        }
        return items
    }

    private var emptyText: String {
        if !query.isEmpty { return "No papers match “\(query)”." }
        if store.library.papers.isEmpty {
            return store.syncing ? "Reading the sync folder…" : "No papers yet. Add PDFs with + or drop them here."
        }
        switch shelf ?? .all {
        case .favorites: return "Papers you favorite (swipe right on one, or hold it) appear here."
        case .reading: return "Papers you are reading appear here."
        case .annotated: return "Papers with highlights, comments or pen marks appear here."
        default: return "No papers here."
        }
    }

    private var papers: [Paper] {
        var list = store.library.papers
        switch shelf ?? .all {
        case .all: break
        case .favorites: list = list.filter(\.favorite)
        case .reading: list = list.filter { $0.readingState == "reading" }
        case .annotated: list = list.filter(\.annotated)
        case .notes, .chats: break
        case let .collection(id): list = list.filter { $0.collections.contains(id) }
        case let .tag(name): list = list.filter { $0.tags.contains(name) }
        }
        let words = query.split(separator: " ").map(String.init)
        if !words.isEmpty {
            list = list.filter { paper in
                words.allSatisfy { paper.title.localizedStandardContains($0) || paper.authors.localizedStandardContains($0) }
            }
        }
        switch order {
        case .lastOpened:
            return list.sorted { ($0.openedAt, $0.addedAt, $0.id) > ($1.openedAt, $1.addedAt, $1.id) }
        case .title:
            return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .added:
            return list.sorted { ($0.addedAt, $0.id) > ($1.addedAt, $1.id) }
        }
    }
}

private struct Sidebar: View {
    @EnvironmentObject private var store: LibraryStore
    @Binding var shelf: Shelf?
    @Binding var choosingFolder: Bool
    @State private var showsSettings = false
    /// Change Folder was chosen in Settings: Files opens once Settings has closed.
    @State private var changesFolder = false

    @AppStorage(SidebarItem.orderKey) private var order = ""
    @AppStorage(SidebarItem.hiddenKey) private var hidden = ""
    @AppStorage("sidebar.collections.open") private var collectionsOpen = true
    @AppStorage("sidebar.tags.open") private var tagsOpen = true

    var body: some View {
        List(selection: $shelf) {
            Section {
                Label("All Papers", systemImage: "books.vertical").tag(Shelf.all)
                let off = SidebarItem.hidden(hidden)
                ForEach(SidebarItem.order(order).filter { !off.contains($0) }) { item in
                    Label(item.name, systemImage: item.icon).tag(item.shelf)
                }
            }
            // Folded and unfolded from their headings; kept as they were left.
            if !store.library.collections.isEmpty {
                Section("Collections", isExpanded: $collectionsOpen) {
                    ForEach(store.library.collections) { collection in
                        Label(collection.name, systemImage: "folder")
                            .padding(.leading, CGFloat(collection.depth) * 16)
                            .tag(Shelf.collection(collection.id))
                    }
                }
            }
            if !store.library.tags.isEmpty {
                Section("Tags", isExpanded: $tagsOpen) {
                    ForEach(store.library.tags) { tag in
                        Label(tag.name, systemImage: "tag").tag(Shelf.tag(tag.name))
                    }
                }
            }
        }
        .navigationTitle("Owelk")
        // A shelf hidden in Settings while it is shown gives way to All Papers.
        .onChange(of: hidden) { _, kept in
            if SidebarItem.hidden(kept).contains(where: { $0.shelf == shelf }) { shelf = .all }
        }
        // Sync is set up once, so it lives in Settings; the foot of the list speaks only while syncing or when a sync
        // failed.
        .safeAreaInset(edge: .bottom) {
            if store.syncing || store.failed {
                HStack(spacing: 6) {
                    if store.syncing { ProgressView().controlSize(.mini) }
                    Text(store.failed ? store.status : "Syncing…")
                        .foregroundStyle(store.failed ? Color.red : Color.secondary)
                        .lineLimit(3)
                }
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.bar)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    showsSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .tint(.primary)
            }
        }
        .sheet(isPresented: $showsSettings, onDismiss: {
            if changesFolder {
                changesFolder = false
                choosingFolder = true
            }
        }) {
            SettingsSheet {
                changesFolder = true
                showsSettings = false
            }
        }
    }
}

/// Settings, a page for each part of the app: the left column's shelves, syncing with the computers, and the AI.
private struct SettingsSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let changeFolder: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        SidebarSettings()
                    } label: {
                        SettingsRow("Sidebar", icon: "sidebar.left", value: "")
                    }
                    NavigationLink {
                        SyncSettings(changeFolder: changeFolder)
                    } label: {
                        SettingsRow("Sync", icon: "arrow.triangle.2.circlepath", value: store.folderName ?? "None")
                    }
                    NavigationLink {
                        AiSettingsPage()
                    } label: {
                        SettingsRow("AI", icon: "sparkles", value: AiSettings.service.name)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(Theme.accent)
    }
}

private struct SettingsRow: View {
    let title: String
    let icon: String
    let value: String

    init(_ title: String, icon: String, value: String) {
        self.title = title
        self.icon = icon
        self.value = value
    }

    var body: some View {
        LabeledContent {
            Text(value).lineLimit(1)
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: icon).foregroundStyle(.secondary)
            }
        }
    }
}

/// The shelves under All Papers: dragged into order, each shown or hidden.
private struct SidebarSettings: View {
    @AppStorage(SidebarItem.orderKey) private var order = ""
    @AppStorage(SidebarItem.hiddenKey) private var hidden = ""

    var body: some View {
        List {
            Section {
                ForEach(SidebarItem.order(order)) { item in
                    Toggle(isOn: shown(item)) {
                        Label {
                            Text(item.name)
                        } icon: {
                            Image(systemName: item.icon).foregroundStyle(.secondary)
                        }
                    }
                }
                .onMove { from, to in
                    var items = SidebarItem.order(order)
                    items.move(fromOffsets: from, toOffset: to)
                    order = SidebarItem.keep(items)
                }
            } footer: {
                Text("Drag to change the order; switch off what you don't use. All Papers stays at the top, and "
                     + "Collections and Tags follow.")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Sidebar")
    }

    private func shown(_ item: SidebarItem) -> Binding<Bool> {
        Binding {
            !SidebarItem.hidden(hidden).contains(item)
        } set: { shown in
            var off = SidebarItem.hidden(hidden)
            if shown { off.remove(item) } else { off.insert(item) }
            hidden = SidebarItem.keep(SidebarItem.allCases.filter(off.contains))
        }
    }
}

/// Syncing with the computers: the folder Synctrain keeps, how the last sync went, Sync Now and Change Folder.
private struct SyncSettings: View {
    @EnvironmentObject private var store: LibraryStore
    let changeFolder: () -> Void

    var body: some View {
        Form {
            Section {
                LabeledContent("Folder", value: store.folderName ?? "None")
                Button("Change Folder…", action: changeFolder)
            } footer: {
                Text("The Owelk folder Synctrain keeps in step with your computers.")
            }
            Section {
                LabeledContent("Last Sync") {
                    HStack(spacing: 6) {
                        if store.syncing { ProgressView().controlSize(.mini) }
                        Text(store.syncing ? "Syncing…" : store.status)
                            .foregroundStyle(store.failed ? Color.red : Color.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Button("Sync Now") { Task { await store.refresh() } }
                    .disabled(store.syncing)
            }
        }
        .navigationTitle("Sync")
    }
}

/// A paper's tags or collections being chosen.
private enum Filing: Identifiable {
    case tags(Paper), collections(Paper)

    var id: String {
        switch self {
        case let .tags(paper): "tags " + paper.id
        case let .collections(paper): "collections " + paper.id
        }
    }

    var paper: Paper {
        switch self {
        case let .tags(paper), let .collections(paper): paper
        }
    }
}

private struct PaperList: View {
    @EnvironmentObject private var store: LibraryStore
    let papers: [Paper]
    let empty: String
    @Binding var opened: Paper?
    @State private var filing: Filing?

    var body: some View {
        List(papers) { paper in
            Button {
                opened = paper
            } label: {
                PaperRow(paper: paper)
            }
            .disabled(!paper.hasFile)
            .swipeActions(edge: .leading) {
                Button {
                    store.setFavorite(!paper.favorite, of: paper)
                } label: {
                    Label(paper.favorite ? "Remove from Favorites" : "Add to Favorites",
                          systemImage: paper.favorite ? "star.slash" : "star")
                }
                .tint(Theme.accent)
            }
            .contextMenu {
                Button {
                    store.setFavorite(!paper.favorite, of: paper)
                } label: {
                    Label(paper.favorite ? "Remove from Favorites" : "Add to Favorites",
                          systemImage: paper.favorite ? "star.slash" : "star")
                }
                Picker(selection: Binding(get: { paper.readingState.isEmpty ? "unread" : paper.readingState },
                                          set: { store.setReadingState($0, of: paper) })) {
                    Text("Unread").tag("unread")
                    Text("Reading").tag("reading")
                    Text("Read").tag("read")
                } label: {
                    Label("Reading State", systemImage: "book")
                }
                .pickerStyle(.menu)
                Button {
                    filing = .tags(paper)
                } label: {
                    Label("Tags…", systemImage: "tag")
                }
                Button {
                    filing = .collections(paper)
                } label: {
                    Label("Collections…", systemImage: "folder")
                }
            }
        }
        .sheet(item: $filing) { FilingSheet(filing: $0) }
        .listStyle(.plain)
        .overlay {
            if papers.isEmpty {
                Text(empty).foregroundStyle(.secondary).padding()
            }
        }
    }
}

private struct PaperRow: View {
    let paper: Paper

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(paper.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(paper.hasFile ? .primary : .secondary)
                    .lineLimit(2)
                if paper.favorite {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Favorite")
                }
            }
            let details = [paper.authors, paper.year].filter { !$0.isEmpty }.joined(separator: " · ")
            if !details.isEmpty {
                Text(details).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 8) {
                Text(paper.readingLabel)
                if !paper.tags.isEmpty { Text(paper.tags.map { "#" + $0 }.joined(separator: " ")).lineLimit(1) }
                if !paper.hasFile { Text("Waiting for the PDF") }
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// The AI: the service and its API key (kept in this iPad's Keychain), the model, and how answers are written.
private struct AiSettingsPage: View {
    @ObservedObject private var catalog = AiModels.shared
    @State private var service = AiSettings.service
    @State private var key = AiSettings.key(for: AiSettings.service)
    @State private var model = AiSettings.model(for: AiSettings.service)
    @State private var language = AiSettings.language
    @State private var level = AiSettings.level
    @State private var guideMode = AiSettings.guideMode

    var body: some View {
        Form {
            Section {
                Picker("Service", selection: $service) {
                    ForEach(AiService.allCases) { Text($0.name).tag($0) }
                }
                if service == .apple {
                    LabeledContent("On This iPad") {
                        Text(AppleModel.state.text).multilineTextAlignment(.trailing)
                    }
                } else {
                    SecureField("API Key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { AiSettings.setKey(key, for: service) }
                }
                if service != .apple {
                    // The company's own list (OpenAI's asked with the key); the model in use stays listed.
                    let models = catalog.models(for: service)
                    Picker("Model", selection: $model) {
                        ForEach(models) { Text($0.name).tag($0.id) }
                        if !models.contains(where: { $0.id == model }) { Text(model).tag(model) }
                    }
                    if catalog.loading.contains(service) {
                        LabeledContent("Models") { ProgressView() }
                    } else if let failure = catalog.failures[service] {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Service")
            } footer: {
                if service == .apple {
                    Text("Apple Intelligence answers on this iPad, free and with nothing sent. It reads a few pages at a "
                         + "time: the passage you select, the page you are reading with the paper's start, or for a "
                         + "summary the first pages and the conclusion. Its answers are shorter and simpler than "
                         + "Claude's or GPT's.")
                } else {
                    Text("When you ask, the paper's text and your question go to this service with your key. The key "
                         + "stays on this iPad. Past chats can be read without a key.")
                }
            }
            Section("Answers") {
                Picker("Answer Language", selection: $language) {
                    ForEach(AiSettings.languages, id: \.id) { Text($0.name).tag($0.id) }
                }
                Picker("Explanations", selection: $level) {
                    Text("Easy").tag("easy")
                    Text("Brief").tag("brief")
                }
                Picker("Reading Guide", selection: $guideMode) {
                    Text("Detailed").tag("detailed")
                    Text("Concise").tag("concise")
                }
            }
        }
        .navigationTitle("AI")
        .onChange(of: service) { old, new in
            if old.needsKey { AiSettings.setKey(key, for: old) }
            AiSettings.setModel(model, for: old)
            AiSettings.service = new
            key = AiSettings.key(for: new)
            model = AiSettings.model(for: new)
        }
        .onChange(of: key) { _, key in AiSettings.setKey(key, for: service) }
        .onChange(of: model) { _, model in AiSettings.setModel(model, for: service) }
        .onChange(of: language) { _, language in AiSettings.language = language }
        .onChange(of: level) { _, level in AiSettings.level = level }
        .onChange(of: guideMode) { _, mode in AiSettings.guideMode = mode }
        .onDisappear { if service.needsKey { AiSettings.setKey(key, for: service) } }
        .task(id: service.rawValue + key) {
            // The list once the key is in (a key being typed is not tried with each letter).
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await catalog.load(service)
        }
    }
}

/// A paper's tags or collections: a tap puts it in or takes it out, and a new one can be made with it in.
private struct FilingSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let filing: Filing
    @State private var name = ""

    private var tags: Bool { if case .tags = filing { true } else { false } }
    /// The paper as it is now (it changes while the sheet is open).
    private var paper: Paper { store.library.papers.first { $0.id == filing.paper.id } ?? filing.paper }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if tags {
                        ForEach(store.library.tags.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { tag in
                            row(tag.name, depth: 0, in: paper.tags.contains(tag.name)) {
                                store.setTag(tag.id, !paper.tags.contains(tag.name), of: paper)
                            }
                        }
                    } else {
                        ForEach(store.library.collections) { collection in
                            row(collection.name, depth: collection.depth, in: paper.collections.contains(collection.id)) {
                                store.setCollection(collection.id, !paper.collections.contains(collection.id), of: paper)
                            }
                        }
                    }
                }
                Section {
                    HStack {
                        TextField(tags ? "New Tag" : "New Collection", text: $name)
                            .onSubmit(add)
                        Button("Add", action: add)
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle(tags ? "Tags" : "Collections")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(Theme.accent)
    }

    private func row(_ title: String, depth: Int, in member: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack {
                Text(title).padding(.leading, CGFloat(depth) * 16)
                Spacer()
                if member { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityAddTraits(member ? .isSelected : [])
    }

    private func add() {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if tags { store.tag(paper, named: name) } else { store.collect(paper, inNew: name) }
        self.name = ""
    }
}

/// What adding papers came to, for a few seconds at the foot of the list; the paper can be opened from it.
struct NoticeBar: View {
    @EnvironmentObject private var store: LibraryStore
    let open: (Paper) -> Void

    var body: some View {
        if let notice = store.notice {
            HStack(spacing: 12) {
                Text(notice.text)
                    .foregroundStyle(notice.failed ? Color.red : Color.primary)
                    .lineLimit(3)
                if let paper = notice.paper, paper.hasFile {
                    Button("Open") {
                        store.notice = nil
                        open(paper)
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                }
                Button {
                    store.notice = nil
                } label: {
                    Image(systemName: "xmark").imageScale(.small)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close")
            }
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .padding(16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: notice.id) {
                try? await Task.sleep(for: .seconds(6))
                if store.notice?.id == notice.id { withAnimation { store.notice = nil } }
            }
        }
    }
}
