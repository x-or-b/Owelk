import Owelk.Ui
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import "AiNames.js" as AiNames
import "WorkspaceTree.js" as Tree

// The AI conversation behind the AI panel. Lives outside the dock so switching panels or docks
// never drops a streaming answer. Every turn is kept as a thread; follow-ups send earlier turns along.
Item {
    id: root
    objectName: "aiController"
    visible: false
    readonly property var ai: researchStore.ai
    property var reader: null
    // The tabs (DocumentWorkspace): PDFs open in them come first when attaching papers.
    property var workspace: null
    function openTabPapers() {
        if (!workspace || !workspace.tree) return []
        const seen = {}, list = []
        Tree.leaves(workspace.tree).forEach(function(group) {
            group.tabs.forEach(function(tab) {
                if (tab.kind || !tab.source || seen[tab.source]) return
                seen[tab.source] = true
                list.push(tab.source)
            })
        })
        return list
    }
    property string threadId: ""
    property var thread: ({})
    readonly property var messages: thread.messages || []
    // What the next request carries (source, scope, page, selection, quote, action).
    property var spec: ({})
    // The page last translated on its own, so the panel can offer the next one (-1: none).
    property int translatePage: -1
    readonly property bool canTranslateNext: translatePage >= 0 && !streaming && !!reader && reader.pdfReady
                                             && translatePage + 1 < reader.pageCount && !!spec.source
    function translateNext() {
        if (!canTranslateNext) return false
        const page = translatePage + 1
        spec = {action: "translate", scope: "page", page: page, source: spec.source, fresh: true, label: "Translate page " + (page + 1)}
        return send("")
    }
    property int request: -1
    property string pendingQuestion: ""
    property string answer: ""
    property string error: ""
    property string usedModel: ""
    property bool truncated: false
    property bool streaming: false
    // The reasoning summary of the answer being prepared, and the seconds before the answer began.
    property string thinkingText: ""
    // What a long preparation is doing ("Reading each paper in full · 2 of 5 done"), shown while it thinks.
    property string progressText: ""
    property int thinkingSeconds: 0
    property double askedAt: 0
    property bool showThinking: researchStore.setting("ai.showThinking", "1") === "1"
    // Settings → AI may change these too.
    Connections { target: researchStore; function onSettingsChanged() { root.showThinking = researchStore.setting("ai.showThinking", "1") === "1"; root.loadSelection() } }
    // One line for "Thinking · …": the latest heading of the summary, else its latest sentence.
    function thinkingHeadline(text) {
        const headings = text.match(/\*\*([^*\n]+)\*\*/g) || []
        let line = headings.length ? headings[headings.length - 1] : ""
        if (!line.length) {
            const paragraphs = text.split(/\n+/).map(function(p) { return p.trim() }).filter(function(p) { return p.length })
            const last = paragraphs.length ? paragraphs[paragraphs.length - 1] : ""
            const sentences = last.split(/[.!?]\s+/).filter(function(p) { return p.trim().length > 12 })
            line = sentences.length ? sentences[sentences.length - 1] : last
        }
        line = line.replace(/[*_`#>]/g, "").replace(/\s+/g, " ").trim()
        return line.length > 120 ? line.slice(0, 119) + "…" : line
    }
    // provider id → [{id, name}] as the providers report them.
    property var models: ({})
    // Whether a conversation is open (a saved chat or a new one); otherwise the AI panel waits empty and
    // the first question starts one about the paper in the reader.
    property bool conversationOpen: false
    signal focusRequested()
    // An answer came in: the thread, its title and the answer's opening words (plain text).
    signal answered(string threadId, string title, string preview)
    readonly property var providerInfo: ai.providers.find(function(p) { return p.id === root.provider }) || ({})
    // The model choice for the next turn: provider and model are the service's; effort and fast
    // mode are remembered per provider and offered only where the model supports them.
    // A saved chat opened again goes on with its own model, which leaves the one chosen in Settings (and the other
    // chats') alone; a new chat starts with the chosen one.
    property string chatProvider: ""
    property string chatModel: ""
    readonly property string provider: chatProvider || ai.provider
    readonly property string model: chatModel || (ai.providers, ai.model(provider))
    readonly property var modelInfo: (models[root.provider] || []).find(function(m) { return m.id === root.model }) || ({})
    readonly property string modelLabel: modelInfo.name || model || (root.provider === "codex" ? qsTr("Default model") : qsTr("Choose a model"))
    readonly property var efforts: modelInfo.efforts || []
    property string effort: ""
    property bool fast: false
    readonly property string effectiveEffort: efforts.indexOf(effort) >= 0 ? effort : (modelInfo.defaultEffort || (efforts.length ? efforts[0] : ""))
    readonly property bool fastAvailable: !!modelInfo.fast
    readonly property bool effectiveFast: fast && fastAvailable
    // The provider's own web search for the questions asked, remembered for each provider: on at first with a
    // ChatGPT account (the plan's allowance), off with an API key (each search is billed); Ollama has none.
    property bool webSearch: false
    readonly property bool webSearchAvailable: !!providerInfo.webSearch
    readonly property bool searchesWeb: webSearch && webSearchAvailable
    // Images attached to the next question: [{url, name}].
    property var images: []
    // A region of the PDF dragged out from the AI panel: its picture joins the next question (nothing is
    // saved; the reader sends it back through begin({attach, region})).
    function captureRegion() {
        if (!reader || !reader.pdfReady) { error = qsTr("Open a PDF to choose a region."); return false }
        error = ""
        if (workspace) workspace.capturingFor = root
        reader.startCapture()
        return true
    }
    readonly property string selectionProvider: root.provider
    onSelectionProviderChanged: { loadSelection(); checkAccount() }
    Component.onCompleted: { loadSelection(); loadModels(); checkAccount() }
    // The ChatGPT sign-in lives with Codex and survives quitting; ask Codex again at start and on switching
    // to it, or the account would look signed out until Settings › AI is opened.
    function checkAccount() { if (root.provider === "codex" && !providerInfo.configured) ai.refreshCodexAccount() }
    // Once the account is known, its models come too.
    Connections { target: root.ai; function onProvidersChanged() { const p = root.provider; if ((p === "codex" || p === "chatgpt") && root.providerInfo.configured && !root.models[p]) root.ai.listModels(p) } }
    function loadSelection() {
        effort = researchStore.setting("ai.effort." + root.provider, "")
        fast = researchStore.setting("ai.fast." + root.provider, "") === "1"
        webSearch = researchStore.setting("ai.webSearch." + root.provider, providerInfo.kind === "account" ? "1" : "0") === "1"
    }
    function setEffort(value) { effort = value; researchStore.setSetting("ai.effort." + root.provider, value) }
    function setFast(on) { fast = on; researchStore.setSetting("ai.fast." + root.provider, on ? "1" : "") }
    function setWebSearch(on) { webSearch = on; researchStore.setSetting("ai.webSearch." + root.provider, on ? "1" : "0") }
    function effortName(value) { return AiNames.effortName(value) }
    function companyName(provider) {
        return ({claude: qsTr("Anthropic"), openai: qsTr("OpenAI"), chatgpt: qsTr("ChatGPT account"), codex: qsTr("ChatGPT account"), ollama: qsTr("Ollama (this computer)")})[provider] || provider
    }
    function attachImage(url, name, about) {
        const value = url.toString()
        if (!/\.(png|jpe?g|gif|webp|heic)$/i.test(value) || images.some(function(i) { return i.url === value })) return false
        if (images.length >= 6) { error = qsTr("Up to 6 images per question."); return false }
        images = images.concat([{url: value, name: name || decodeURIComponent(value.replace(/^.*\//, "")), about: about || ""}])
        return true
    }
    // A figure, table, algorithm, equation or marked region from the PDF: its image, named so the model
    // knows what it is ("Figure 3, page 5"), joins the open conversation, or a new one about that paper.
    function attachFigure(next) {
        const file = ai.saveRegionImage(next.source, next.page, next.region)
        if (!file.length) { error = qsTr("Could not read that part of the PDF."); return false }
        if (!conversationOpen) newThread(next.source)
        const label = next.label || "Figure", page = Number(next.page) + 1
        const elsewhere = spec.source && !researchStore.sameSource(spec.source, next.source)
        if (!attachImage(file, label + " · p. " + page,
                         label + ", page " + page + (elsewhere ? " of " + researchStore.displayName(next.source) : ""))) return false
        focusRequested()
        return true
    }
    // A picture from elsewhere (part of a web page), already saved: attached as it is.
    function attachPicture(next) {
        if (!conversationOpen) newThread("")
        if (!attachImage(next.image, next.name, next.about)) return false
        focusRequested()
        return true
    }
    // Words selected in the PDF, to ask about: with the open conversation, or a new one.
    function attachText(next) {
        // A mark an answer made (a reading guide) is asked about in that conversation, which has the guide, unless
        // it is gone or in the Trash.
        const origin = (next.origin || "").split("/")[0]
        if (origin.length && origin !== threadId) {
            const saved = researchStore.aiThread(origin)
            if (saved.id && !saved.trashed) openThread(origin)
        }
        if (!conversationOpen) newThread(next.source)
        const elsewhere = spec.source && !researchStore.sameSource(spec.source, next.source)
        const text = (elsewhere ? "(From " + researchStore.displayName(next.source) + ", page " + (Number(next.page) + 1) + ")\n" : "") + next.selection
        spec = Object.assign({}, spec, {selection: text})
        focusRequested()
        return true
    }
    // A paper's repository, to ask about: its files are read from GitHub only once a question is sent. It joins the
    // open conversation when that is about this paper alone, else a new one.
    function attachCode(next) {
        const here = conversationOpen && !streaming && !thread.trashed && spec.scope !== "library" && !searchesPapers(spec)
            && spec.source && spec.source.toString().length > 0 && researchStore.sameSource(spec.source, next.source)
        if (!here) newThread(next.source)
        const changed = Object.assign({}, spec, {repository: next.repository})
        // The paper goes along unless this conversation already has it.
        if (!messages.some(function(m) { return m.role === "user" && ((m.context || {}).attachments || []).indexOf("paper") >= 0 })) changed.scope = "paper"
        spec = changed
        focusRequested()
    }
    // A question suggested for what is attached, grey in the empty question box: Return sends it as it is, → puts it
    // in the box to be changed. Part of the question, so in the language of the answers rather than the interface's.
    readonly property string suggestion: spec.repository ? AiNames.explainCode(researchStore.setting("aiLanguage", "ko")) : ""
    function pasteImage() {
        const file = ai.saveClipboardImage()
        return file.length > 0 && attachImage(file)
    }
    readonly property var actions: ({translate: "Translate", ask: "Ask"})
    // What goes into the request, shown as chips before anything is sent.
    readonly property var attachments: {
        const list = []
        const s = spec
        // The paper chip is the paper itself: with no narrower scope (a page, a selection) its whole text
        // goes with the first question; later turns carry it in the conversation.
        if (s.source && s.source.toString().length) list.push({kind: "paper", label: qsTr("Paper · ") + researchStore.displayName(s.source)})
        if (s.selection && s.selection.length) {
            const flat = s.selection.replace(/\s+/g, " ").trim()
            list.push({kind: "selection", label: qsTr("Selection · ") + flat.slice(0, 60) + (flat.length > 60 ? "…" : ""), detail: s.selection})
        }
        if (s.quote && s.quote.length) {
            const flat = s.quote.replace(/\s+/g, " ").trim()
            list.push({kind: "quote", label: qsTr("Quote · ") + flat.slice(0, 60) + (flat.length > 60 ? "…" : ""), detail: s.quote})
        }
        if (s.repository) list.push({kind: "code", label: qsTr("Code · ") + s.repository.replace(/^https:\/\/github\.com\//, "")})
        if (s.scope === "page") list.push({kind: "page", label: qsTr("Page ") + (Number(s.page) + 1) + qsTr(" text")})
        ;(s.papers || []).forEach(function(url, index) { list.push({kind: "extra", index: index, label: qsTr("Paper · ") + researchStore.displayName(url)}) })
        // A collection or several papers: an overview of each paper, and passages for the question
        // (AiService::retrieveLibrary); the whole library: passages only.
        // Papers go whole while they fit what the model reads at once (AiService::ask); past that, and for the whole
        // library, each gets an overview and the passages that answer the question.
        if (s.scope === "library") list.push({kind: "library", label: s.collection ? qsTr("Collection · ") + s.collectionName + qsTr(" · each paper whole while they fit") : qsTr("Whole library · passages that answer the question")})
        else if (searchesPapers(s)) list.push({kind: "passages", fixed: true, label: qsTr("Several papers · too long to send whole: overview of each, plus matching passages")})
        ;(s.noteIds || []).forEach(function(id, index) { list.push({kind: "note", index: index, label: qsTr("Note · ") + (researchStore.note(id).title || qsTr("Untitled note"))}) })
        images.forEach(function(image, index) { list.push({kind: "image", index: index, label: image.name, url: image.url}) })
        return list
    }
    // A note to talk about (or have rewritten): its text goes with the next question.
    function attachNote(id) {
        ensureConversation()
        const next = Object.assign({}, spec), list = (next.noteIds || []).slice()
        if (list.indexOf(id) < 0 && list.length < 10) list.push(id)
        else if (list.length >= 10) error = qsTr("Up to 10 notes per question.")
        next.noteIds = list
        spec = next
        focusRequested()
    }
    // Notes chosen in the Library: a new chat about them (no paper unless one is added).
    function attachNotes(ids) {
        reset()
        threadId = ""; thread = ({}); spec = ({})
        conversationOpen = true
        ids.forEach(function(id) { attachNote(id) })
    }
    // Notes an answer proposes (<note_update id title>…</note_update>, <note_new title>…</note_new>) and marks for
    // its paper (<marks><mark page type quote>comment</mark>…</marks>): the answer's text without them, the notes,
    // the marks, its text with each note's Markdown and a list of the marks in place (to copy or save), and whether
    // one is still being written (while streaming).
    function noteBlocks(content) {
        const notes = [], marks = [], value = function(attrs, name) {
            const m = new RegExp("\\b" + name + '="([^"]*)"').exec(attrs)
            return m ? m[1].replace(/&quot;/g, '"').replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&") : ""
        }
        const pattern = /<note_(update|new)\b([^>]*)>([\s\S]*?)<\/note_\1>/g
        const marksPattern = /<marks>([\s\S]*?)<\/marks>/g
        // A model wrote these: at most 30, each on a page with words to find (AiMarks in the store checks again).
        const readMarks = function(inner) {
            const found = [], one = /<mark\b((?:[^>"]|"[^"]*")*)>([\s\S]*?)<\/mark>/g
            let m
            while ((m = one.exec(inner)) !== null && found.length < 30) {
                const page = parseInt(value(m[1], "page"), 10), quote = value(m[1], "quote").replace(/\s+/g, " ").trim()
                // highlight, comment and text sit on words (quote); region outlines a figure or table by its label.
                const kind = ["highlight", "comment", "text", "region"].indexOf(value(m[1], "kind")) >= 0 ? value(m[1], "kind") : "highlight"
                const figure = value(m[1], "figure").replace(/\s+/g, " ").trim().slice(0, 40)
                const body = m[2].replace(/<[^>]*>/g, "").replace(/\s+/g, " ").trim().slice(0, kind === "text" ? 120 : 2000)
                if (!(page >= 1 && page <= 10000) || (kind === "region" ? !figure.length : quote.length < 8) || (kind === "text" && !body.length)) continue
                const type = value(m[1], "type")
                found.push({page: page, kind: kind, quote: quote.slice(0, 600), figure: figure,
                            type: ["claim", "term", "method", "result"].indexOf(type) >= 0 ? type : "claim", body: body})
            }
            return found
        }
        const markList = function(list) {
            return list.map(function(m) { return "- p. " + m.page + " · " + (m.kind === "region" ? m.figure : "“" + m.quote + "”") + (m.body.length ? " — " + m.body : "") }).join("\n")
        }
        // Suggested next questions and the chat's name are kept apart once the answer is saved; while it is
        // written they do not show.
        let text = (content || "").replace(/<chat_title>[\s\S]*?(<\/chat_title>|$)/, "").replace(/<followups>[\s\S]*$/, ""), plain = text
        text = text.replace(pattern, function(all, kind, attrs, body) {
            notes.push({kind: kind, id: kind === "update" ? value(attrs, "id") : "", title: value(attrs, "title"), body: body.replace(/^\n+|\s+$/g, "")})
            return ""
        }).replace(marksPattern, function(all, inner) {
            if (!marks.length) Array.prototype.push.apply(marks, readMarks(inner))
            return ""
        })
        plain = plain.replace(pattern, function(all, kind, attrs, body) { return body.trim() })
                     .replace(marksPattern, function(all, inner) { return markList(readMarks(inner)) })
        const unfinished = /<note_(update|new)\b|<marks>/
        const open = text.search(unfinished)
        const preparing = open >= 0, preparingMarks = preparing && text.slice(open, open + 7) === "<marks>"
        if (preparing) { text = text.slice(0, open); plain = plain.slice(0, plain.search(unfinished)) }
        return {text: text.trim(), plain: plain.trim(), notes: notes, marks: marks, preparing: preparing, preparingMarks: preparingMarks}
    }
    // Marks an answer proposed, on the conversation's paper: they remember the answer ("thread/message").
    function markOrigin(index) {
        const message = messages[index]
        return message && message.id && threadId.length ? threadId + "/" + message.id : ""
    }
    // The ticked marks (by position) of the answer at index, added to the paper (ResearchStore::addAiMarks).
    function addMarks(index, chosen) {
        const marks = noteBlocks((messages[index] || {}).content).marks, origin = markOrigin(index)
        if (!thread.source || !thread.source.toString().length) { error = qsTr("This chat is not about a paper."); return false }
        const list = marks.filter(function(m, i) { return chosen.indexOf(i) >= 0 })
                          .map(function(m) { return {page: m.page - 1, kind: m.kind, quote: m.quote, figure: m.figure, color: researchStore.aiMarkColor(m.type), body: m.body} })
        if (!list.length || !origin.length) return false
        researchStore.addAiMarks(thread.source, origin, list)
        return true
    }
    // The paper a Reading Guide would be about: the chat's own, or (no chat open yet) the paper in the reader. None
    // for a collection or several papers.
    function guidePaper() {
        if (spec.scope === "library" || (spec.papers || []).length) return ""
        if (spec.source && spec.source.toString().length) return spec.source
        return !conversationOpen && reader && reader.source && reader.source.toString().length ? reader.source : ""
    }
    function removeMarks(index) { return researchStore.removeAiMarks(markOrigin(index)) > 0 }
    // Where a proposed mark would go: its page, with its words lit up.
    function markLink(mark) {
        const paper = thread.source && thread.source.toString().length ? researchStore.documentLinkId(thread.source) : ""
        return paper.length ? "owelk://document/" + paper + "#page=" + mark.page + "&q=" + encodeURIComponent(mark.kind === "region" ? mark.figure : mark.quote) : ""
    }
    // The whole conversation as a note: each question quoted above its answer, then links to the conversation and
    // its paper. It opens beside the paper (or in a tab), where its AI button can have it rewritten. Its id.
    function saveChatAsNote() {
        if (!threadId.length || !messages.length) return ""
        const turns = []
        for (let i = 0; i + 1 < messages.length; i += 2) {
            const asked = messages[i], answered = messages[i + 1]
            const text = answered.role === "assistant" ? noteBlocks(answered.content).plain : ""
            if (asked.role !== "user" || !text.length) continue
            const question = (asked.display || asked.content || "").trim()
            turns.push("> " + question.split("\n").join("\n> ") + "\n\n" + text)
        }
        if (!turns.length) return ""
        const lines = [turns.join("\n\n"), "", "---", "- " + researchStore.markdownLink("ai", threadId)]
        const paper = thread.source && thread.source.toString().length ? researchStore.documentLinkId(thread.source) : ""
        if (paper.length) lines.push("- " + researchStore.markdownLink("document", paper))
        const note = researchStore.createNote(thread.title || "AI", lines.join("\n") + "\n")
        if (!note.length) return ""
        if (workspace) {
            const open = paper.length && Tree.leaves(workspace.tree).some(function(g) { return g.tabs.some(function(t) { return !t.kind && researchStore.sameSource(t.source, thread.source) }) })
            if (open) workspace.openNoteBeside(note, thread.source)
            else workspace.openNote(note, true)
        }
        researchStore.notify(qsTr("Saved the chat as a note. Its AI button can rewrite it."))
        return note
    }
    // Proposals applied in this session (by thread, answer and block), for Open and Undo.
    property var appliedNotes: ({})
    function noteKey(index, n) { return threadId + ":" + index + ":" + n }
    // Applies a proposed note: the attached note rewritten (Undo puts it back), or a new note that links
    // to this conversation and its paper.
    function applyNote(index, n) {
        const block = noteBlocks((messages[index] || {}).content).notes[n]
        if (!block) return ""
        const key = noteKey(index, n), done = Object.assign({}, appliedNotes)
        const existing = block.kind === "update" && block.id.length ? researchStore.note(block.id) : ({})
        if (existing.id && !existing.deleted) {
            const before = researchStore.replaceNote(block.id, block.title, block.body)
            if (!before.body && before.body !== "") return ""
            done[key] = {noteId: block.id, before: before}
            appliedNotes = done
            researchStore.notify(qsTr("Note updated."))
            return block.id
        }
        const lines = [block.body, "", "---", "- " + researchStore.markdownLink("ai", threadId)]
        if (thread.source && thread.source.toString().length) {
            const paper = researchStore.documentLinkId(thread.source)
            if (paper.length) lines.push("- " + researchStore.markdownLink("document", paper))
        }
        const id = researchStore.createNote(block.title || thread.title || "AI", lines.join("\n") + "\n")
        if (!id.length) return ""
        done[key] = {noteId: id, created: true}
        appliedNotes = done
        researchStore.notify(qsTr("Note created."))
        return id
    }
    function undoNote(index, n) {
        const key = noteKey(index, n), applied = appliedNotes[key]
        if (!applied || !applied.before) return false
        if (!Object.keys(researchStore.replaceNote(applied.noteId, applied.before.title, applied.before.body)).length) return false
        const done = Object.assign({}, appliedNotes)
        delete done[key]
        appliedNotes = done
        researchStore.notify(qsTr("Note restored."))
        return true
    }
    // Papers attached go whole while they fit what the model reads at once; a chat whose papers were too long goes on
    // with an overview of each and the passages that answer each question (AiService::ask).
    function searchesPapers(s) {
        return s.scope !== "library" && !!s.searchPapers && (s.papers || []).length > 0
    }
    // A collection or more than three papers can instead be read whole one at a time, for the next question
    // (AiService::readEach): slower, up to 8 papers, and for papers too long for one request. Asked for each question.
    readonly property bool readEachOffered: (spec.scope === "library" && !!spec.collection) || searchesPapers(spec)
        || (spec.scope !== "library" && (spec.scope === "paper" && spec.source && spec.source.toString().length ? 1 : 0) + (spec.papers || []).length > 3)
    readonly property int readEachCount: readEachOffered ? researchStore.askedPaperCount(spec.scope === "library" ? spec.collection || "" : "", [spec.source || ""].concat(spec.papers || [])) : 0
    readonly property bool readsEach: !!spec.readEach && readEachOffered && readEachCount >= 2 && readEachCount <= 8
    function setReadEach(on) { spec = Object.assign({}, spec, {readEach: on}) }
    // Papers chosen to go with the next question: open tabs, the Library, drops. The first becomes the chat's
    // own paper when it has none yet; the rest are P2, P3… for citations.
    function attachPapers(urls) {
        ensureConversation()
        const next = Object.assign({}, spec), list = (next.papers || []).slice()
        for (const value of urls) {
            const url = value.toString()
            if (!/\.pdf$/i.test(url) && !/^file:/.test(url)) continue
            if (next.source && next.source.toString().length && researchStore.sameSource(next.source, url)) continue
            if ((!next.source || !next.source.toString().length) && next.scope !== "library") { next.source = url; next.scope = "paper"; continue }
            if (list.indexOf(url) < 0 && list.length < 40) list.push(url)
        }
        next.papers = list
        spec = next
        focusRequested()
    }
    // A collection (id and name), or the whole library (no id): each question gets the passages that answer it.
    function attachCollection(id, name) {
        ensureConversation()
        const next = Object.assign({}, spec)
        next.scope = "library"; next.collection = id || ""; next.collectionName = name || ""
        delete next.page
        spec = next
        focusRequested()
    }
    // The answers being written and the questions waiting, shared by every view of a conversation (AiRuns): this
    // one shows its conversation's, whichever view asked.
    property var runs: null
    readonly property var running: runs ? runs.running : ({})
    readonly property var answeringThreads: runs ? runs.answeringThreads : []
    function continuing(saved) { return runs.continuing(saved) }
    readonly property var queuedHere: runs ? runs.queued[threadId] || [] : []
    // What is typed in the question box and not sent (the view keeps it here) belongs to the conversation it was
    // typed in (draftThread; "" a new one): opening another conversation puts that one's in the box, and coming back
    // brings this one's again (AiRuns.drafts). The box's text is held here while shown, and kept in AiRuns once the
    // view leaves it; a view just made leaves the others' alone until it holds one (draftHeld).
    property string draft: ""
    property string draftThread: ""
    property bool draftHeld: false
    onDraftChanged: draftHeld = true
    function keepDraft() { if (runs && draftHeld) runs.keepDraft(draftThread, draft) }
    // The box is about to be kept for its conversation: a syllable still being composed (Korean) goes in first.
    signal draftLeaving()
    onThreadIdChanged: {
        if (threadId === draftThread) return
        draftLeaving()
        keepDraft()
        draftThread = threadId
        const text = runs ? runs.drafts[threadId] || "" : ""
        if (runs) runs.keepDraft(threadId, "")
        if (text !== draft) { draft = text; draftRequested(text) }
        draftHeld = true
    }
    Component.onDestruction: keepDraft()
    // Where the conversation's view was read, for a view opening it again (AiRuns.places).
    function keepPlace(thread, place) { if (runs && thread.length) runs.places[thread] = place }
    function placeOf(thread) { return runs && thread.length ? runs.places[thread] || null : null }
    // Asked while an answer is still coming: it goes next (from AiRuns), with the model chosen now.
    function queue(question) {
        const text = question.trim()
        if (!text.length || !runs) return false
        const item = {question: text, provider: root.provider, model: model, effort: efforts.length ? effectiveEffort : "", fast: effectiveFast,
                      webSearch: searchesWeb}
        runs.setQueued(threadId, queuedHere.concat([item]))
        return true
    }
    function unqueue(index) { runs.setQueued(threadId, queuedHere.filter(function(_, i) { return i !== index })) }
    // A waiting one sent now (the conversation open and nothing coming).
    function sendQueued(index) {
        if (streaming || index < 0 || index >= queuedHere.length) return false
        const item = queuedHere[index]
        unqueue(index)
        return send(item.question)
    }
    // A waiting one sent while an answer is coming: that answer stops (kept as far as it got, as with Stop), and
    // this one goes first once it has. The others still wait their turn.
    property string sendingNow: ""
    function sendNow(index) {
        if (index < 0 || index >= queuedHere.length) return false
        if (!streaming) return sendQueued(index)
        const item = queuedHere[index]
        runs.setQueued(threadId, [item].concat(queuedHere.filter(function(_, i) { return i !== index })))
        sendingNow = threadId
        stop()
        return true
    }
    // Run once the stopped answer is settled (a finished answer instead sends the first waiting one by itself).
    function sendNowAfter(thread, stopped) {
        if (sendingNow !== thread) return
        sendingNow = ""
        if (stopped) Qt.callLater(function() { if (root.threadId === thread) root.sendQueued(0) })
    }
    // Stop is for the answer shown; moving to another conversation leaves it writing.
    function stop() { if (streaming) ai.cancel(request) }
    function reread() {
        if (!threadId.length) return
        const saved = researchStore.aiThread(threadId)
        // Another conversation changed (an answer finished in the background): this one is read again only
        // when it changed, so its view does not start over.
        if (saved.id) { if (JSON.stringify(saved) !== JSON.stringify(thread)) thread = saved }
        else { threadId = ""; thread = ({}) }
    }
    function reset() {
        chatProvider = ""; chatModel = ""
        request = -1; streaming = false
        answer = ""; error = ""; pendingQuestion = ""; usedModel = ""; truncated = false
        thinkingText = ""; progressText = ""; thinkingSeconds = 0; translatePage = -1
        // An edit left unsent: what was typed before it goes back in the box (and is what this conversation keeps).
        if (editing.length && draft !== draftBeforeEdit) { draft = draftBeforeEdit; draftRequested(draftBeforeEdit) }
        editing = ""
    }
    // The last question asked again (the same, with what went with it) or edited replaces its turn; nothing is
    // coming or waiting in this conversation meanwhile.
    readonly property bool canRedo: threadId.length > 0 && !thread.trashed && !streaming && !queuedHere.length
        && answeringThreads.indexOf(threadId) < 0 && messages.length >= 2
        && messages[messages.length - 1].role === "assistant" && messages[messages.length - 2].role === "user"
    // The question being edited (its message id): sent, it and its answer give way to the new turn.
    property string editing: ""
    // What was in the question box when the edit began, back in it when the edit is cancelled or left.
    property string draftBeforeEdit: ""
    signal draftRequested(string text)
    // The last turn taken out, to be put back if its replacement fails (AiRuns).
    function takeLastTurn() {
        const turn = messages.slice(messages.length - 2)
        return researchStore.truncateAiThread(threadId, turn[0].id) ? turn : null
    }
    function canAsk(provider) {
        if (!providerInfo.configured && provider !== "ollama") { error = setupHint(provider); return false }
        if (!ai.consented(provider)) { error = qsTr("Review what is sent to this provider before the first request."); return false }
        return true
    }
    function askAgain() {
        if (!canRedo || !canAsk(root.provider)) return false
        const asked = messages[messages.length - 2], context = asked.context || {}
        const turn = takeLastTurn()
        if (!turn) return false
        const action = context.action && context.action !== "ask" ? context.action : "ask"
        error = ""
        pendingQuestion = asked.display || "Ask"; translatePage = -1
        answer = ""; streaming = true
        thinkingText = ""; progressText = ""; thinkingSeconds = 0; askedAt = Date.now()
        const choice = {provider: root.provider, model: model, threadId: threadId, action: action, question: action === "ask" ? asked.display : "",
                        label: asked.display, resend: asked.content, resendContext: context, scope: "none",
                        source: thread.source || "", imageFiles: (context.imageFiles || []).map(function(url) { return ai.attachmentHere(url).toString() }),
                        imageNames: context.images || [], imageLabels: []}
        if (efforts.length) choice.effort = effectiveEffort
        if (effectiveFast) choice.fast = true
        if (searchesWeb) choice.webSearch = true
        request = ai.ask(choice)
        runs.asked(request, {threadId: threadId, question: pendingQuestion, answer: "", thinking: "", thinkingSeconds: 0,
                             askedAt: askedAt, model: "", truncated: false, translatePage: -1, restore: turn})
        return true
    }
    // The last question back in the question box with what went with it; sent, it replaces that turn.
    function editLast() {
        if (!canRedo) return false
        const asked = messages[messages.length - 2], context = asked.context || {}, sent = context.attachments || []
        const next = runs.continuing(thread)
        if (sent.indexOf("paper") >= 0 && next.source) next.scope = "paper"
        if (sent.some(function(a) { return /^page /.test(a) }) && context.page !== undefined) { next.scope = "page"; next.page = context.page }
        if (context.selection) next.selection = context.selection
        if (context.quote) next.quote = context.quote
        if (context.code && context.code.repository) next.repository = "https://github.com/" + context.code.repository
        if ((context.noteIds || []).length) next.noteIds = context.noteIds
        // Papers or a collection sent whole go again with the edited question.
        if ((context.paperUrls || []).length) next.papers = context.paperUrls
        if (context.collectionWhole && context.collection) Object.assign(next, {scope: "library", collection: context.collection, collectionName: context.collectionName || ""})
        spec = next
        images = (context.imageFiles || []).map(function(url, i) { return {url: ai.attachmentHere(url).toString(), name: (context.images || [])[i] || qsTr("Image")} })
        if (!editing.length) draftBeforeEdit = draft
        editing = asked.id
        draftRequested(asked.display || "")
        focusRequested()
        return true
    }
    function cancelEdit() {
        if (!editing.length) return
        editing = ""
        spec = runs.continuing(thread); images = []
        draftRequested(draftBeforeEdit)
    }
    // A new conversation with this one's turns up to the answer at index (the original stays); its id.
    function branchFrom(index) {
        const message = messages[index]
        if (!message || message.role !== "assistant") return ""
        return researchStore.forkAiThread(threadId, message.id)
    }
    // The open conversation's answer still being written (or what went wrong with it), shown again.
    function showRunning() {
        if (!threadId.length || !runs) return
        const failure = runs.consumeFailure(threadId)
        if (failure.length) error = failure
        for (const key in runs.running) {
            const r = runs.running[key]
            if (r.threadId !== threadId) continue
            request = Number(key); streaming = true
            pendingQuestion = r.question; answer = r.answer; thinkingText = r.thinking; progressText = r.progress || ""; thinkingSeconds = r.thinkingSeconds
            askedAt = r.askedAt; usedModel = r.model; truncated = r.truncated; translatePage = r.translatePage
            return
        }
    }
    // Attaching (a figure or region, the selection, a picture) adds to the conversation open in the AI panel, even
    // while the panel is hidden, or starts one; a page translation starts its own thread.
    // When this chat was last used, among all chats (AiNames.nextChatUse): what a paper attaches goes to the latest.
    property int usedAt: 0
    function markUsed() { usedAt = AiNames.nextChatUse() }
    function begin(next) {
        markUsed()
        if (next.attach) {
            if (next.repository) attachCode(next)
            else if (next.region) attachFigure(next)
            else if (next.image) attachPicture(next)
            else if (next.selection) attachText(next)
            else if (next.note) attachNote(next.note)
            else if (next.notes) attachNotes(next.notes)
            return
        }
        reset()
        threadId = ""; thread = ({})
        conversationOpen = true
        spec = Object.assign({}, next)
        if (spec.action === "ask") focusRequested()
        else send("")
    }
    // A new conversation about the given paper (or the one in the reader); kept in the given Thread (folder)
    // rather than its paper's.
    function newThread(source, folder) {
        reset()
        threadId = ""; thread = ({})
        const paper = source !== undefined && source.toString().length ? source : reader && reader.source ? reader.source : ""
        spec = paper.toString().length ? {source: paper, scope: "paper", page: reader && researchStore.sameSource(reader.source, paper) ? reader.currentPage || 0 : 0} : ({})
        if (folder) spec.folder = folder
        conversationOpen = true
        focusRequested()
    }
    function openThread(id) {
        const saved = researchStore.aiThread(id)
        if (!saved.id) return false
        reset()
        threadId = id; thread = saved
        researchStore.markOpened("ai", id)
        conversationOpen = true
        // Continue with the model the thread used, when that provider is still set up.
        const info = ai.providers.find(function(p) { return p.id === saved.provider }) || ({})
        if (info.configured || saved.provider === "ollama") {
            chatProvider = saved.provider
            chatModel = saved.model || ""
        }
        spec = runs.continuing(saved)
        showRunning()
        return true
    }
    // The AI panel's question box was reached with nothing open: a new chat about the paper in the reader.
    function ensureConversation() {
        if (conversationOpen) return
        threadId = ""; thread = ({})
        spec = reader && reader.source && reader.source.toString().length ? {source: reader.source, scope: "paper", page: reader.currentPage || 0} : ({})
        conversationOpen = true
    }
    // This paper again, after its chip was removed.
    function attachPaper() {
        if (!reader || !reader.source.toString().length) return
        // A chat about another paper takes this one as one more.
        if (spec.source && spec.source.toString().length && !researchStore.sameSource(spec.source, reader.source)) { attachPapers([reader.source]); return }
        spec = Object.assign({}, spec, {source: reader.source, scope: "paper"})
    }
    // A passage from an answer (Ask About This), sent with the next question as its own material.
    function quote(text) {
        const next = Object.assign({}, spec)
        next.quote = text.trim().slice(0, 4000)
        if (next.quote.length) spec = next
        focusRequested()
    }
    function detach(kind, index) {
        if (kind === "image") { images = images.filter(function(_, i) { return i !== index }); return }
        const next = Object.assign({}, spec)
        // Without the paper the question goes out on its own: no paper details, page or selection.
        if (kind === "paper") {
            delete next.source; delete next.page; delete next.selection
            if (next.scope === "page" || next.scope === "paper" || next.scope === "selection") next.scope = "none"
            spec = next
            return
        }
        if (kind === "quote") delete next.quote
        if (kind === "code") delete next.repository
        if (kind === "note") next.noteIds = (next.noteIds || []).filter(function(_, i) { return i !== index })
        if (kind === "extra") next.papers = (next.papers || []).filter(function(_, i) { return i !== index })
        // Without the collection: the chat's paper again (already in the conversation, or read now), else the
        // one in the reader.
        if (kind === "library") {
            delete next.collection; delete next.collectionName
            if (!next.source || !next.source.toString().length) {
                if (reader && reader.source && reader.source.toString().length) next.source = reader.source
            }
            const inThread = next.source && thread.source && researchStore.sameSource(thread.source, next.source)
            next.scope = !next.source || !next.source.toString().length ? "none" : inThread ? "none" : "paper"
        }
        if (kind === "selection") next.selection = ""
        if (kind === "page") next.scope = "none"
        spec = next
    }
    function send(question) {
        markUsed()
        ensureConversation()
        error = ""
        if (thread.trashed) { error = qsTr("Restore this conversation to continue it."); return false }
        const provider = root.provider
        if (!providerInfo.configured && provider !== "ollama") {
            error = setupHint(provider)
            return false
        }
        // The suggestion sent as it is: the whole explanation (AiContext's code task), in the reader's answer language.
        const suggested = suggestion.length > 0 && (!question.trim().length || question.trim() === suggestion)
        if (!spec.action && !question.trim().length && !suggested) return false
        if (!ai.consented(provider)) { consent.question = question; consent.open(); return false }
        // An edited question replaces its turn (put back if the new one fails).
        let turn = null
        if (editing.length) {
            if (!canRedo || messages[messages.length - 2].id !== editing) { editing = ""; error = qsTr("The conversation changed; ask it as a new question."); return false }
            turn = takeLastTurn()
            editing = ""
            if (!turn) return false
        }
        pendingQuestion = suggested ? suggestion : question.trim().length ? question.trim() : (spec.label || actions[spec.action] || "Ask")
        translatePage = !question.trim().length && spec.action === "translate" && spec.scope === "page" ? Number(spec.page) : -1
        answer = ""; streaming = true
        thinkingText = ""; progressText = ""; thinkingSeconds = 0; askedAt = Date.now()
        const choice = {provider: provider, model: model, question: question, threadId: threadId, action: spec.action || "ask",
                        imageFiles: images.map(function(i) { return i.url }),
                        imageLabels: images.map(function(i) { return i.about || "" }),
                        imageNames: images.map(function(i) { return i.name || "" }), readEach: readsEach, webSearch: searchesWeb}
        if (suggested) Object.assign(choice, {action: "code", question: "", label: suggestion})
        if (efforts.length) choice.effort = effectiveEffort
        if (effectiveFast) choice.fast = true
        request = ai.ask(Object.assign({}, spec, choice))
        runs.asked(request, {threadId: threadId, question: pendingQuestion, answer: "", thinking: "", thinkingSeconds: 0,
                             askedAt: askedAt, model: "", truncated: false, translatePage: translatePage, restore: turn})
        images = []
        return true
    }
    function loadModels() {
        for (const p of ai.providers)
            if (p.configured || p.id === "ollama") ai.listModels(p.id)
    }
    // Where a provider that cannot answer yet is set up.
    function setupHint(provider) {
        if (provider === "codex" || provider === "chatgpt") return qsTr("Sign in with ChatGPT in Settings → AI.")
        return qsTr("Add an API key in Settings → AI.")
    }
    // Chosen in the model menu: this chat goes on with it, and new chats start with it (Settings › AI shows the same).
    function chooseModel(provider, model) {
        ai.provider = provider
        ai.setModel(provider, model)
        chatProvider = threadId.length ? provider : ""
        chatModel = threadId.length ? model : ""
    }
    // Closes the open conversation (the panel waits empty).
    function showThreads() {
        reset()
        images = []
        threadId = ""; thread = ({}); spec = ({})
        conversationOpen = false
    }
    // This conversation to the Trash: an answer still coming stops, and no view goes on showing it (the AI panel
    // waits empty, its tabs close).
    function deleteChat(id) {
        if (!id.length || id !== threadId) return
        stop()
        if (!researchStore.trashAiThreads([id])) return
        const space = workspace, inPanel = space ? space.panelChat : null
        showThreads()
        if (inPanel && inPanel.threadId === id) inPanel.showThreads()
        if (space) space.closeChatTabs(id)
    }
    function renameThread(id, title) { return researchStore.renameAiThread(id, title) }
    // A conversation opened from a note while it is in the Trash comes back to the threads.
    function restoreThread() {
        if (!threadId.length || !researchStore.trashAiThreads([threadId], false)) return false
        thread = researchStore.aiThread(threadId)
        return true
    }
    // Notes about the paper this conversation is about: where an answer can be added.
    function paperNotes() {
        if (!thread.source || !thread.source.toString().length) return []
        return researchStore.backlinks("document", researchStore.documentLinkId(thread.source)).filter(function(b) { return b.kind === "note" })
    }
    // An answer as a note: the question quoted above it, then links to the conversation and the paper.
    // Into a new note, or added to the end of one (noteId).
    function saveAsNote(index, noteId) {
        const message = messages[index]
        if (!message || message.role !== "assistant" || !threadId.length) return ""
        const asked = index > 0 && messages[index - 1].role === "user" ? (messages[index - 1].display || messages[index - 1].content || "").trim() : ""
        const lines = asked.length ? ["> " + asked.split("\n").join("\n> "), ""] : []
        lines.push(noteBlocks(message.content).plain, "", "---", "- " + researchStore.markdownLink("ai", threadId))
        if (thread.source && thread.source.toString().length) {
            const paper = researchStore.documentLinkId(thread.source)
            if (paper.length) lines.push("- " + researchStore.markdownLink("document", paper))
        }
        const text = lines.join("\n")
        const note = noteId ? (researchStore.appendToNote(noteId, text) ? noteId : "") : researchStore.createNote(thread.title || "AI", text + "\n")
        if (note.length) researchStore.notify(noteId ? qsTr("Added to the note.") : qsTr("Saved as a note with links to its sources."))
        return note
    }
    // The answers come by way of AiRuns, which has their conversation and text by then.
    Connections {
        target: root.runs
        function onStarted(id, thread) {
            if (id === root.request) {
                const r = root.runs.running[id] || ({})
                root.usedModel = r.model || ""; root.truncated = !!r.truncated
                // A new chat saved: what is being typed meanwhile is still this chat's.
                if (root.threadId !== thread) { root.draftThread = thread; root.threadId = thread; root.thread = researchStore.aiThread(thread); researchStore.markOpened("ai", thread) }
                return
            }
            // Asked in another view of this conversation, or its next waiting question: shown here too.
            if (thread.length && thread === root.threadId && !root.streaming) root.showRunning()
        }
        function onThinking(id, text) { if (id === root.request) { root.thinkingText += text; if (text.trim().length) root.progressText = "" } }
        function onProgress(id, text) { if (id === root.request) root.progressText = text }
        function onDelta(id, text) {
            if (id !== root.request) return
            if (!root.answer.length) root.thinkingSeconds = Math.max(1, Math.round((Date.now() - root.askedAt) / 1000))
            root.answer += text
        }
        function onFinished(id, thread, text, details) {
            if (id !== root.request) return
            root.streaming = false; root.usedModel = details.model
            root.thread = researchStore.aiThread(root.threadId)
            root.answer = ""; root.pendingQuestion = ""; root.thinkingText = ""; root.progressText = ""
            // The material went with this turn; follow-ups reuse it through the thread. What had to be searched (the
            // library, or papers too long to send whole) is searched again for each question (details.searched).
            const sent = root.spec, searched = !!details.searched
            const next = sent.source ? {source: sent.source, scope: "none"} : ({})
            if (searched && sent.scope === "library") Object.assign(next, {scope: "library", collection: sent.collection || "", collectionName: sent.collectionName || ""})
            else if (searched && (sent.papers || []).length) next.searchPapers = true
            if (searched && (sent.papers || []).length) next.papers = sent.papers
            root.spec = next
            // Another answer for this conversation already coming (asked in another view).
            root.showRunning()
            root.sendNowAfter(thread, !!details.stopped)
        }
        function onFailed(id, thread, message) {
            if (id !== root.request) return
            root.streaming = false
            if (message !== "Stopped.") { root.error = message; root.runs.consumeFailure(thread) }
            // A turn taken out to be replaced may have come back meanwhile.
            root.reread()
            root.sendNowAfter(thread, message === "Stopped.")
        }
        function onAnswered(threadId, title, preview) { root.answered(threadId, title, preview) }
    }
    Connections {
        target: root.ai
        function onModelsLoaded(provider, list) {
            const next = Object.assign({}, root.models)
            next[provider] = list
            root.models = next
        }
    }
    Connections {
        target: researchStore
        function onAiThreadsChanged() { if (!root.streaming) root.reread() }
    }
    Dialog {
        id: consent
        objectName: "aiConsentDialog"
        parent: Overlay.overlay
        anchors.centerIn: parent
        width: 440
        modal: true
        property string question: ""
        title: qsTr("Send to ") + (root.providerInfo.name || qsTr("AI provider")) + "?"
        standardButtons: Dialog.Ok | Dialog.Cancel
        ColumnLayout {
            width: parent.width
            spacing: 8
            Label {
                Layout.fillWidth: true; wrapMode: Text.Wrap
                text: qsTr("Owelk sends the parts shown below and the earlier turns of this thread to ") + (root.providerInfo.sends || qsTr("the provider"))
                      + qsTr(" each time you ask. Nothing else from your library leaves this computer, and the PDF file itself is never uploaded.")
            }
            Repeater {
                model: root.attachments
                delegate: Label { required property var modelData; text: "• " + modelData.label; color: Theme.textSecondary; elide: Text.ElideRight; Layout.fillWidth: true }
            }
            Label { Layout.fillWidth: true; wrapMode: Text.Wrap; font.pixelSize: Theme.fontSmall; color: Theme.textTertiary; text: qsTr("You are asked once per provider. Usage is billed by the provider under your account.") }
        }
        onAccepted: { root.ai.giveConsent(root.provider); root.send(question) }
    }
}
