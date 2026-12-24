import QtQuick
import QtQuick.Controls
import "WorkspaceTree.js" as Tree
import Owelk.Ui

Flickable {
    id: root
    objectName: "documentWorkspace"
    clip: true
    acceptedButtons: Qt.NoButton
    boundsBehavior: Flickable.StopAtBounds
    property var tree: Tree.group([])
    property string activeGroup: tree.id
    property int revision: 0
    property bool syncing: false
    property bool suspended: false
    property string draggedTab: ""
    property var dropTarget: null
    // The dragged tab's title (for the tab that follows the pointer).
    property string dragTitle: ""
    // A conversation dragged in from the AI panel ({threadId}), not a tab yet: see dragChat.
    property var incoming: null
    // Home, shown instead of the tabs: a conversation dropped there opens in a new tab.
    property Item homeArea: null
    // Holding a dragged tab over the middle of another tab for a moment makes a group of the two.
    property string joinCandidate: ""
    property bool joinReady: false
    Timer { id: joinTimer; interval: 450; onTriggered: { root.joinReady = root.joinCandidate.length > 0; if (root.joinReady && root.dropTarget) root.dropTarget = Object.assign({}, root.dropTarget, {join: root.joinCandidate}) } }
    property var closedTabs: []
    readonly property int groupCount: groupRows.count
    readonly property bool hasTabs: { const r = revision; return Tree.leaves(tree).some(function(g) { return g.tabs.length > 0 }) }
    readonly property var currentReader: { const r = revision; const view = groupView(activeGroup); return view && !view.isHome ? view.reader : null }
    property real layoutMinimumWidth: 320
    property real layoutMinimumHeight: 280
    contentWidth: Math.max(width, layoutMinimumWidth)
    contentHeight: Math.max(height, layoutMinimumHeight)
    signal changed()
    signal beforeChange()
    signal empty()
    signal opened()
    signal homeOpenRequested()
    signal homeResultChosen(var result)
    // The tab menu's "Organize Tabs with AI…", handled by the window (needs the AI and a dialog).
    signal organizeRequested(string groupId)
    signal compareRequested(string groupId)
    // A group was just made (by dragging or the tab menu): its label opens for the name.
    signal tabGroupCreated(string stripId, string labelId)
    // Only when the window is smaller than the layout's minimum: otherwise these invisible bars would lie
    // over the PDF view's own scroll bars at the right and bottom edges and take their clicks.
    ScrollBar.horizontal: ScrollBar { policy: root.contentWidth > root.width + 1 ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff }
    ScrollBar.vertical: ScrollBar { policy: root.contentHeight > root.height + 1 ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff }
    ListModel { id: groupRows }
    ListModel { id: handleRows }
    function groupView(id) {
        for (let i = 0; i < groups.count; ++i) { const view = groups.itemAt(i); if (view && view.groupId === id) return view }
        return null
    }
    function flush() {
        for (let i = 0; i < groups.count; ++i) {
            const view = groups.itemAt(i)
            if (!view || !view.loadedTab || view.isHome || view.isWeb || view.isLibrary || view.isNote || view.isAi) continue
            const g = Tree.owner(tree, view.loadedTab)
            if (g) g.tabs.find(function(t) { return t.id === view.loadedTab }).position = view.reader.state().position
        }
    }
    function snapshot() { flush(); return {version: 2, tree: Tree.clone(tree), activeGroup: activeGroup} }
    function prepare() { flush(); beforeChange() }
    function restore(state) {
        const restored = Tree.restore(state || {}) // Validate before changing the live layout.
        syncing = true
        groupRows.clear()
        closedTabs = []
        tree = restored.tree
        activeGroup = restored.activeGroup
        syncing = false
        sync()
    }
    function sync() {
        if (syncing) return
        if (Tree.tidyTabs(tree, activeGroup)) {
            tree = Tree.prune(tree) || Tree.group([])
            if (!Tree.find(tree, activeGroup)) activeGroup = Tree.leaves(tree)[0].id
        }
        Tree.tidyLabels(tree)
        syncing = true
        const minimum = Tree.minimum(tree)
        layoutMinimumWidth = minimum.width; layoutMinimumHeight = minimum.height
        revision++
        place(true)
        syncing = false
    }
    // Where the groups and split edges sit. A resize only moves them (whole: false): the tree, the
    // tab lists and everything bound to revision stay as they are, so dragging an edge stays smooth.
    function place(whole) {
        const list = [], handles = []
        Tree.geometry(tree, 0, 0, contentWidth, contentHeight, list, handles)
        const ids = list.map(function(r) { return r.node.id })
        for (let i = groupRows.count - 1; i >= 0; --i) if (ids.indexOf(groupRows.get(i).groupId) < 0) groupRows.remove(i)
        for (let i = 0; i < list.length; ++i) {
            const r = list[i]
            let at = -1
            for (let j = 0; j < groupRows.count; ++j) if (groupRows.get(j).groupId === r.node.id) at = j
            if (at >= 0 && !whole) {
                groupRows.setProperty(at, "gx", r.x); groupRows.setProperty(at, "gy", r.y)
                groupRows.setProperty(at, "gw", r.width); groupRows.setProperty(at, "gh", r.height)
                continue
            }
            const data = {groupId: r.node.id, encoded: JSON.stringify(r.node), gx: r.x, gy: r.y, gw: r.width, gh: r.height}
            if (at < 0) groupRows.append(data)
            else groupRows.set(at, data)
        }
        // Keep handles alive while dragging; rebuilding them would lose the pointer grab.
        const handleIds = handles.map(function(h) { return h.nodeId })
        for (let i = handleRows.count - 1; i >= 0; --i) if (handleIds.indexOf(handleRows.get(i).nodeId) < 0) handleRows.remove(i)
        for (let i = 0; i < handles.length; ++i) {
            let at = -1
            for (let j = 0; j < handleRows.count; ++j) if (handleRows.get(j).nodeId === handles[i].nodeId) at = j
            if (at < 0) handleRows.append(handles[i]); else handleRows.set(at, handles[i])
        }
    }
    function activateGroup(id) { if (Tree.find(tree, id)) { activeGroup = id; changed() } }
    // Next/previous tab within the active group, wrapping at the ends.
    function cycleTab(step) {
        const g = Tree.find(tree, activeGroup)
        if (!g || g.tabs.length < 2) return false
        const at = Math.max(0, g.tabs.findIndex(function(t) { return t.id === g.activeTab }))
        activateTab(g.tabs[(at + step + g.tabs.length) % g.tabs.length].id)
        return true
    }
    // Tab by position in the active group; -1 selects the last tab (Cmd+9 convention).
    function selectTabAt(index) {
        const g = Tree.find(tree, activeGroup)
        const t = g ? (index < 0 ? g.tabs[g.tabs.length - 1] : g.tabs[index]) : null
        if (!t) return false
        activateTab(t.id)
        return true
    }
    // Scroll the outer workspace so the active group is visible. Only the workspace scroll moves;
    // the PDF reading position inside the group is untouched.
    function revealGroup(id) {
        const view = groupView(id)
        if (!view || draggedTab.length || syncing) return
        const target = function(start, size, viewport, current, extent) {
            let next = current
            if (start < current) next = start
            else if (start + size > current + viewport) next = Math.min(start, start + size - viewport)
            return Math.max(0, Math.min(extent - viewport, next))
        }
        const x = target(view.x, view.width, width, contentX, contentWidth)
        const y = target(view.y, view.height, height, contentY, contentHeight)
        if (Math.abs(x - contentX) < 1 && Math.abs(y - contentY) < 1) return
        revealX.to = x; revealY.to = y; reveal.restart()
    }
    onActiveGroupChanged: {
        groupOrder = [activeGroup].concat(groupOrder.filter(function(g) { return g !== activeGroup })).slice(0, 32)
        Qt.callLater(function() { root.revealGroup(root.activeGroup) })
    }
    ParallelAnimation {
        id: reveal
        NumberAnimation { id: revealX; target: root; property: "contentX"; duration: 180; easing.type: Easing.OutCubic }
        NumberAnimation { id: revealY; target: root; property: "contentY"; duration: 180; easing.type: Easing.OutCubic }
    }
    // The tab in front, and the one before it (Ctrl+Tab between the last two, a note's Done).
    property string currentTab: ""
    // A Home tab came to the front: Main puts the cursor in the top bar's search field.
    signal searchFocusRequested()
    property string previousTab: ""
    onChanged: {
        const g = Tree.find(tree, activeGroup)
        const now = g ? g.activeTab || "" : ""
        if (now === currentTab) return
        if (currentTab.length) previousTab = currentTab
        currentTab = now
    }
    function switchToPreviousTab() {
        if (!previousTab.length || !Tree.owner(tree, previousTab)) return false
        activateTab(previousTab)
        return true
    }
    // Done in a note: its tab closes and the tab used before it comes back.
    function finishNote(noteId) {
        const back = previousTab
        closeNoteTabs(noteId)
        if (back.length && Tree.owner(tree, back)) activateTab(back)
    }
    function activateTab(id) {
        const g = Tree.owner(tree, id)
        if (!g) return
        prepare(); g.activeTab = id; activeGroup = g.id; sync(); changed(); opened()
    }
    function openDocument(source, position, forceNew) {
        // A PDF from elsewhere opens as the Library's own copy while PDFs are kept in Owelk.
        source = researchStore.adoptPdf(source)
        if (!researchStore.rememberDocument(source)) return false
        prepare()
        const g = Tree.find(tree, activeGroup) || Tree.leaves(tree)[0]
        let t = !forceNew && g.tabs.find(function(t) { return researchStore.sameSource(t.source, source) })
        if (!t) {
            const home = !forceNew && g.tabs.find(function(t) { return t.id === g.activeTab && t.kind === "home" })
            t = Tree.tab(source, position || researchStore.readingPosition(source))
            // The library's ID travels with the tab, so a moved file is still named in the session.
            t.documentId = researchStore.documentLinkId(source)
            if (home) { t.id = home.id; g.tabs[g.tabs.indexOf(home)] = t }
            else g.tabs.push(t)
        }
        g.activeTab = t.id; activeGroup = g.id
        sync(); changed(); opened()
        return true
    }
    // All web tabs share one persistent profile in the data folder (cookies, logins, cache).
    readonly property QtObject webProfile: WebProfile {}
    signal webTabUpdated()
    // Route an address to the right surface: local PDFs open in the reader, web addresses in a web tab
    // (a PDF on the web downloads there and then opens in the reader).
    function openResource(url, forceNew) {
        const value = url.toString()
        if (value.startsWith("file:")) return openDocument(url, null, forceNew)
        if (Tree.isWebAddress(value)) return openWeb(value, forceNew)
        return false
    }
    // paperPage: a page opened to get one paper (For You); the PDF downloaded there joins the Library and
    // the page closes (openDownloaded).
    function openWeb(url, forceNew, title, paperPage) {
        if (!Tree.isWebAddress(url)) return false
        prepare()
        const g = Tree.find(tree, activeGroup) || Tree.leaves(tree)[0]
        const home = !forceNew && g.tabs.find(function(t) { return t.id === g.activeTab && t.kind === "home" })
        const t = Tree.webTab(url, title)
        if (paperPage) t.paperPage = true
        if (home) { t.id = home.id; g.tabs[g.tabs.indexOf(home)] = t }
        else g.tabs.push(t)
        g.activeTab = t.id; activeGroup = g.id
        sync(); changed(); opened()
        return true
    }
    // The page inside a web tab navigated; keep its address and title for the tab label and session.
    function updateWebTab(tabId, url, title) {
        const g = Tree.owner(tree, tabId)
        const t = g ? g.tabs.find(function(tab) { return tab.id === tabId }) : null
        const address = Tree.webAddress(url)
        if (!t || t.kind !== "web" || !Tree.isWebAddress(address)) return
        if (t.source === address && t.title === title) return
        t.source = address; t.title = title || ""
        sync(); changed(); webTabUpdated()
    }
    // A downloaded PDF replaces the web tab that only existed to fetch it, or opens next to it.
    function openDownloaded(tabId, file, replace) {
        const g = Tree.owner(tree, tabId)
        // A page opened to get a paper (For You): its PDF is added, not opened (so it stays unread), as Add
        // does, and the page closes.
        const page = g ? g.tabs.find(function(tab) { return tab.id === tabId }) : null
        if (page && page.paperPage) {
            if (researchStore.addDocuments([file], "") < 1) return false
            closeTab(tabId)
            return true
        }
        if (!researchStore.rememberDocument(file)) return false
        if (!g) return openDocument(file)
        prepare()
        const t = Tree.tab(file, researchStore.readingPosition(file))
        const at = g.tabs.findIndex(function(tab) { return tab.id === tabId })
        // It comes to the front only where its page still was: a tab (or Home) turned to while it downloaded
        // stays in front, and focus stays where it is.
        const shown = g.activeTab === tabId
        if (replace && at >= 0) g.tabs[at] = t
        else g.tabs.splice(at + 1, 0, t)
        if (shown) g.activeTab = t.id
        sync(); changed()
        return true
    }
    // A note opens once: an existing tab anywhere is focused instead of a second editor.
    function openNote(noteId, forceNew) {
        const row = researchStore.note(noteId)
        if (!row.id || row.deleted) return false
        const list = Tree.leaves(tree)
        for (let i = 0; i < list.length; ++i) {
            const existing = list[i].tabs.find(function(t) { return t.kind === "note" && t.noteId === noteId })
            if (existing) { activateTab(existing.id); return true }
        }
        prepare()
        const g = Tree.find(tree, activeGroup) || Tree.leaves(tree)[0]
        const home = !forceNew && g.tabs.find(function(t) { return t.id === g.activeTab && t.kind === "home" })
        const t = Tree.noteTab(noteId, row.title)
        if (home) { t.id = home.id; g.tabs[g.tabs.indexOf(home)] = t }
        else g.tabs.push(t)
        g.activeTab = t.id; activeGroup = g.id
        sync(); changed(); opened()
        return true
    }
    function newNote(body) {
        const id = researchStore.createNote("", body || "")
        if (!id.length || !openNote(id, true)) return ""
        Qt.callLater(function() { const view = root.groupView(root.activeGroup); if (view) view.focusNoteTitle() })
        return id
    }
    // A note beside its paper: in the split next to the paper's (one is made on the right when there is none).
    function openNoteBeside(noteId, source) {
        const row = researchStore.note(noteId)
        if (!row.id || row.deleted) return false
        const list = Tree.leaves(tree)
        for (let i = 0; i < list.length; ++i) {
            const existing = list[i].tabs.find(function(t) { return t.kind === "note" && t.noteId === noteId })
            if (existing) { activateTab(existing.id); return true }
        }
        prepare()
        const shows = function(g) { return g.tabs.some(function(t) { return t.id === g.activeTab && researchStore.sameSource(t.source, source) }) }
        const paper = Tree.find(tree, activeGroup) && shows(Tree.find(tree, activeGroup)) ? Tree.find(tree, activeGroup) : list.find(shows) || list[0]
        const t = Tree.noteTab(noteId, row.title)
        const beside = list.length > 1 ? list[(list.indexOf(paper) + 1) % list.length] : null
        if (beside) { beside.tabs.push(t); beside.activeTab = t.id; activeGroup = beside.id }
        else { const added = Tree.group([t]); tree = Tree.split(tree, paper.id, added, "right"); activeGroup = added.id }
        sync(); changed(); opened()
        return true
    }
    // A new note about a paper: named after it, linking to it, open beside it.
    function newNoteFor(source) {
        const paper = researchStore.documentLinkId(source)
        if (!paper.length) return ""
        const id = researchStore.createNote(researchStore.displayName(source), researchStore.markdownLink("document", paper) + "\n\n")
        if (!id.length || !openNoteBeside(id, source)) return ""
        Qt.callLater(function() { const view = root.groupView(root.activeGroup); if (view) view.focusNoteBody() })
        return id
    }
    // Three lines about a paper just read (key idea, method, limits), in a note beside it when it is open.
    readonly property string summaryLines: "- Key idea: \n- Method: \n- Limits: \n"
    function newSummaryFor(source) {
        const paper = researchStore.documentLinkId(source)
        if (!paper.length) return ""
        const id = researchStore.createNote(researchStore.displayName(source) + " · Summary",
                                            researchStore.markdownLink("document", paper) + "\n\n" + summaryLines)
        const open = Tree.leaves(tree).some(function(g) { return g.tabs.some(function(t) { return !t.kind && researchStore.sameSource(t.source, source) }) })
        if (!id.length || !(open ? openNoteBeside(id, source) : openNote(id, true))) return ""
        Qt.callLater(function() { const view = root.groupView(root.activeGroup); if (view) view.focusNoteBody() })
        return id
    }
    // An AI conversation in a tab of its own (once: an existing tab anywhere is focused instead). It shows the same
    // answers and waiting questions as the AI panel when that has it open too (AiRuns).
    property var aiRuns: null
    function aiTabOf(threadId) {
        const list = Tree.leaves(tree)
        for (let i = 0; i < list.length; ++i) {
            const t = list[i].tabs.find(function(t) { return t.kind === "ai" && t.threadId === threadId })
            if (t) return t
        }
        return null
    }
    function openAiThread(threadId, forceNew) {
        const saved = researchStore.aiThread(threadId)
        if (!saved.id) return false
        const existing = aiTabOf(threadId)
        if (existing) { activateTab(existing.id); return true }
        prepare()
        const g = Tree.find(tree, activeGroup) || Tree.leaves(tree)[0]
        const home = !forceNew && g.tabs.find(function(t) { return t.id === g.activeTab && t.kind === "home" })
        const t = Tree.aiTab(threadId, saved.title)
        if (home) { t.id = home.id; g.tabs[g.tabs.indexOf(home)] = t }
        else g.tabs.push(t)
        g.activeTab = t.id; activeGroup = g.id
        sync(); changed(); opened()
        return true
    }
    // The strips by when they were last in front, latest first.
    property var groupOrder: []
    function showsPaper(view) {
        return !!view && !view.isHome && !view.isWeb && !view.isLibrary && !view.isNote && !view.isAi && view.reader.source.toString().length > 0
    }
    // The paper a chat tab in strip `id` goes with ("This Paper"): the one in front of another strip, the latest of them.
    function paperBeside(id) {
        const r = revision, order = groupOrder
        let found = null, rank = Infinity
        for (let i = 0; i < groups.count; ++i) {
            const view = groups.itemAt(i)
            if (!view || view.groupId === id || !showsPaper(view)) continue
            const at = order.indexOf(view.groupId), k = at < 0 ? order.length + i : at
            if (k < rank) { rank = k; found = view.reader }
        }
        return found
    }
    // A chat tab in front with this paper beside it, the latest in front of them.
    function chatBeside(reader) {
        let found = null, rank = Infinity
        for (let i = 0; i < groups.count; ++i) {
            const view = groups.itemAt(i)
            if (!view || !view.isAi || !view.aiTab || view.aiTab.controller.reader !== reader) continue
            const at = groupOrder.indexOf(view.groupId), k = at < 0 ? groupOrder.length + i : at
            if (k < rank) { rank = k; found = view.aiTab }
        }
        return found
    }
    // The conversation (AI panel or chat tab) that asked a paper for a region (AiController.captureRegion).
    property var capturingFor: null
    // The AI panel's conversation (Main) and whether the panel shows, to weigh it against the chat tabs.
    property var panelChat: null
    property bool panelChatShown: false
    // What a paper sends to the AI. A region goes back to the conversation that asked for it; anything else the
    // paper attaches (a selection, a figure) goes to a chat tab beside it; the rest, and without such a tab, to
    // the AI panel.
    function readerAsked(spec, reader) {
        if (spec.captured && capturingFor) { const asker = capturingFor; capturingFor = null; asker.begin(spec); return }
        // With several chats showing, the one used last (typed in, clicked) takes it: a chat tab in front of a strip,
        // or the AI panel.
        if (spec.attach) {
            let last = null, at = 0
            for (let i = 0; i < groups.count; ++i) {
                const view = groups.itemAt(i)
                if (view && view.isAi && view.aiTab && view.aiTab.controller.usedAt > at) { at = view.aiTab.controller.usedAt; last = view.aiTab }
            }
            if (panelChat && panelChatShown && panelChat.usedAt > at) { aiRequested(spec); return }
            if (last) { activateGroup(last.groupId); last.controller.begin(spec); return }
        }
        // None used yet: a chat tab beside the paper, else the AI panel.
        const tab = spec.attach ? chatBeside(reader) : null
        if (tab) { activateGroup(tab.groupId); tab.controller.begin(spec); return }
        aiRequested(spec)
    }
    // A chat in front of one of the strips (its answer then needs no "ready" card).
    function aiTabShown(threadId) {
        return Tree.leaves(tree).some(function(g) { return g.tabs.some(function(t) { return t.id === g.activeTab && t.kind === "ai" && t.threadId === threadId }) })
    }
    // Chat tabs follow their conversation's title, and go when it is gone for good.
    Connections {
        target: researchStore
        function onAiThreadsChanged() {
            let touched = false
            const gone = []
            Tree.leaves(root.tree).forEach(function(g) {
                g.tabs.forEach(function(t) {
                    if (t.kind !== "ai") return
                    const saved = researchStore.aiThread(t.threadId)
                    if (!saved.id) gone.push(t.id)
                    else if ((saved.title || "") !== t.title) { t.title = saved.title || ""; touched = true }
                })
            })
            if (touched) { root.sync(); root.changed() }
            gone.forEach(function(id) { root.closeTab(id) })
        }
    }
    function updateNoteTab(noteId, title) {
        let touched = false
        const list = Tree.leaves(tree)
        for (let i = 0; i < list.length; ++i)
            list[i].tabs.forEach(function(t) { if (t.kind === "note" && t.noteId === noteId && t.title !== title) { t.title = title; touched = true } })
        if (touched) { sync(); changed() }
    }
    function closeNoteTabs(noteId) {
        const ids = []
        Tree.leaves(tree).forEach(function(g) { g.tabs.forEach(function(t) { if (t.kind === "note" && t.noteId === noteId) ids.push(t.id) }) })
        ids.forEach(function(id) { root.closeTab(id) })
    }
    function closeChatTabs(threadId) {
        const ids = []
        Tree.leaves(tree).forEach(function(g) { g.tabs.forEach(function(t) { if (t.kind === "ai" && t.threadId === threadId) ids.push(t.id) }) })
        ids.forEach(function(id) { root.closeTab(id) })
    }
    // owelk://<kind>/<id> links from notes and backlink lists.
    function openLink(link) {
        const match = /^owelk:\/\/(note|highlight|document|ai)\/([A-Za-z0-9-]+)/.exec(link.toString())
        // A source in an AI answer: that paper at that page, and the quoted words lit up once found.
        const page = /#page=(\d+)/.exec(link.toString())
        if (match && match[1] === "document" && page) {
            const found = researchStore.linkTarget("document", match[2])
            if (found.source) {
                // The paper in front moves there and keeps the spot it left (Back returns to it); one behind a chat
                // in its strip comes to the front.
                if (currentReader && currentReader.isActive && currentReader.pdfReady && researchStore.sameSource(currentReader.source, found.source))
                    currentReader.jumpToPage(Number(page[1]) - 1, 0)
                else
                    openAtPage(found.source, Number(page[1]) - 1)
                const words = /[#&]q=([^&]*)/.exec(link.toString())
                if (words) researchStore.revealPassage(found.source, Number(page[1]) - 1, decodeURIComponent(words[1]))
                return true
            }
        }
        if (!match) return Tree.isWebAddress(link.toString()) ? openWeb(link.toString(), true) : false
        if (match[1] === "note") return openNote(match[2], true)
        if (match[1] === "highlight") { researchStore.openHighlight(match[2]); return true }
        if (match[1] === "ai") { root.aiResponseRequested(match[2]); return true }
        const target = researchStore.linkTarget("document", match[2])
        return target.source ? openDocument(target.source, null, true) : false
    }
    signal aiResponseRequested(string id)
    signal aiRequested(var spec)
    // A Settings page to open (the Library's For You gear).
    signal settingsRequested(string page)
    // Without the top bar (Settings › Appearance, Windows and Linux): its Back and Forward go to the left end of the
    // top-left tab strip, a search button and ≡ to the right end of the top-right one; Home tabs search themselves.
    property bool topControls: false
    // Focus mode: no tab strips and no reader toolbars, only the pages (Main.qml).
    property bool focusMode: false
    property var appMenu: null
    property var searchPalette: null
    property bool canGoBack: false
    property bool canGoForward: false
    property string backKeys: ""
    property string forwardKeys: ""
    signal backRequested()
    signal forwardRequested()
    signal searchRequested()
    signal annotationsToggled()
    // One library tab per group: reuse it (or the Home tab in front) and apply the filter.
    // One Library tab in the window: opening it again shows that tab (wherever it is) with the filter.
    function openLibrary(filter) {
        prepare()
        const isLibrary = function(tab) { return tab.kind === "library" }
        let g = Tree.find(tree, activeGroup) || Tree.leaves(tree)[0]
        let t = g.tabs.find(isLibrary)
        if (!t) Tree.leaves(tree).forEach(function(leaf) { const found = leaf.tabs.find(isLibrary); if (found && !t) { t = found; g = leaf } })
        if (t) t.filter = Tree.clone(filter || {})
        else {
            const home = g.tabs.find(function(tab) { return tab.id === g.activeTab && tab.kind === "home" })
            t = Tree.libraryTab(filter)
            if (home) { t.id = home.id; g.tabs[g.tabs.indexOf(home)] = t }
            else g.tabs.push(t)
        }
        g.activeTab = t.id; activeGroup = g.id
        sync(); changed(); opened()
        return true
    }
    function setLibraryFilter(tabId, filter) {
        const g = Tree.owner(tree, tabId)
        const t = g ? g.tabs.find(function(tab) { return tab.id === tabId }) : null
        if (!t || t.kind !== "library" || JSON.stringify(t.filter) === JSON.stringify(filter)) return
        t.filter = Tree.clone(filter); changed()
    }
    function newHomeTab() {
        prepare()
        const g = Tree.find(tree, activeGroup) || Tree.leaves(tree)[0]
        const t = Tree.homeTab()
        g.tabs.push(t); g.activeTab = t.id; activeGroup = g.id
        sync(); changed(); opened()
        Qt.callLater(function() { const view = root.groupView(g.id); if (view) view.focusHome() })
    }
    // Sort a strip's tabs: each group is one block (sorted inside), placed by its name.
    function sortTabs(stripId, by) {
        const g = Tree.find(tree, stripId)
        if (!g || g.kind !== "group") return
        prepare()
        const titleOf = function(t) { return Tree.tabTitle(t, researchStore.displayName).toLowerCase() }
        const kindOrder = function(t) { return ["home", "library", undefined, "note", "ai", "web"].indexOf(t.kind) }
        const compare = function(a, b) {
            if (by === "kind" && kindOrder(a) !== kindOrder(b)) return kindOrder(a) - kindOrder(b)
            return titleOf(a).localeCompare(titleOf(b))
        }
        const names = {}
        ;(g.labels || []).forEach(function(l) { names[l.id] = l.name.toLowerCase() })
        const blocks = []
        g.tabs.forEach(function(t) {
            const last = blocks[blocks.length - 1]
            if (t.label && last && last.label === t.label) last.tabs.push(t)
            else blocks.push({label: t.label || "", tabs: [t]})
        })
        blocks.forEach(function(b) { b.tabs.sort(compare) })
        blocks.sort(function(a, b) {
            if (a.label && b.label) return names[a.label].localeCompare(names[b.label])
            if (a.label || b.label) return by === "kind" ? (a.label ? -1 : 1) : (a.label ? names[a.label] : titleOf(a.tabs[0])).localeCompare(b.label ? names[b.label] : titleOf(b.tabs[0]))
            return compare(a.tabs[0], b.tabs[0])
        })
        g.tabs = blocks.reduce(function(all, b) { return all.concat(b.tabs) }, [])
        sync(); changed()
    }
    // Close tabs that show the same paper, page or note as an earlier tab (the active one is kept).
    function closeDuplicateTabs(stripId) {
        const g = Tree.find(tree, stripId)
        if (!g || g.kind !== "group") return 0
        const seen = {}, closing = []
        const key = function(t) { return (t.kind || "pdf") + "|" + (t.kind === "note" ? t.noteId : t.kind === "ai" ? t.threadId : t.source) }
        const active = g.tabs.find(function(t) { return t.id === g.activeTab })
        if (active && active.kind !== "home" && active.kind !== "library") seen[key(active)] = true
        g.tabs.forEach(function(t) {
            if (t === active || t.kind === "home" || t.kind === "library") return
            if (seen[key(t)]) closing.push(t.id); else seen[key(t)] = true
        })
        closing.forEach(function(id) { root.closeTab(id) })
        researchStore.notify(closing.length ? (closing.length === 1 ? qsTr("Closed 1 duplicate tab.") : qsTr("Closed ") + closing.length + qsTr(" duplicate tabs.")) : qsTr("No duplicate tabs."))
        return closing.length
    }
    // Papers moved to the Trash close wherever they are open.
    function closeSources(sources) {
        const ids = []
        Tree.leaves(tree).forEach(function(g) {
            g.tabs.forEach(function(t) { if (sources.some(function(s) { return researchStore.sameSource(t.source, s) })) ids.push(t.id) })
        })
        ids.forEach(function(id) { root.closeTab(id) })
    }
    function closeOtherTabs(id) {
        const g = Tree.owner(tree, id)
        if (!g) return
        g.tabs.map(function(t) { return t.id }).filter(function(other) { return other !== id }).forEach(function(other) { root.closeTab(other) })
    }
    function closeTab(id) {
        const g = Tree.owner(tree, id)
        if (!g) return
        // A note being edited is saved first, so what is kept (or found empty) is what was typed.
        const view = groupView(g.id)
        if (view && g.activeTab === id && view.isNote) view.saveNote()
        prepare()
        const at = g.tabs.findIndex(function(t) { return t.id === id })
        closedTabs = closedTabs.concat([{groupId: g.id, tab: Tree.clone(g.tabs[at])}]).slice(-20)
        g.tabs.splice(at, 1)
        if (g.activeTab === id) g.activeTab = g.tabs.length ? g.tabs[Math.min(at, g.tabs.length - 1)].id : ""
        tree = Tree.prune(tree) || Tree.group([])
        if (!Tree.find(tree, activeGroup)) activeGroup = Tree.leaves(tree)[0].id
        sync(); changed()
        // A note left without a title or a word is not kept (after its editor has saved).
        const closed = closedTabs[closedTabs.length - 1].tab
        if (closed.kind === "note") Qt.callLater(function() {
            if (researchStore.discardEmptyNote(closed.noteId)) root.closedTabs = root.closedTabs.filter(function(c) { return c.tab.noteId !== closed.noteId })
        })
        if (!Tree.leaves(tree).some(function(g) { return g.tabs.length })) empty()
    }
    // --- Named tab groups (inside one tab strip) ---------------------------------------------
    // Each new group takes the next color not used in its strip.
    function nextGroupColor(g) {
        const used = (g.labels || []).map(function(l) { return l.color })
        const free = Theme.accents.map(function(a) { return a.id }).filter(function(c) { return used.indexOf(c) < 0 })
        return free.length ? free[0] : Theme.accents[(g.labels || []).length % Theme.accents.length].id
    }
    function groupTabs(tabIds, name) {
        const g = tabIds.length ? Tree.owner(tree, tabIds[0]) : null
        if (!g) return ""
        prepare()
        const label = Tree.addLabel(g, name, nextGroupColor(g))
        tabIds.forEach(function(id) { if (g.tabs.some(function(t) { return t.id === id })) Tree.setTabLabel(g, id, label.id) })
        sync(); changed()
        return label.id
    }
    // A new group, named in place right after.
    function newTabGroup(tabIds) {
        const label = groupTabs(tabIds, qsTr("New group"))
        const g = label.length ? Tree.owner(tree, tabIds[0]) : null
        if (g) tabGroupCreated(g.id, label)
        return label
    }
    function setTabGroupColor(stripId, labelId, color) {
        const label = tabLabel(stripId, labelId)
        if (!label) return
        prepare(); label.color = color; sync(); changed()
    }
    // Drop a tab onto another: it joins that tab's group, or the two start a new group.
    function joinTabs(id, targetTab) {
        if (id === targetTab) return
        const g = Tree.owner(tree, targetTab)
        if (!g) return
        moveTab(id, g.id, "center", g.tabs.findIndex(function(t) { return t.id === targetTab }) + 1)
        const target = Tree.owner(tree, targetTab).tabs.find(function(t) { return t.id === targetTab })
        if (target.label) addTabToGroup(id, target.label)
        else newTabGroup([targetTab, id])
    }
    function addTabToGroup(tabId, labelId) {
        const g = Tree.owner(tree, tabId)
        if (!g || !(g.labels || []).some(function(l) { return l.id === labelId })) return
        prepare(); Tree.setTabLabel(g, tabId, labelId); sync(); changed()
    }
    function removeTabFromGroup(tabId) {
        const g = Tree.owner(tree, tabId)
        if (!g) return
        prepare(); Tree.setTabLabel(g, tabId, ""); sync(); changed()
    }
    function tabLabel(stripId, labelId) {
        const g = Tree.find(tree, stripId)
        return g && g.labels ? g.labels.find(function(l) { return l.id === labelId }) : null
    }
    function renameTabGroup(stripId, labelId, name) {
        const label = tabLabel(stripId, labelId)
        if (!label || !name.trim().length) return
        prepare(); label.name = name.trim().slice(0, 120); sync(); changed()
    }
    function setTabGroupCollapsed(stripId, labelId, collapsed) {
        const label = tabLabel(stripId, labelId)
        if (!label) return
        prepare(); label.collapsed = collapsed; sync(); changed()
    }
    function tabGroupTabs(stripId, labelId) {
        const g = Tree.find(tree, stripId)
        return g ? g.tabs.filter(function(t) { return t.label === labelId }) : []
    }
    function ungroupTabs(stripId, labelId) {
        const g = Tree.find(tree, stripId)
        if (!g) return
        prepare()
        g.tabs.forEach(function(t) { if (t.label === labelId) delete t.label })
        Tree.pruneLabels(g); sync(); changed()
    }
    function closeTabGroup(stripId, labelId) {
        tabGroupTabs(stripId, labelId).map(function(t) { return t.id }).forEach(function(id) { closeTab(id) })
    }
    // A group worth keeping becomes a collection (its papers).
    function saveTabGroupAsCollection(stripId, labelId) {
        const label = tabLabel(stripId, labelId)
        if (!label) return ""
        const id = researchStore.createCollection(label.name)
        if (!id.length) return ""
        tabGroupTabs(stripId, labelId).forEach(function(t) {
            if (!t.kind && t.source.startsWith("file:")) researchStore.setDocumentCollection(t.source, id, true)
        })
        researchStore.notify(qsTr("Saved the papers of \u201c") + label.name + qsTr("\u201d as a collection."))
        return id
    }
    // Suggested groups (AI tab organization), applied only when the reader confirms.
    function applyTabGroups(stripId, groupsToApply) {
        const g = Tree.find(tree, stripId)
        if (!g) return 0
        prepare()
        let applied = 0
        groupsToApply.forEach(function(entry) {
            const ids = entry.tabIds.filter(function(id) { return g.tabs.some(function(t) { return t.id === id }) })
            if (!ids.length) return
            const label = Tree.addLabel(g, entry.name)
            ids.forEach(function(id) { Tree.setTabLabel(g, id, label.id) })
            ++applied
        })
        sync(); changed()
        return applied
    }
    function closeActiveTab() { const g = Tree.find(tree, activeGroup); if (g && g.activeTab) closeTab(g.activeTab) }
    function relinkSource(source, candidate) {
        flush()
        const oldUrl = source.toString(), newUrl = candidate.toString()
        const list = Tree.leaves(tree)
        for (let i = 0; i < list.length; ++i)
            for (let j = 0; j < list[i].tabs.length; ++j)
                if (researchStore.sameSource(list[i].tabs[j].source, oldUrl)) list[i].tabs[j].source = newUrl
        closedTabs = closedTabs.map(function(entry) {
            const copy = Tree.clone(entry)
            if (researchStore.sameSource(copy.tab.source, oldUrl)) copy.tab.source = newUrl
            return copy
        })
        // Invalidate only affected live readers, retaining all tab IDs and positions.
        for (let i = 0; i < groups.count; ++i) {
            const view = groups.itemAt(i)
            if (researchStore.sameSource(view.reader.source, oldUrl)) view.loadedTab = ""
        }
        sync(); changed()
    }
    function openAtPage(source, page) {
        let tab = null
        const list = Tree.leaves(tree)
        for (let i = 0; i < list.length && !tab; ++i) tab = list[i].tabs.find(function(t) { return researchStore.sameSource(t.source, source) })
        if (tab) activateTab(tab.id)
        else if (!openDocument(source, {page: page, y: 0, x: 0, zoom: 1})) return
        // Reload a reused tab: its cached PDF may predate the newly verified file on disk.
        if (currentReader) {
            const zoom = tab ? tab.position.zoom || 1 : 1
            if (tab) currentReader.restore({})
            currentReader.restore({source: source, position: {page: page, y: 0, x: 0, zoom: zoom}})
        }
        changed()
    }
    function reopenClosedTab() {
        if (!closedTabs.length) return
        const entry = closedTabs[closedTabs.length - 1]
        // Off the list even when it cannot come back (its note deleted, its file gone), so it never stands in
        // front of the tabs closed before it.
        closedTabs = closedTabs.slice(0, -1)
        const previousGroup = activeGroup
        if (Tree.find(tree, entry.groupId)) activeGroup = entry.groupId
        const t = entry.tab
        let reopened = true
        if (t.kind === "home") newHomeTab()
        else if (t.kind === "web") reopened = openWeb(t.source, true, t.title)
        else if (t.kind === "note") reopened = openNote(t.noteId, true)
        else if (t.kind === "ai") reopened = openAiThread(t.threadId, true)
        else if (t.kind === "library") reopened = openLibrary(t.filter)
        else reopened = openDocument(t.source, t.position, true)
        if (!reopened) activeGroup = previousGroup
    }
    function duplicateSplit(edge) {
        const g = Tree.find(tree, activeGroup)
        if (!g || !g.activeTab) return
        prepare()
        const original = g.tabs.find(function(t) { return t.id === g.activeTab })
        // One editor per note avoids conflicting saves; the Library is one tab in the window; a chat is one tab.
        if (original.kind === "note" || original.kind === "library" || original.kind === "ai") return
        const added = Tree.group([original.kind === "home" ? Tree.homeTab()
            : original.kind === "library" ? Tree.libraryTab(original.filter)
            : original.kind === "web" ? Tree.webTab(original.source, original.title) : Tree.tab(original.source, original.position)])
        tree = Tree.split(tree, g.id, added, edge)
        activeGroup = added.id; sync(); changed(); opened()
    }
    // Move the active tab into a new split beside its group (needs another tab to stay behind).
    function moveActiveTabToSplit(edge) {
        const g = Tree.find(tree, activeGroup)
        if (!g || !g.activeTab || g.tabs.length < 2) return false
        moveTab(g.activeTab, g.id, edge)
        return true
    }
    // Cycle keyboard focus between splits in layout order.
    function focusGroup(step) {
        const list = Tree.leaves(tree)
        if (list.length < 2) return false
        const at = Math.max(0, list.findIndex(function(g) { return g.id === activeGroup }))
        activateGroup(list[(at + step + list.length) % list.length].id)
        return true
    }
    function joinAll() {
        prepare()
        const list = Tree.leaves(tree), active = Tree.find(tree, activeGroup)
        const combined = Tree.group([])
        // Named tab groups come along (each strip's tabs stay together, so its groups do too).
        let labels = []
        for (let i = 0; i < list.length; ++i) {
            combined.tabs = combined.tabs.concat(list[i].tabs)
            labels = labels.concat(list[i].labels || [])
        }
        if (labels.length) combined.labels = labels.slice(0, 64)
        Tree.tidyLabels(combined)
        combined.activeTab = active.activeTab || (combined.tabs.length ? combined.tabs[0].id : "")
        tree = combined; activeGroup = tree.id; sync(); changed()
    }
    function moveTab(id, targetId, edge, index) {
        const source = Tree.owner(tree, id), target = Tree.find(tree, targetId)
        if (!source || !target || target.kind !== "group") return
        if (source === target && edge !== "center" && source.tabs.length === 1) return
        prepare()
        const oldIndex = source.tabs.findIndex(function(t) { return t.id === id })
        const t = source.tabs.splice(oldIndex, 1)[0]
        if (source.activeTab === id) source.activeTab = source.tabs.length ? source.tabs[Math.min(oldIndex, source.tabs.length - 1)].id : ""
        if (edge === "center") {
            let at = index === undefined ? target.tabs.length : index
            if (source === target && at > oldIndex) at--
            target.tabs.splice(Math.max(0, Math.min(target.tabs.length, at)), 0, t)
            // A tab from another strip never brings a label that strip does not have.
            if (source !== target && t.label !== undefined && !(target.labels || []).some(function(l) { return l.id === t.label })) delete t.label
            Tree.keepGroupsTogether(target, id)
            target.activeTab = id; activeGroup = target.id
        } else {
            const added = Tree.group([t])
            tree = Tree.split(tree, target.id, added, edge); activeGroup = added.id
        }
        tree = Tree.prune(tree) || Tree.group([])
        sync(); changed()
    }
    // While a tab is dragged within this distance of the viewport edge, the workspace scrolls toward it.
    readonly property real autoScrollMargin: 32
    property var dragPointer: null
    function edgeSpeed(position, size) {
        if (position < autoScrollMargin) return -Math.ceil((autoScrollMargin - Math.max(0, position)) / 2)
        if (position > size - autoScrollMargin) return Math.ceil((position - (size - autoScrollMargin)) / 2)
        return 0
    }
    Timer {
        id: dragScroll
        interval: 16; repeat: true
        running: root.draggedTab.length > 0 && root.dragPointer !== null && root.visible
        onTriggered: {
            const local = root.mapFromItem(null, root.dragPointer.x, root.dragPointer.y)
            const dx = root.contentWidth > root.width ? root.edgeSpeed(local.x, root.width) : 0
            const dy = root.contentHeight > root.height ? root.edgeSpeed(local.y, root.height) : 0
            if (!dx && !dy) return
            root.contentX = Math.max(0, Math.min(root.contentWidth - root.width, root.contentX + dx))
            root.contentY = Math.max(0, Math.min(root.contentHeight - root.height, root.contentY + dy))
            // Content moved under a still pointer: refresh the drop target.
            root.dragTab(root.draggedTab, root.dragPointer.x, root.dragPointer.y)
        }
    }
    // Other places a dragged tab can go (the vertical tab list, the Library panel's collections).
    // A handler's claimDrop(id, x, y) returns a target or null; a target with a `handler` is
    // finished by handler.dropTab(id, target).
    property var dropHandlers: []
    function addDropHandler(handler) { if (dropHandlers.indexOf(handler) < 0) dropHandlers = dropHandlers.concat([handler]) }
    function removeDropHandler(handler) { dropHandlers = dropHandlers.filter(function(h) { return h !== handler }) }
    function setDropTarget(target) {
        const over = target.over || ""
        if (over !== joinCandidate) { joinCandidate = over; joinReady = false; if (over.length) joinTimer.restart(); else joinTimer.stop() }
        target.join = over.length && joinReady ? over : ""
        dropTarget = target
    }
    function dragTab(id, x, y) {
        draggedTab = id; dropTarget = null; dragPointer = Qt.point(x, y)
        for (let h = 0; h < dropHandlers.length; ++h) {
            let claimed = dropHandlers[h].claimDrop(id, x, y)
            // A conversation coming in is placed among tabs, never grouped with one or filed.
            if (claimed && incoming) claimed = claimed.handler ? null : Object.assign({}, claimed, {over: ""})
            if (claimed) { setDropTarget(claimed); return }
        }
        const local = mapFromItem(null, x, y)
        if (local.x < 0 || local.y < 0 || local.x > width || local.y > height) return
        for (let i = 0; i < groups.count; ++i) {
            const view = groups.itemAt(i), p = view.mapFromItem(null, x, y)
            if (p.x < 0 || p.y < 0 || p.x > view.width || p.y > view.height) continue
            let edge = "center", at = undefined, over = ""
            const owner = Tree.owner(tree, id)
            if (p.y < view.stripHeight) { const info = view.dropInfo(p.x, id); at = info.index; over = incoming ? "" : info.over }
            else if (p.x < view.width * .22) edge = "left"
            else if (p.x > view.width * .78) edge = "right"
            else if (p.y < view.height * .25) edge = "top"
            else if (p.y > view.height * .75) edge = "bottom"
            // Over another strip's page: the tab goes to the end of that strip; over its own page, nowhere.
            else if (owner && owner.id === view.groupId) break
            else at = view.groupData.tabs.length
            if (owner && owner.id === view.groupId && owner.tabs.length === 1 && edge !== "center") return
            setDropTarget({group: view.groupId, edge: edge, index: at, over: over})
            break
        }
    }
    function finishDrag(cancelled) {
        const id = draggedTab, target = dropTarget, chat = incoming
        draggedTab = ""; dropTarget = null; dragPointer = null; dragTitle = ""; incoming = null
        joinTimer.stop(); joinCandidate = ""; joinReady = false
        if (cancelled || !target) return
        if (chat) Qt.callLater(function() { root.placeChat(chat.threadId, target) })
        else if (target.handler) Qt.callLater(function() { target.handler.dropTab(id, target) })
        else if (target.join) Qt.callLater(function() { root.joinTabs(id, target.join) })
        else Qt.callLater(function() { root.moveTab(id, target.group, target.edge, target.index) })
    }
    // A conversation dragged from the AI panel (x, y in the window): it goes where a dragged tab would (a split
    // beside a strip, or among its tabs) and opens there in a chat tab; over Home, in a new tab. One already in a
    // tab moves that tab. Ended by finishDrag.
    function dragChat(threadId, title, x, y) {
        if (!enabled) return
        dragTitle = title
        if (!visible) {
            incoming = {threadId: threadId}; draggedTab = "incoming"; dragPointer = Qt.point(x, y)
            const p = homeArea && homeArea.visible ? homeArea.mapFromItem(null, x, y) : Qt.point(-1, -1)
            dropTarget = p.x >= 0 && p.y >= 0 && p.x <= homeArea.width && p.y <= homeArea.height ? {home: true} : null
            return
        }
        const open = aiTabOf(threadId)
        incoming = open ? null : {threadId: threadId}
        dragTab(open ? open.id : "incoming", x, y)
    }
    function placeChat(threadId, target) {
        if (target.home) { openAiThread(threadId, true); return }
        // Opened in a tab meanwhile: that tab goes there.
        const open = aiTabOf(threadId)
        if (open) { moveTab(open.id, target.group, target.edge, target.index); return }
        const g = Tree.find(tree, target.group), saved = researchStore.aiThread(threadId)
        if (!g || g.kind !== "group" || !saved.id) return
        prepare()
        const t = Tree.aiTab(threadId, saved.title)
        if (target.edge === "center") {
            const at = target.index === undefined ? g.tabs.length : target.index
            g.tabs.splice(Math.max(0, Math.min(g.tabs.length, at)), 0, t)
            Tree.keepGroupsTogether(g, t.id)
            g.activeTab = t.id; activeGroup = g.id
        } else {
            const added = Tree.group([t])
            tree = Tree.split(tree, g.id, added, target.edge); activeGroup = added.id
        }
        sync(); changed(); opened()
    }
    // The dragged tab follows the pointer, above everything.
    Rectangle {
        id: dragGhost
        objectName: "dragGhost"
        parent: root.Window.window ? root.Window.window.contentItem : root
        visible: root.draggedTab.length > 0 && root.dragPointer !== null && root.dragTitle.length > 0
        readonly property point at: visible ? parent.mapFromItem(null, root.dragPointer.x, root.dragPointer.y) : Qt.point(0, 0)
        z: 1000
        x: at.x - 40; y: at.y - height / 2
        width: 160; height: Theme.barHeight - 8
        radius: Theme.radius
        color: Theme.content
        border.color: root.dropTarget && root.dropTarget.join ? Theme.accent : Theme.border
        opacity: .96
        Label {
            anchors.fill: parent; anchors.leftMargin: 12; anchors.rightMargin: 12
            verticalAlignment: Text.AlignVCenter
            text: root.dragTitle; elide: Text.ElideRight
            font.pixelSize: Theme.fontSmall; font.weight: Font.Medium
        }
        Label {
            visible: !!root.dropTarget && !!root.dropTarget.join
            anchors.top: parent.bottom; anchors.topMargin: 3; anchors.horizontalCenter: parent.horizontalCenter
            text: qsTr("Group")
            font.pixelSize: Theme.fontCaption; font.weight: Font.DemiBold; color: Theme.accent
        }
    }
    // passage: a place cited by an AI answer (a slower move and a longer light; see PdfCanvas).
    function reveal(source, page, region, passage) {
        let t = null
        const list = Tree.leaves(tree)
        // Prefer the current copy when a PDF is open in more than one split.
        const active = Tree.find(tree, activeGroup)
        if (active) t = active.tabs.find(function(tab) { return tab.id === active.activeTab && researchStore.sameSource(tab.source, source) })
        for (let i = 0; i < list.length && !t; ++i) t = list[i].tabs.find(function(t) { return researchStore.sameSource(t.source, source) })
        if (t) activateTab(t.id)
        else {
            if (!openDocument(source, {page: 0, y: 0, x: 0, zoom: 1})) return
            const g = Tree.find(tree, activeGroup)
            t = g.tabs.find(function(tab) { return tab.id === g.activeTab })
        }
        const tabId = t.id, sourceUrl = source.toString()
        Qt.callLater(function() {
            // Bind deferred work to its source/tab, not whichever reader is active later.
            const g = Tree.owner(root.tree, tabId)
            if (!g || g.activeTab !== tabId) return
            const view = root.groupView(g.id)
            if (!view || view.loadedTab !== tabId || !researchStore.sameSource(view.reader.source, sourceUrl)) return
            view.reader.reveal(source, page, region, passage)
        })
    }
    onContentWidthChanged: if (!syncing) Qt.callLater(place, false)
    onContentHeightChanged: if (!syncing) Qt.callLater(place, false)
    Component.onCompleted: sync()
    Repeater {
        id: groups
        model: groupRows
        delegate: DocumentGroup {
            required property string encoded
            required property real gx
            required property real gy
            required property real gw
            required property real gh
            x: gx; y: gy; width: gw; height: gh
            controller: root
            groupData: JSON.parse(encoded)
        }
    }
    Repeater {
        model: handleRows
        delegate: Rectangle {
            required property var model
            objectName: "splitHandle-" + model.nodeId
            x: model.x; y: model.y; width: model.width; height: model.height
            z: 2
            color: resize.containsMouse || resize.pressed ? Theme.border : Theme.separator
            MouseArea {
                id: resize
                // A 1px edge with room to grab on both sides.
                anchors.fill: parent
                anchors.leftMargin: model.horizontal ? -3 : 0; anchors.rightMargin: model.horizontal ? -3 : 0
                anchors.topMargin: model.horizontal ? 0 : -3; anchors.bottomMargin: model.horizontal ? 0 : -3
                hoverEnabled: true
                cursorShape: model.horizontal ? Qt.SplitHCursor : Qt.SplitVCursor
                property real origin
                property real ratio
                onPressed: function(mouse) {
                    const p = mapToItem(root.contentItem, mouse.x, mouse.y)
                    origin = model.horizontal ? p.x : p.y
                    ratio = Tree.find(root.tree, model.nodeId).ratio
                    root.prepare()
                }
                onPositionChanged: function(mouse) {
                    if (!pressed) return
                    const p = mapToItem(root.contentItem, mouse.x, mouse.y)
                    Tree.find(root.tree, model.nodeId).ratio = Math.max(.01, Math.min(.99, ratio + ((model.horizontal ? p.x : p.y) - origin) / model.span))
                    // While dragging only the splits move (place without rebuilding them or the tab lists).
                    root.place(false)
                }
                onReleased: { root.sync(); root.changed() }
            }
        }
    }
}
