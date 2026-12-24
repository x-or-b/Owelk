import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Dialogs
import Owelk.Ui
import "Platform.js" as Platform
import "Shortcuts.js" as Shortcuts

Rectangle {
    id: root
    property int paneIndex: 0
    property bool isActive: false
    property bool managed: false
    // Focus mode: the toolbar goes; its keys still work.
    property bool chromeHidden: false
    property alias source: canvas.source
    property alias pdfDocument: canvas.document
    property alias pdfCanvas: canvas
    readonly property bool pdfReady: canvas.ready
    readonly property int currentPage: canvas.currentPage
    readonly property int pageCount: canvas.pageCount
    property alias selectedText: canvas.selectedText
    property var sourceToReveal: null
    property var codeLinks: []
    readonly property var githubLinks: codeLinks.filter(function(url) { return url.indexOf("https://github.com/") === 0 })
    property int codeRequest: -1
    onSourceChanged: { codeLinks = []; codeRequest = -1; codeScan.restart() }
    onPdfReadyChanged: if (pdfReady) codeScan.restart()
    Timer {
        id: codeScan; interval: 200
        onTriggered: if (root.pdfReady) root.codeRequest = researchStore.references.codeLinks(root.source)
    }
    Connections {
        target: researchStore.references
        function onCodeLinksFound(request, links) { if (request === root.codeRequest) root.codeLinks = links }
    }
    Menu {
        id: codeMenu
        objectName: "readerCodeMenu"
        Instantiator {
            model: root.codeLinks
            delegate: MenuItem {
                required property string modelData
                text: modelData.replace(/^https:\/\//, "")
                // In an Owelk web tab, as the paper's own links are (one standing alone goes to the browser).
                onTriggered: if (root.managed) root.linkRequested(modelData); else Qt.openUrlExternally(modelData)
            }
            onObjectAdded: function(index, object) { codeMenu.insertItem(index, object) }
            onObjectRemoved: function(index, object) { codeMenu.removeItem(object) }
        }
        // Under the links, for each repository on GitHub (named when there are several).
        Instantiator {
            model: root.githubLinks
            delegate: MenuItem {
                required property string modelData
                objectName: "explainCode"
                text: qsTr("Explain Code with AI") + (root.githubLinks.length > 1 ? " · " + modelData.split("/").slice(3).join("/") : "")
                onTriggered: root.explainCode(modelData)
            }
            onObjectAdded: function(index, object) { codeMenu.addItem(object) }
            onObjectRemoved: function(index, object) { codeMenu.removeItem(object) }
        }
    }
    property bool searchVisible: false
    readonly property bool annotationDirty: annotationEditor.visible || annotationEditor.saving
    property bool applyHighlightOnColor: false
    // Which ink the color popup changes: "highlight" or "draw".
    property string inkTarget: "highlight"
    function chooseHighlightColor(item, apply) { chooseInk(item, "highlight", apply) }
    function chooseInk(item, target, apply) {
        inkTarget = target
        applyHighlightOnColor = apply
        const p = item.mapToItem(root, 0, item.height)
        colors.x = Math.max(4, Math.min(root.width - colors.width - 4, p.x))
        colors.y = Math.max(4, Math.min(root.height - colors.height - 4, p.y))
        colors.open()
    }
    function setTool(tool) {
        activated(); canvas.captureMode = false
        if (tool === "comment" && canvas.selectedAnchor) { addComment(); return }
        if (canvas.tool === tool) canvas.endTool()
        else canvas.tool = tool
        canvas.clearSelection()
    }
    // One click highlights the selection, or turns the highlight tool on, in the current color.
    function useHighlight() {
        activated(); canvas.captureMode = false
        if (canvas.tool === "highlight") canvas.tool = ""
        else if (canvas.selectedAnchor) canvas.highlightSelection()
        else { canvas.tool = "highlight"; canvas.clearSelection() }
    }
    function addComment() {
        if (!canvas.selectedAnchor) return
        activated()
        if (annotationList) annotationList.beginDraft({page: canvas.selectedAnchor.page, selection: canvas.selectedAnchor})
        else annotationEditor.begin(canvas, {kind:"comment",page:canvas.selectedAnchor.page}, canvas.selectedAnchor)
    }
    // The Annotations list of the Document panel, while it shows this paper (the panel sets it): new
    // comments are written there instead of in a dialog.
    property var annotationList: null
    // The toolbar button opens and closes that list.
    signal annotationsToggled()
    // Asks which annotations to print first; a paper that cannot print yet goes straight on to the reason.
    function printDocument() {
        if (researchStore.printing || !canvas.documentFingerprint.length) { sendToPrinter([]); return }
        printOptions.active = true
        printOptions.item.begin(canvas.savedHighlights)
    }
    function sendToPrinter(without) { researchStore.printDocument(canvas.source, canvas.documentFingerprint, canvas.pageCount, without) }
    // What the ⋯ menu and the code button do, for the command palette too.
    function exportAnnotated() { if (canvas.documentFingerprint.length) annotatedFile.open() }
    function exportMarkdown() { markdownFolder.open() }
    function showDetails() { paperDetails.active = true; paperDetails.item.begin(root.source) }
    // Under the code button, or (its toolbar hidden in Focus Mode) where the pointer is.
    function showCodeLinks() {
        if (!codeLinks.length) return
        if (codeButton.visible) codeMenu.popup(codeButton, 0, codeButton.height)
        else codeMenu.popup()
    }
    signal activated()
    signal changed()
    signal documentAboutToOpen()
    signal documentOpened()
    signal fileChosen(url source)
    color: Theme.pdfBackdrop

    function chooseFile() { fileDialog.open() }
    function cancelReveal() { revealTimer.stop(); sourceToReveal = null }
    function openFile(url, position) {
        if (!researchStore.rememberDocument(url)) return false
        cancelReveal()
        documentAboutToOpen()
        hideSearch()
        canvas.openFile(url, position || researchStore.readingPosition(url))
        activated()
        changed()
        documentOpened()
        return true
    }
    function restore(state) {
        cancelReveal()
        hideSearch()
        // Each tab keeps its own pinned cards.
        canvas.pinTab = state && state.id ? state.id : ""
        if (state && state.source) canvas.openFile(state.source, state.position)
        else canvas.openFile("", {page: 0, y: 0, x: 0, zoom: 1})
    }
    function state() {
        return {source: source.toString(), position: canvas.position()}
    }
    function find() {
        if (!canvas.ready) return
        activated()
        searchVisible = true
        Qt.callLater(function() { searchField.forceActiveFocus(); searchField.selectAll() })
    }
    function hideSearch() {
        searchDelay.stop()
        searchField.clear()
        canvas.searchString = ""
        searchVisible = false
        canvas.forceActiveFocus()
    }
    function zoom(multiplier) { canvas.zoom(multiplier) }
    function fitWidth() { canvas.fitWidth() }
    function fitPage() { canvas.fitPage() }
    // From the outline, thumbnails and the like: Back returns to where the reader was.
    function jumpToPage(page, y) { activated(); canvas.jumpRemembering(page, y || 0, 0) }
    readonly property bool canGoBack: canvas.backStack.length > 0
    readonly property bool canGoForward: canvas.forwardStack.length > 0
    function goBack() { return canvas.goBack() }
    function goForward() { return canvas.goForward() }
    // Web links in a PDF open in an app tab when the pane is in a tab group.
    signal linkRequested(url url)
    // AI help: a page translated, or something attached to the AI conversation to ask about (a chat tab beside
    // this paper, else the one open in the AI panel, else a new one about this paper; see DocumentWorkspace.readerAsked).
    signal aiRequested(var spec)
    function translatePage() {
        activated()
        const page = canvas.currentPage
        // A page translation stands alone (the next page follows from the AI panel).
        aiRequested({action: "translate", scope: "page", source: source, page: page, fresh: true, label: "Translate page " + (page + 1)})
    }
    // The paper's code explained beside it: Owelk reads the repository's README and main files from GitHub, then asks.
    // Several repositories: the menu asks which.
    function explainCode(url) {
        if (!url && githubLinks.length !== 1) { showCodeLinks(); return }
        activated()
        aiRequested({action: "code", scope: "paper", source: source, page: 0, repository: url || githubLinks[0], label: "Explain Code"})
    }
    function selectionPage() {
        const anchor = canvas.selectedAnchor
        return anchor ? (anchor.segments ? anchor.segments[0].page : anchor.page) : canvas.currentPage
    }
    // Gloss: the selected word explained as used here, or the passage translated, beside the selection.
    function glossSelection() {
        if (!canvas.selectedText.length || !canvas.selectedAnchor) return
        activated()
        const end = canvas.selectedAnchor
        gloss.anchor = {page: end.page, x: end.to.x, y: end.to.y}
        // Where it is, for keeping a word (☆): the first page's part of the selection, in PDF points.
        const first = end.segments ? end.segments[0] : end
        gloss.show({source: source, page: selectionPage(), text: canvas.selectedText, from: first.from, to: first.to})
    }
    function askAboutSelection() {
        if (!canvas.selectedText.length) return
        activated()
        aiRequested({attach: true, source: source, page: selectionPage(), selection: canvas.selectedText})
    }
    // A highlight or comment on words: the words and the comment join the conversation; a reading guide's mark goes
    // to the chat that made it (AiController.attachText). What is sent to the AI is in English, as the rest.
    function askAboutMark(mark) {
        if (!mark || !mark.text) return
        activated()
        const lines = ["Marked on page " + (mark.page + 1) + ": " + mark.text]
        if (mark.body) lines.push((mark.aiOrigin ? "Comment written by you (the AI) in the reading guide: " : "My comment on it: ") + mark.body)
        aiRequested({attach: true, source: source, page: mark.page, selection: lines.join("\n\n"), origin: mark.aiOrigin || ""})
    }
    // A figure, table, algorithm or equation (ReferenceFinder): its image, named, joins the conversation.
    function askAboutObject(target) {
        activated()
        const size = canvas.pagePoints(target.page)
        aiRequested({attach: true, source: source, page: target.page, label: target.label,
                     region: Qt.rect(target.x / size.width, target.y / size.height, target.width / size.width, target.height / size.height)})
    }
    function copySelection() { canvas.copySelection() }
    function highlightSelection() { canvas.highlightSelection() }
    // A region of the page for the AI: dragged out once, then attached as a picture (nothing is saved).
    function startCapture() { if (canvas.ready) { activated(); if (!canvas.toolResting) canvas.endTool(); canvas.captureMode = true } }
    readonly property bool capturing: canvas.captureMode
    function reveal(url, page, region, passage) {
        cancelReveal()
        if (!researchStore.sameSource(source, url)) {
            // Managed readers belong to a tab: never replace its PDF behind the controller's back.
            if (managed || !openFile(url, {page: page, y: Math.max(0, region.y - .08), x: 0, zoom: 1})) return
        }
        hideSearch()
        sourceToReveal = {source: url.toString(), page: page, region: region, passage: !!passage}
        revealTimer.restart()
    }

    Timer {
        id: revealTimer
        interval: 180
        repeat: true
        onTriggered: {
            if (!root.sourceToReveal || canvas.error.length
                || !researchStore.sameSource(root.sourceToReveal.source, canvas.source)) { root.cancelReveal(); return }
            if (canvas.ready && !canvas.restoring) {
                canvas.showSource(root.sourceToReveal.page, root.sourceToReveal.region, root.sourceToReveal.passage)
                root.sourceToReveal = null
                stop()
            }
        }
    }

    FileDialog {
        id: fileDialog
        title: qsTr("Open PDF")
        nameFilters: ["PDF documents (*.pdf)"]
        onAccepted: { if (root.managed) root.fileChosen(selectedFile); else root.openFile(selectedFile) }
    }
    AnnotationColors {
        id: colors
        objectName: "selectionColors"
        parent: root
        selectedColor: root.inkTarget === "draw" ? canvas.drawColor : canvas.markColor
        onChosen: function(color) {
            canvas.captureMode = false
            if (root.inkTarget === "draw") {
                canvas.drawColor = color
                researchStore.setSetting("drawColor", color)
                canvas.tool = "draw"; canvas.clearSelection()
                return
            }
            canvas.markColor = color
            researchStore.setSetting("highlightColor", color)
            if (root.applyHighlightOnColor) canvas.highlightSelection()
            else canvas.tool = "highlight"
        }
    }
    AnnotationEditor { id: annotationEditor }
    // Apple Pencil (iPadOS): a squeeze, or a double tap set to show a palette, brings the Pencil's tools where it is;
    // a double tap set to switch tools goes back to the last one, and one set to the eraser takes it up (and puts it
    // down again). Only the reader in front answers.
    PencilPalette {
        id: pencilPalette
        parent: root
        tool: canvas.tool
        markColor: canvas.markColor
        drawColor: canvas.drawColor
        onToolChosen: function(tool) { root.activated(); canvas.captureMode = false; canvas.clearSelection(); canvas.tool = tool }
        onInkChosen: function(tool, color) {
            root.activated(); canvas.captureMode = false
            if (tool === "draw") { canvas.drawColor = color; researchStore.setSetting("drawColor", color) }
            else { canvas.markColor = color; researchStore.setSetting("highlightColor", color) }
            canvas.clearSelection(); canvas.tool = tool
        }
    }
    function pencilGesture(action, position, hovering) {
        if (!canvas.ready) return
        if (action === "previous") canvas.tool = canvas.previousPencilTool
        else if (action === "eraser") canvas.tool = canvas.tool === "erase" ? canvas.previousPencilTool : "erase"
        else if (action === "palette" || action === "colors" || action === "ink")
            pencilPalette.showAt(hovering ? root.mapFromItem(null, position.x, position.y) : Qt.point(root.width / 2, root.height / 3))
    }
    Connections {
        target: Pencil
        enabled: root.isActive && root.visible
        function onSqueezed(position, hovering) { root.pencilGesture(Pencil.squeezeAction, position, hovering) }
        function onTapped(position, hovering) { root.pencilGesture(Pencil.tapAction, position, hovering) }
    }
    // Right-click: only what applies there. With a selection; on a figure, table, algorithm or equation
    // (found while the button is down, ReferenceFinder::objectAt); elsewhere on the page.
    property int contextPage: 0
    property var contextObject: null
    property int objectRequest: -1
    property bool objectAnswered: false
    property var pendingContext: null
    function prepareContext(page, pagePoint) {
        contextPage = page
        contextObject = null
        objectAnswered = !!canvas.selectedText
        objectRequest = objectAnswered ? -1 : researchStore.references.objectAt(source, page, pagePoint)
    }
    function openContext(position, page, pagePoint) {
        activated()
        if (page !== contextPage || objectRequest < 0 && !objectAnswered) prepareContext(page, pagePoint)
        pendingContext = position
        if (objectAnswered) showContext()
        else contextWait.restart()
    }
    function showContext() {
        contextWait.stop()
        const at = pendingContext
        pendingContext = null
        objectRequest = -1
        if (!at) return
        const menu = canvas.selectedText ? selectionMenu : contextObject ? objectMenu : pageMenu
        menu.popup(canvas, at.x, at.y)
        objectAnswered = false
    }
    // Finding the object takes a moment; the menu opens without it after this.
    Timer { id: contextWait; interval: 250; onTriggered: root.showContext() }
    Connections {
        target: researchStore.references
        function onObjectFound(request, target) {
            if (request !== root.objectRequest) return
            root.contextObject = target.page !== undefined ? target : null
            root.objectAnswered = true
            if (root.pendingContext) root.showContext()
        }
    }
    Menu {
        id: selectionMenu
        objectName: "selectionContextMenu"
        MenuItem { objectName: "selectionCopy"; text: qsTr("Copy"); onTriggered: canvas.copySelection() }
        MenuItem { text: qsTr("Highlight…"); enabled: !!canvas.selectedAnchor; onTriggered: root.chooseHighlightColor(pageField, true) }
        MenuItem { text: qsTr("Add Comment…"); enabled: !!canvas.selectedAnchor; onTriggered: root.addComment() }
        MenuSeparator {}
        MenuItem { objectName: "menuGloss"; text: qsTr("Gloss"); onTriggered: root.glossSelection() }
        MenuItem { objectName: "menuAskSelection"; text: qsTr("Ask AI about Selection"); onTriggered: root.askAboutSelection() }
    }
    Menu {
        id: objectMenu
        objectName: "objectContextMenu"
        MenuItem {
            objectName: "menuAskObject"
            text: root.contextObject ? qsTr("Ask AI about ") + root.contextObject.label : ""
            onTriggered: root.askAboutObject(root.contextObject)
        }
        MenuSeparator {}
        MenuItem { text: qsTr("Mark Region"); onTriggered: root.setTool("area") }
    }
    Menu {
        id: pageMenu
        objectName: "pageContextMenu"
        MenuItem { objectName: "menuTranslatePage"; text: qsTr("Translate This Page with AI"); onTriggered: root.translatePage() }
        MenuSeparator {}
        MenuItem { text: qsTr("Select All on Page"); onTriggered: canvas.selectPage(root.contextPage) }
        MenuItem { text: qsTr("Mark Region"); onTriggered: root.setTool("area") }
    }
    Loader { id: followAuthor; active: false; sourceComponent: FollowAuthorDialog { onSearchRequested: researchStore.forYou.manageFollowing() } }
    Loader { id: paperDetails; active: false; sourceComponent: PaperDetailsDialog {} }
    Loader { id: printOptions; active: false; sourceComponent: PrintOptionsDialog { onPrintRequested: function(without) { root.sendToPrinter(without) } } }
    FileDialog {
        id: annotatedFile
        title: qsTr("Save a copy with annotations")
        fileMode: FileDialog.SaveFile
        defaultSuffix: "pdf"
        nameFilters: ["PDF (*.pdf)"]
        currentFile: researchStore.fileUrl(researchStore.localPath(root.source).replace(/\.pdf$/i, "") + qsTr(" (annotated).pdf"))
        onAccepted: researchStore.exportAnnotatedPdf(root.source, canvas.documentFingerprint, researchStore.localPath(selectedFile))
    }
    FolderDialog {
        id: markdownFolder
        title: qsTr("Export annotations as Markdown to…")
        onAccepted: researchStore.exportPaperMarkdown(root.source, researchStore.localPath(selectedFolder))
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        Rectangle {
            visible: !root.managed
            Layout.fillWidth: true
            Layout.preferredHeight: visible ? Theme.barHeight + 8 : 0
            color: Theme.content
            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: 12
                anchors.rightMargin: 10
                spacing: 8
                Label {
                    text: root.paneIndex === 0 ? "A" : "B"
                    color: Theme.textSecondary
                    font.bold: true
                    font.pixelSize: Theme.fontSmall
                }
                Label {
                    Layout.fillWidth: true
                    text: root.source.toString().length ? (researchStore.documentsRevision, researchStore.displayName(root.source)) : qsTr("No document")
                    elide: Text.ElideMiddle
                    color: Theme.text
                    font.weight: Font.Medium
                }
                Button { text: qsTr("Open"); onClicked: root.chooseFile() }
            }
        }

        Rectangle {
            visible: canvas.ready && !root.chromeHidden
            Layout.fillWidth: true
            id: readerToolbar
            objectName: "readerToolbar"
            // Room for the annotation tools beside the page controls.
            readonly property bool wide: width >= 652
            Layout.preferredHeight: visible ? Theme.barHeight : 0
            color: Theme.window
            Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: Theme.separator }
            // Zoom on the left; the page in the middle: < 3 / 15 >.
            Row {
                anchors.left: parent.left; anchors.leftMargin: 4; anchors.verticalCenter: parent.verticalCenter
                IconButton { icon.name: "minus"; description: qsTr("Zoom out · ") + Platform.keys("Ctrl+-"); onClicked:{root.activated();canvas.zoom(1/1.2)} }
                // The zoom readout fits a whole page (Fit Width stays in the View menu and the command palette).
                ToolButton {
                    id: zoomReadout
                    objectName: "zoomReadout"
                    height:Theme.controlHeightSmall; width:Math.max(implicitWidth, Theme.fontBody * 4.5); hoverEnabled:true
                    text: canvas.fitMode === "page" && !canvas.pinching ? qsTr("Page") : Math.round(canvas.shownZoom * 100) + "%"
                    onClicked: { root.activated(); canvas.fitPage() }
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Fit Page")
                }
                IconButton { icon.name: "add"; description: qsTr("Zoom in · ") + Platform.keys("Ctrl+Plus"); onClicked:{root.activated();canvas.zoom(1.2)} }
            }
            RowLayout {
                objectName: "pageControls"
                anchors.centerIn: parent
                spacing: 3
                IconButton {
                    objectName: "previousPage"; icon.name: "back"; implicitWidth: 24
                    description: qsTr("Previous page") + (root.keysFor("previousPage").length ? " · " + Platform.keys(root.keysFor("previousPage")) : ""); enabled: canvas.currentPage > 0
                    onClicked: { root.activated(); canvas.previousPage() }
                }
                TextField {
                    id: pageField
                    Layout.preferredWidth: Theme.fontBody * 3; Layout.preferredHeight: Theme.controlHeightSmall
                    horizontalAlignment: Text.AlignHCenter
                    text: (canvas.currentPage + 1).toString()
                    onActiveFocusChanged: if (activeFocus) root.activated()
                    validator: IntValidator { bottom: 1; top: Math.max(1, canvas.pageCount) }
                    onAccepted: {
                        canvas.jump(Number(text) - 1, 0, 0)
                        focus = false
                    }
                }
                Label { text: "/ " + canvas.pageCount; color: Theme.textTertiary }
                IconButton {
                    objectName: "nextPage"; icon.name: "forward"; implicitWidth: 24
                    description: qsTr("Next page") + (root.keysFor("nextPage").length ? " · " + Platform.keys(root.keysFor("nextPage")) : ""); enabled: canvas.currentPage < canvas.pageCount - 1
                    onClicked: { root.activated(); canvas.nextPage() }
                }
            }
            // Annotation tools, then the paper's code links (only when it names a repository), the Annotations
            // list and the favorite star, then everything else (find, print, export) behind ⋯.
            // Highlight and Draw keep their own colors; the narrow arrow next to each picks one.
            Row {
                anchors.right:parent.right;anchors.rightMargin:4;anchors.verticalCenter:parent.verticalCenter
                spacing: 2
                // A touch screen has no ⌘Z: undo and redo for this paper's marks (an eraser's swipe is one step).
                IconButton {
                    objectName: "undoButton"
                    visible: Theme.touch
                    icon.name: "undo"; description: qsTr("Undo")
                    enabled: canvas.ready && (researchStore.historyRevision, researchStore.canUndo(root.source))
                    onClicked: { root.activated(); researchStore.undo(root.source) }
                }
                IconButton {
                    objectName: "redoButton"
                    visible: Theme.touch
                    icon.name: "redo"; description: qsTr("Redo")
                    enabled: canvas.ready && (researchStore.historyRevision, researchStore.canRedo(root.source))
                    onClicked: { root.activated(); researchStore.redo(root.source) }
                }
                Rectangle { visible: Theme.touch; width: 1; height: 16; anchors.verticalCenter: parent.verticalCenter; color: Theme.border }
                Row {
                    objectName: "annotationTools"
                    visible: readerToolbar.wide
                    // Inks first (pen, highlight: right-click for color), then writing (comment, text), then image
                    // and a marked region (a figure, a table, an equation).
                    IconButton {
                        id: drawTool
                        objectName:"drawTool";icon.name: "draw";swatch:canvas.drawColor;checked:canvas.tool==="draw"
                        description: qsTr("Draw")
                        onClicked: root.setTool("draw")
                        ContextTap { onRequested: root.chooseInk(drawTool, "draw", false) }
                    }
                    IconButton {
                        id: highlightTool
                        objectName:"highlightTool";icon.name: "highlight";swatch:canvas.markColor;checked:canvas.tool==="highlight"
                        description: qsTr("Highlight")
                        onClicked: root.useHighlight()
                        ContextTap { onRequested: root.chooseInk(highlightTool, "highlight", !!canvas.selectedAnchor) }
                    }
                    IconButton { objectName:"eraseTool";icon.name: "erase";checked:canvas.tool==="erase";description: qsTr("Eraser");onClicked:root.setTool("erase") }
                    IconButton { objectName:"commentTool";icon.name: "comment";checked:canvas.tool==="comment";description: qsTr("Comment");onClicked:root.setTool("comment") }
                    IconButton { objectName:"textTool";icon.name: "text";checked:canvas.tool==="text";description: qsTr("Text box");onClicked:root.setTool("text") }
                    IconButton { objectName:"imageTool";icon.name: "image";checked:canvas.tool==="image";description: qsTr("Image");onClicked:root.setTool("image") }
                    IconButton { objectName:"areaTool";icon.name: "area";checked:canvas.tool==="area";description: qsTr("Mark region");onClicked:root.setTool("area") }
                }
                Rectangle { visible: readerToolbar.wide; width: 1; height: 16; anchors.verticalCenter: parent.verticalCenter; color: Theme.border }
                IconButton {
                    id: codeButton; objectName: "readerCodeButton"
                    visible: root.codeLinks.length > 0
                    icon.name: "external"; description: qsTr("Code links")
                    onClicked: codeMenu.popup(codeButton, 0, height)
                }
                IconButton { objectName:"annotationsButton";icon.name: "annotations";checked:root.annotationList !== null;description: qsTr("Annotations");onClicked:root.annotationsToggled() }
                IconButton {
                    objectName: "readerFavoriteButton"
                    readonly property bool favorite: (researchStore.documentsRevision, !!researchStore.documentDetails(root.source).favorite)
                    icon.name: "star"
                    fill: favorite ? Theme.favorite : "transparent"
                    description: favorite ? qsTr("Remove from Favorites") : qsTr("Add to Favorites")
                    onClicked: { root.activated(); researchStore.setFavorite(root.source, !favorite) }
                }
                Rectangle { width: 1; height: 16; anchors.verticalCenter: parent.verticalCenter; color: Theme.border }
                IconButton { icon.name: "more";
                    objectName: "readerMoreButton"
                    description: qsTr("More")
                    onClicked: moreMenu.popup(this, 0, height)
                    Menu {
                        id: moreMenu
                        objectName: "readerMoreMenu"
                        // Narrow panes: the annotation tools move here.
                        MenuItem { visible:!readerToolbar.wide;height:visible?implicitHeight:0;text:qsTr("Draw");onTriggered:root.setTool("draw") }
                        MenuItem { visible:!readerToolbar.wide;height:visible?implicitHeight:0;text:qsTr("Highlight");onTriggered:root.useHighlight() }
                        MenuItem { visible:!readerToolbar.wide;height:visible?implicitHeight:0;text:qsTr("Eraser");onTriggered:root.setTool("erase") }
                        MenuItem { visible:!readerToolbar.wide;height:visible?implicitHeight:0;text:qsTr("Comment");onTriggered:root.setTool("comment") }
                        MenuItem { visible:!readerToolbar.wide;height:visible?implicitHeight:0;text:qsTr("Text Box");onTriggered:root.setTool("text") }
                        MenuItem { visible:!readerToolbar.wide;height:visible?implicitHeight:0;text:qsTr("Image");onTriggered:root.setTool("image") }
                        MenuItem { visible:!readerToolbar.wide;height:visible?implicitHeight:0;text:qsTr("Mark Region");onTriggered:root.setTool("area") }
                        MenuSeparator { visible:!readerToolbar.wide;height:visible?implicitHeight:0 }
                        MenuItem { objectName: "readerCodeOption"; text: qsTr("Code links"); enabled: root.codeLinks.length > 0; onTriggered: root.showCodeLinks() }
                        MenuItem { text:qsTr("Find in Document · ") + Platform.keys("Ctrl+F");onTriggered:root.find() }
                        MenuItem { objectName:"printOption";text:qsTr("Print…");onTriggered:root.printDocument() }
                        MenuItem { objectName:"exportAnnotatedOption";text:qsTr("Export Annotated PDF…");visible:researchStore.canExportAnnotatedPdf();height:visible?implicitHeight:0;enabled:canvas.documentFingerprint.length>0;onTriggered:root.exportAnnotated() }
                        MenuItem { objectName:"exportMarkdownOption";text:qsTr("Export Annotations as Markdown…");onTriggered:root.exportMarkdown() }
                        MenuSeparator {}
                        MenuItem {
                            objectName: "readerReadStateOption"
                            readonly property bool read: (researchStore.documentsRevision, researchStore.documentDetails(root.source).readingState === "read")
                            text: read ? qsTr("Mark Paper as Unread") : qsTr("Mark Paper as Read")
                            onTriggered: researchStore.setReadingState(root.source, read ? "unread" : "read")
                        }
                        MenuItem { objectName:"paperDetailsOption";text:qsTr("Paper Details…");onTriggered:root.showDetails() }
                        // This paper's authors from OpenAlex, to follow in For You.
                        MenuItem {
                            objectName: "readerFollowAuthorOption"
                            text: qsTr("Follow Author…")
                            onTriggered: {
                                const details = researchStore.documentDetails(root.source)
                                followAuthor.active = true
                                followAuthor.item.begin({title: details.title || researchStore.displayName(root.source), doi: details.doi || "", arxiv: details.arxiv || ""})
                            }
                        }
                    }
                }
            }
        }

        RowLayout {
            objectName: "searchBar"
            visible: canvas.ready && root.searchVisible
            Layout.fillWidth: true
            Layout.leftMargin: 8
            Layout.rightMargin: 8
            Layout.topMargin: visible ? 6 : 0
            Layout.bottomMargin: visible ? 6 : 0
            spacing: 4
            TextField {
                id: searchField
                objectName: "searchField"
                Layout.fillWidth: true
                placeholderText: qsTr("Find in document")
                selectByMouse: true
                onTextEdited: searchDelay.restart()
                onActiveFocusChanged: if (activeFocus) root.activated()
                onAccepted: {
                    searchDelay.stop()
                    if (canvas.searchString !== text) canvas.searchString = text
                    else canvas.nextMatch(1)
                }
                Keys.onEscapePressed: root.hideSearch()
            }
            Label {
                text: canvas.searchString.length ? (canvas.matchCount ? (canvas.currentMatch + 1) + "/" + canvas.matchCount : "0") : ""
                color: Theme.textTertiary
            }
            IconButton { icon.name: "up"; description: qsTr("Previous match · ") + Platform.keys("Shift+Return"); enabled: canvas.matchCount > 0; onClicked: canvas.nextMatch(-1) }
            IconButton { icon.name: "down"; description: qsTr("Next match · ") + Platform.keys("Return"); enabled: canvas.matchCount > 0; onClicked: canvas.nextMatch(1) }
            IconButton { icon.name: "close"; description: qsTr("Close search · Esc"); onClicked: root.hideSearch() }
        }

        // A PDF attached to an AI chat from elsewhere is not in the Library (its list, Owelk's copies, sync, search)
        // until it is added here.
        RowLayout {
            objectName: "chatOnlyNotice"
            visible: root.source.toString().length > 0 && (researchStore.documentsRevision, researchStore.chatOnly(root.source))
            Layout.fillWidth: true
            Layout.leftMargin: 12; Layout.rightMargin: 6
            Layout.topMargin: 6; Layout.bottomMargin: 6
            spacing: 6
            Label {
                Layout.fillWidth: true
                text: qsTr("Attached to an AI chat, not in your Library.")
                textFormat: Text.PlainText; wrapMode: Text.Wrap
                color: Theme.textSecondary; font.pixelSize: Theme.fontSmall
            }
            Button {
                objectName: "chatOnlyAdd"
                implicitHeight: Theme.controlHeightSmall
                font.pixelSize: Theme.fontSmall
                text: qsTr("Add to Library")
                onClicked: researchStore.addDocuments([root.source], "")
            }
        }
        // Annotations that cannot be shown: why, and (made on another copy of this PDF) the way to show
        // them here when they still fit its pages. × hides the note for now.
        RowLayout {
            objectName: "annotationNotice"
            visible: canvas.highlightError.length > 0
            Layout.fillWidth: true
            Layout.leftMargin: 12; Layout.rightMargin: 6
            Layout.topMargin: 6; Layout.bottomMargin: 6
            spacing: 6
            Label {
                Layout.fillWidth: true
                text: canvas.highlightError
                textFormat: Text.PlainText; wrapMode: Text.Wrap; color: Theme.danger
            }
            Button {
                objectName: "adoptAnnotations"
                visible: canvas.hiddenAnnotations > 0
                implicitHeight: Theme.controlHeightSmall
                font.pixelSize: Theme.fontSmall
                text: qsTr("Show Them Here")
                onClicked: {
                    const result = researchStore.adoptAnnotations(canvas.source)
                    if (result.misfits > 0) {
                        adoptConfirm.message = result.misfits + (result.misfits === 1 ? qsTr(" annotation does") : qsTr(" annotations do"))
                            + qsTr(" not fit this copy: the words they mark are not on their pages any more. Delete ")
                            + (result.misfits === 1 ? "it" : "them") + (result.moved > 0 ? qsTr(" and show the other ") + result.moved + qsTr(" here?") : "?")
                        adoptConfirm.open()
                    } else if (result.error) researchStore.notify(result.error)
                }
            }
            ConfirmDialog {
                id: adoptConfirm
                objectName: "adoptAnnotationsConfirm"
                title: qsTr("Delete annotations that do not fit?")
                actionText: qsTr("Delete")
                onConfirmed: researchStore.adoptAnnotations(canvas.source, true)
            }
            IconButton { objectName: "dismissAnnotationNotice"; icon.name: "close"; description: qsTr("Close"); onClicked: canvas.highlightError = "" }
        }
        Label {
            visible: canvas.captureMode || (canvas.tool.length > 0 && !canvas.toolResting)
            Layout.fillWidth: true
            Layout.leftMargin: 12
            Layout.bottomMargin: 6
            text: canvas.captureMode ? qsTr("Drag a region to show the AI · Esc to cancel") : canvas.tool === "highlight" ? qsTr("Drag over text to highlight · Esc to finish")
                : canvas.tool === "erase" ? qsTr("Drag over strokes and highlights to erase · Esc to finish")
                : canvas.tool === "area" ? qsTr("Drag around a figure, table or equation to mark it · Esc to cancel") : qsTr("Click or drag on a page to add ") + canvas.tool + qsTr(" · Esc to cancel")
            color: Theme.textSecondary
            font.pixelSize: Theme.fontCaption
        }

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true
            PdfCanvas {
                id: canvas
                objectName: "pdfCanvas" + root.paneIndex
                anchors.fill: parent
                onActivated: root.activated()
                onExternalLinkRequested: function(url) { if (root.managed) root.linkRequested(url); else Qt.openUrlExternally(url) }
                onContextPressed: function(page, pagePoint) { root.prepareContext(page, pagePoint) }
                onContextRequested: function(position, page, pagePoint) { root.openContext(position, page, pagePoint) }
                onEditRequested: function(record,selection) {
                    root.activated()
                    // With the Annotations list open, a comment or a highlight's note is written there.
                    if (root.annotationList && !selection && (record.kind === "comment" || record.kind === "highlight")) root.annotationList.edit(record.id)
                    else annotationEditor.begin(canvas,record,selection)
                }
                onAnnotationPlaced: function(page,rectangle,points) {
                    const kind=canvas.tool
                    const spec={kind:kind,page:page,rectangles:[rectangle],color:kind==="draw"?canvas.drawColor:kind==="text"?canvas.textColor:canvas.markColor,sha256:canvas.documentFingerprint,drawing:kind==="draw"?points:[]}
                    // A pen stroke and a marked region are kept at once (a region's comment is added later).
                    if(kind==="draw"){canvas.keepStroke(page,points,spec.color);researchStore.saveAnnotation(canvas.source,page,spec)}
                    else if(kind==="area"){canvas.endTool();researchStore.saveAnnotation(canvas.source,page,spec)}
                    else if(kind==="comment"&&root.annotationList){canvas.endTool();root.annotationList.beginDraft({page:page,rectangle:rectangle})}
                    else {canvas.endTool();annotationEditor.begin(canvas,spec,null)}
                }
                onPositionChanged: root.changed()
                onFigureAiRequested: function(page, rect, label) {
                    root.activated()
                    root.aiRequested({attach: true, source: root.source, page: page, region: rect, label: label})
                }
                onMarkAiRequested: function(mark) { root.askAboutMark(mark) }
                onRegionSelected: function(page, rect) {
                    captureMode = false
                    root.aiRequested({attach: true, source: root.source, page: page, region: rect, label: "Region", captured: true})
                }
                onSourceChanged: {
                    searchDelay.stop()
                    searchField.clear()
                    root.searchVisible = false
                }
            }

            Rectangle {
                id: selectionToolbar
                objectName: "selectionToolbar"
                z: 5
                visible: canvas.selectedText.length > 0 && !canvas.selecting && canvas.selectionEnd.y >= 0 && canvas.selectionEnd.y <= canvas.height && !annotationEditor.visible && !selectionMenu.visible
                x: Math.max(4,Math.min(canvas.width-width-20,canvas.selectionEnd.x+8))
                y: Math.max(4,canvas.selectionEnd.y+height+12>parent.height?canvas.selectionEnd.y-height-8:canvas.selectionEnd.y+8)
                width: selectionActions.implicitWidth + 16; height: Math.max(34, Theme.iconButton + 8)
                color: Theme.raised; border.color: Theme.border; radius: Theme.radiusLarge
                Row {
                    id: selectionActions
                    x: 8; y: 4; width: parent.width - 16; spacing: 4
                    // A finger has no ⌘C.
                    IconButton {
                        objectName: "copySelectionButton"
                        visible: Theme.touch
                        icon.name: "copy"; description: qsTr("Copy")
                        onClicked: { root.activated(); canvas.copySelection() }
                    }
                    IconButton {
                        objectName: "highlightSelectionButton"
                        icon.name: "highlight"; description: qsTr("Highlight"); swatch:canvas.markColor
                        enabled: canvas.selectedAnchor !== null && !researchStore.busy
                        onClicked: { root.activated(); root.chooseHighlightColor(this,true) }
                    }
                    IconButton { objectName:"commentSelectionButton";icon.name: "comment";description: qsTr("Comment");enabled:!!canvas.selectedAnchor&&!researchStore.busy;onClicked:root.addComment() }
                    IconButton {
                        objectName: "glossSelectionButton"
                        icon.name: "gloss"; description: qsTr("Gloss")
                        onClicked: root.glossSelection()
                    }
                    IconButton {
                        objectName: "askSelectionButton"
                        icon.name: "ai"; description: qsTr("Ask AI")
                        onClicked: root.askAboutSelection()
                    }
                }
            }

            // Gloss sits under the selected words (below the selection toolbar) and moves with the page;
            // while the words are scrolled out of view it is hidden.
            GlossPopup {
                id: gloss
                parent: canvas
                property var anchor: null
                readonly property point at: anchor ? canvas.viewPoint(anchor.page, anchor.x, anchor.y) : Qt.point(0, 0)
                readonly property bool inView: at.y > -8 && at.y < canvas.height + 8
                x: Math.max(8, Math.min(canvas.width - width - 8, at.x - 24))
                y: at.y + 52 + height < canvas.height ? at.y + 52 : Math.max(8, at.y - height - 16)
                opacity: inView ? 1 : 0
            }
            // It stays until Esc or a click outside; another document closes it (it belongs to this one).
            Connections { target: canvas; function onSourceChanged() { gloss.close() } }

            ColumnLayout {
                visible: !canvas.source.toString().length || canvas.error.length > 0
                anchors.centerIn: parent
                width: Math.min(parent.width - 48, 320)
                spacing: 14
                Label {
                    Layout.fillWidth: true
                    text: canvas.error.length ? qsTr("Cannot open document") : qsTr("Open PDF")
                    horizontalAlignment: Text.AlignHCenter
                    font.pixelSize: Theme.fontHeadline
                    font.weight: Font.Medium
                    color: Theme.text
                }
                Label {
                    Layout.fillWidth: true
                    text: canvas.error.length ? canvas.error : (root.paneIndex === 0 ? qsTr("Drop a PDF here or choose a file.") : qsTr("Open another PDF to compare.\nYou can open the same document twice."))
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                    color: Theme.textTertiary
                    lineHeight: 1.4
                }
                Button {
                    Layout.alignment: Qt.AlignHCenter
                    text: qsTr("Open PDF")
                    onClicked: root.chooseFile()
                }
                Button {
                    Layout.alignment: Qt.AlignHCenter
                    visible: canvas.error.length > 0 && root.source.toString().length > 0
                    text: qsTr("Locate Original PDF…")
                    onClicked: researchStore.requestRelink(root.source)
                }
            }

            // A PDF opens; pictures (PNG, JPEG, HEIC…) dropped on a page are placed there as image annotations.
            DropArea {
                id: readerDrop
                objectName: "readerDrop"
                anchors.fill: parent
                // Files only: a chat or a paper dragged inside Owelk is not taken here.
                keys: ["text/uri-list"]
                function take(urls, x, y) {
                    const images = urls.filter(function(u) { return /\.(png|jpe?g|gif|webp|bmp|tiff?|heic|heif)$/i.test(u.toString()) })
                    if (images.length) {
                        const at = canvas.mapFromItem(readerDrop, x, y)
                        if (canvas.dropImages(images, at.x, at.y)) return true
                        researchStore.notify(qsTr("Drop pictures onto a page to place them there."))
                        return false
                    }
                    if (urls.length && /\.pdf$/i.test(urls[0].toString())) {
                        if (root.managed) root.fileChosen(urls[0]); else root.openFile(urls[0])
                        return true
                    }
                    return false
                }
                onDropped: function(drop) { if (drop.hasUrls && take(drop.urls, drop.x, drop.y)) drop.acceptProposedAction() }
                Rectangle {
                    anchors.fill: parent
                    visible: parent.containsDrag
                    color: Theme.overlay
                    border.color: Theme.overlayBorder
                    border.width: 2
                }
            }
        }
    }
    Timer { id: searchDelay; interval: 220; onTriggered: canvas.searchString = searchField.text }
    // ←/→ scroll sideways when the page is wider than the view, unless they turn pages (the default; see
    // turnPage). A focused text field keeps its arrows.
    Shortcut {
        sequence: "Left"
        enabled: root.isActive && canvas.ready && canvas.wide && root.keysFor("previousPage") !== "Left"
        onActivated: canvas.scrollAcross(-80)
    }
    Shortcut {
        sequence: "Right"
        enabled: root.isActive && canvas.ready && canvas.wide && root.keysFor("nextPage") !== "Right"
        onActivated: canvas.scrollAcross(80)
    }
    // The outline tree, when it has the focus, folds and unfolds its sections with ←/→ instead.
    readonly property bool arrowsTaken: {
        for (let item = root.Window.activeFocusItem; item; item = item.parent)
            if (item.objectName === "pdfOutline") return true
        return false
    }
    function pageKeyEnabled(id) { return !(root.arrowsTaken && /^(Left|Right|Up|Down)$/.test(root.keysFor(id))) }
    // A page key that is a plain arrow first scrolls a page wider than the view to its edge, then turns the page.
    function turnPage(step) {
        const arrow = root.keysFor(step < 0 ? "previousPage" : "nextPage") === (step < 0 ? "Left" : "Right")
        if (arrow && canvas.wide && canvas.scrollAcross(step * 80)) return
        if (step < 0) canvas.previousPage()
        else canvas.nextPage()
    }
    Shortcut {
        sequences: [StandardKey.Copy]
        enabled: root.isActive && canvas.selectedText.length > 0 && !searchField.activeFocus && !pageField.activeFocus
        onActivated: canvas.copySelection()
    }
    // Undo and redo annotation changes in this paper. A focused text field keeps its own.
    Shortcut {
        objectName: "undoShortcut"
        sequences: [StandardKey.Undo]
        enabled: root.isActive && canvas.ready && (researchStore.historyRevision, researchStore.canUndo(root.source))
        onActivated: researchStore.undo(root.source)
    }
    Shortcut {
        objectName: "redoShortcut"
        sequences: [StandardKey.Redo]
        enabled: root.isActive && canvas.ready && (researchStore.historyRevision, researchStore.canRedo(root.source))
        onActivated: researchStore.redo(root.source)
    }
    // Page keys as set in Settings › Shortcuts.
    property var keyOverrides: Shortcuts.parse(researchStore.setting("shortcuts"))
    Connections { target: researchStore; function onSettingsChanged() { root.keyOverrides = Shortcuts.parse(researchStore.setting("shortcuts")) } }
    function keysFor(id) { return Shortcuts.keys(id, keyOverrides, Qt.platform.os) }
    Shortcut {
        objectName: "previousPageShortcut"
        sequence: root.keysFor("previousPage")
        enabled: root.isActive && canvas.ready && root.pageKeyEnabled("previousPage")
        onActivated: root.turnPage(-1)
    }
    Shortcut {
        objectName: "nextPageShortcut"
        sequence: root.keysFor("nextPage")
        enabled: root.isActive && canvas.ready && root.pageKeyEnabled("nextPage")
        onActivated: root.turnPage(1)
    }
    // Typing in the find field: Esc closes the search and Backspace edits it; tools and marks are left alone.
    Shortcut {
        sequence: "Escape"
        enabled: root.isActive && !searchField.activeFocus && (canvas.captureMode || (canvas.tool.length > 0 && !canvas.toolResting) || canvas.selectedMarkId.length > 0)
        onActivated: {canvas.captureMode = false;if(!canvas.toolResting)canvas.endTool();canvas.selectedMarkId=""}
    }
    // A selected text box, picture, stroke or spot comment is removed with Delete (undo brings it back).
    Shortcut {
        objectName: "deleteSelectedMark"
        sequences: [StandardKey.Delete, "Backspace"]
        enabled: root.isActive && !searchField.activeFocus && canvas.selectedMarkId.length > 0
        onActivated: canvas.removeSelectedMark()
    }
}
