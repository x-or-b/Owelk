import Owelk.Ui
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Dialogs as Native
import "Platform.js" as Platform

// Dock panel for the AI: the open chat and the composer with the model menu. Saved chats are in the
// Threads panel (ThreadsPanel.qml), which the button at the top opens.
Item {
    id: root
    objectName: "aiPanel"
    property var controller: null
    readonly property var c: controller
    property bool threadsOpen: false
    // In a chat tab: bound to its conversation, so no Threads toggle or New chat.
    property bool inTab: false
    // Typing in it, clicking or scrolling it makes this chat the one a paper's Ask AI attaches to (the last used).
    PointHandler { target: null; onActiveChanged: if (active && root.c) root.c.markUsed() }
    Connections {
        target: root.Window.window
        function onActiveFocusItemChanged() {
            let item = root.Window.window ? root.Window.window.activeFocusItem : null
            while (item && item !== root) item = item.parent
            if (item === root && root.c) root.c.markUsed()
        }
    }
    signal threadsToggled()
    signal linkActivated(string link)
    signal settingsRequested()
    // The conversation in a tab of its own (Main.qml opens it and closes the panel).
    signal openInTabRequested(string threadId)
    function focusQuestion() { question.forceActiveFocus() }
    Connections {
        target: root.c
        function onFocusRequested() { root.focusQuestion() }
        function onDraftRequested(text) { question.text = text; question.cursorPosition = text.length }
        function onDraftLeaving() { if (question.activeFocus) Qt.inputMethod.commit() }
    }
    // A chat tab closing or put behind another: a syllable still being composed stays with its question.
    Component.onDestruction: if (question.activeFocus) Qt.inputMethod.commit()
    // Opened to ask about something just attached (or a new thread): the question box is ready. Not on a touch
    // screen, where it would raise the keyboard each time the panel comes back (an iPad turned upright); asking
    // still focuses it (focusRequested).
    // A panel made again (its tab or dock back) shows the question its conversation had typed.
    Component.onCompleted: {
        if (c && c.draft.length && question.text !== c.draft) { question.text = c.draft; question.cursorPosition = c.draft.length }
        if (!Theme.touch && c && c.conversationOpen && !c.streaming) question.forceActiveFocus()
    }
    // The reader's turn: an accent bubble that hugs its text, with room on the left like a messenger.
    component Bubble: Rectangle {
        property alias text: bubbleText.text
        readonly property real room: conversation.column - Math.min(40, conversation.column * 0.12)
        Layout.alignment: Qt.AlignRight
        Layout.preferredWidth: Math.min(room, bubbleText.implicitWidth + 18)
        implicitHeight: bubbleText.contentHeight + 14
        radius: Theme.radiusLarge; color: Theme.accent
        TextEdit {
            id: bubbleText
            anchors.fill: parent; anchors.leftMargin: 9; anchors.rightMargin: 9; anchors.topMargin: 7; anchors.bottomMargin: 7
            readOnly: true; selectByMouse: true
            textFormat: TextEdit.PlainText; wrapMode: TextEdit.WrapAtWordBoundaryOrAnywhere
            color: Theme.onAccent; font.pixelSize: Theme.answerSize - 1
            renderType: Theme.answerNative ? TextEdit.NativeRendering : TextEdit.QtRendering
            selectionColor: Theme.onAccent; selectedTextColor: Theme.accent
            ContextTap { onRequested: function(point) { root.openTextMenu(bubbleText, point.position) } }
        }
    }
    // An attachment: what goes with a question (× removes it) or went with an earlier one. Images show a
    // thumbnail.
    component AttachmentChip: Rectangle {
        id: chipBox
        required property var modelData
        property bool removable: false
        signal removed()
        readonly property bool thumbnail: modelData.kind === "image" && !!modelData.url
        readonly property real lead: thumbnail ? 26 : 6
        height: 22; width: Math.min(chipLabel.implicitWidth + lead + (removable ? 22 : 6), root.width - 16)
        radius: Theme.radius; color: Theme.window; border.color: Theme.separator
        Image {
            visible: chipBox.thumbnail && status !== Image.Error
            x: 3; anchors.verticalCenter: parent.verticalCenter
            width: 18; height: 16; fillMode: Image.PreserveAspectCrop
            source: chipBox.thumbnail ? chipBox.modelData.url : ""
            sourceSize.width: 36; sourceSize.height: 32; asynchronous: true
        }
        // Plain text: the hover preview below shows the whole attachment instead of the cut label.
        Text {
            id: chipLabel
            x: chipBox.lead; anchors.verticalCenter: parent.verticalCenter
            width: parent.width - chipBox.lead - (chipBox.removable ? 20 : 6)
            text: chipBox.modelData.label || ""
            elide: Text.ElideRight; maximumLineCount: 1; textFormat: Text.PlainText
            font.pixelSize: Theme.fontCaption; color: Theme.textSecondary
        }
        // Hover: the attachment itself, larger (an image) or in full (a selection or quote).
        readonly property string detail: modelData.detail || ""
        HoverHandler { id: chipHover }
        ToolTip {
            objectName: "aiChipPreview"
            visible: chipHover.hovered && (chipBox.thumbnail || chipBox.detail.length > 0)
            delay: 300
            contentItem: Item {
                implicitWidth: chipBox.thumbnail ? large.width : fullText.width
                implicitHeight: chipBox.thumbnail ? large.height : fullText.height
                Image {
                    id: large
                    visible: chipBox.thumbnail
                    source: visible && chipHover.hovered ? chipBox.modelData.url : ""
                    asynchronous: true
                    sourceSize.width: 640
                    width: Math.min(320, implicitWidth); height: implicitWidth > 0 ? width * implicitHeight / implicitWidth : 0
                    fillMode: Image.PreserveAspectFit
                }
                Text {
                    id: fullText
                    visible: !chipBox.thumbnail
                    width: Math.min(340, implicitWidth)
                    text: chipBox.detail
                    wrapMode: Text.Wrap; textFormat: Text.PlainText; maximumLineCount: 16; elide: Text.ElideRight
                    font.pixelSize: Theme.fontSmall; color: Theme.text
                }
            }
        }
        IconButton {
            visible: chipBox.removable
            objectName: "aiChipRemove"
            anchors.right: parent.right; anchors.rightMargin: 2; anchors.verticalCenter: parent.verticalCenter
            width: 18; height: 18; glyphSize: Theme.fontSmall
            icon.name: "close"; description: qsTr("Remove")
            onClicked: chipBox.removed()
        }
    }
    // What went with an earlier question, as chips: from the attachments kept with it.
    function sentAttachments(message) {
        const context = message.context || {}, list = []
        const flat = function(text) { const t = (text || "").replace(/\s+/g, " ").trim(); return t.slice(0, 60) + (t.length > 60 ? "…" : "") }
        const paper = root.c && root.c.thread.source && root.c.thread.source.toString().length ? researchStore.displayName(root.c.thread.source) : ""
        ;(context.attachments || []).forEach(function(kind) {
            if (kind === "paper") list.push({kind: kind, label: qsTr("Paper") + (paper.length ? " · " + paper : "")})
            else if (kind.indexOf("page ") === 0) list.push({kind: "page", label: qsTr("Page ") + kind.slice(5) + qsTr(" text")})
            else if (kind === "selection") list.push({kind: kind, label: qsTr("Selection · ") + flat(context.selection), detail: context.selection || ""})
            else if (kind === "quote") list.push({kind: kind, label: qsTr("Quote · ") + flat(context.quote), detail: context.quote || ""})
            else if (kind === "code") list.push({kind: kind, label: qsTr("Code · ") + ((context.code || {}).repository || "")})
            else if (kind === "papers") (context.papers || []).forEach(function(name) { list.push({kind: "paper", label: qsTr("Paper · ") + name}) })
            // A collection whose papers went whole: one chip.
            else if (kind === "collection") list.push({kind: "library", label: qsTr("Collection · ") + (context.collectionName || "") + " · " + (context.paperCount || 0) + qsTr(" papers in full")})
            else if (kind === "library" && context.readEach)
                list.push({kind: kind, label: context.collectionName ? qsTr("Collection · ") + context.collectionName + qsTr(" · read in full")
                                             : (context.searched || []).length + qsTr(" papers read in full")})
            else if (kind === "library")
                list.push({kind: kind, label: (context.tooLong ? qsTr("Too long to send whole · ") : "") + (context.collectionName ? qsTr("Collection · ") + context.collectionName
                                             : !context.wholeLibrary && (context.searched || []).length > 1 ? qsTr("Passages from ") + context.searched.length + qsTr(" papers")
                                             : qsTr("Library passages"))})
            else if (kind === "notes") (context.notes || []).forEach(function(title) { list.push({kind: "note", label: qsTr("Note · ") + title}) })
            else if (kind === "image") {
                // A synced chat's pictures are here under the same names (AiService::attachmentHere).
                const names = context.images || [], files = (context.imageFiles || []).map(function(url) { return researchStore.ai.attachmentHere(url).toString() })
                for (let i = 0; i < Math.max(1, names.length, files.length); ++i)
                    list.push({kind: "image", label: names[i] || qsTr("Image"), url: files[i] || ""})
            }
        })
        // Papers among several whose PDF gave no text (missing, locked, scanned).
        ;(context.unread || []).forEach(function(name) { list.push({kind: "paper", label: qsTr("Not read · ") + name}) })
        if (context.webSearch) list.push({kind: "web", label: qsTr("Web search")})
        return list
    }
    // The model's reasoning summary above an answer. While it thinks: "Thinking · <latest step>" in a
    // lighter colour; once the answer starts: "Thought for 12s ›", which unfolds the whole summary.
    component ThinkingFold: ColumnLayout {
        id: fold
        property string summary: ""
        property int seconds: 0
        property bool live: false
        property bool expanded: false
        readonly property bool shown: root.c && root.c.showThinking && summary.length > 0
        visible: live || shown
        spacing: 4
        Label {
            objectName: "aiThinkingNow"
            visible: fold.live
            Layout.fillWidth: true
            // The latest step: a status (a web search, papers being read) until new thinking comes.
            text: root.c && root.c.progressText.length ? root.c.progressText
                : fold.shown ? qsTr("Thinking · ") + root.c.thinkingHeadline(fold.summary) : qsTr("Thinking…")
            elide: Text.ElideRight; textFormat: Text.PlainText
            color: Theme.textSecondary; font.pixelSize: Theme.fontSmall
        }
        Label {
            objectName: "aiThoughtToggle"
            visible: !fold.live && fold.shown
            text: qsTr("Thought for ") + fold.seconds + qsTr("s ") + (fold.expanded ? "\u2304" : "\u203a")
            textFormat: Text.PlainText
            color: toggleHover.hovered ? Theme.text : Theme.textSecondary; font.pixelSize: Theme.fontSmall
            HoverHandler { id: toggleHover; cursorShape: Qt.PointingHandCursor }
            TapHandler { onTapped: fold.expanded = !fold.expanded }
        }
        Item {
            visible: !fold.live && fold.shown && fold.expanded
            Layout.fillWidth: true
            implicitHeight: summaryText.implicitHeight
            Rectangle { width: 2; height: parent.height; radius: 1; color: Theme.separator }
            AnswerText {
                id: summaryText
                objectName: "aiThoughtText"
                x: 10; width: parent.width - 10
                text: parent.visible ? researchStore.markdownHtml(fold.summary, Theme.accent, Theme.textSecondary, Theme.fontSmall) : ""
                color: Theme.textSecondary; font.pixelSize: Theme.fontSmall
            }
        }
    }
    // A note an answer proposes: its title, the start of it, and Apply (a note given to the AI) or Create
    // (a new one). Nothing is written before that click; afterwards Open, and Undo for a rewritten note.
    component NoteCard: Rectangle {
        id: card
        property var block: ({})
        property int messageIndex: -1
        property int blockIndex: 0
        readonly property var applied: root.c ? root.c.appliedNotes[root.c.noteKey(messageIndex, blockIndex)] : undefined
        property int notesRevision: 0
        Connections { target: researchStore; function onNotesChanged() { card.notesRevision++ } }
        readonly property var target: block.kind === "update" && block.id ? (notesRevision, researchStore.note(block.id)) : ({})
        readonly property bool updates: !!target.id && !target.deleted
        implicitHeight: cardColumn.implicitHeight + 20
        radius: Theme.radius
        color: Theme.raised
        border.width: 1; border.color: Theme.separator
        ColumnLayout {
            id: cardColumn
            x: 10; y: 10; width: parent.width - 20
            spacing: 4
            RowLayout {
                Layout.fillWidth: true
                spacing: 6
                Icon { name: "note"; size: Theme.fontBody; color: Theme.icon }
                // A rewritten note is named as it is now (the one that will change), with its new title after.
                Label {
                    objectName: "aiNoteTitle"
                    Layout.fillWidth: true
                    text: card.updates ? card.target.title + (card.block.title && card.block.title !== card.target.title ? " \u2192 " + card.block.title : "")
                                       : card.block.title || qsTr("New note")
                    elide: Text.ElideRight; textFormat: Text.PlainText
                    font.weight: Font.DemiBold; color: Theme.text
                }
                Label {
                    text: card.updates ? qsTr("Changes") : qsTr("New")
                    font.pixelSize: Theme.fontCaption; color: Theme.textTertiary
                }
            }
            Label {
                Layout.fillWidth: true
                text: (card.block.body || "").replace(/[#*_`>]/g, "").replace(/\n{2,}/g, "\n").trim()
                maximumLineCount: 4; elide: Text.ElideRight; wrapMode: Text.Wrap; textFormat: Text.PlainText
                font.pixelSize: Theme.fontSmall; color: Theme.textSecondary
            }
            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: 2
                spacing: 4
                Button {
                    objectName: "aiNoteApply"
                    visible: !card.applied
                    highlighted: true
                    implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                    text: card.updates ? qsTr("Apply to Note") : qsTr("Create Note")
                    onClicked: root.c.applyNote(card.messageIndex, card.blockIndex)
                }
                Label {
                    visible: !!card.applied
                    text: card.applied && card.applied.created ? qsTr("Created") : qsTr("Applied")
                    font.pixelSize: Theme.fontSmall; color: Theme.textSecondary
                }
                Item { Layout.fillWidth: true }
                Button {
                    objectName: "aiNoteUndo"
                    visible: !!card.applied && !!card.applied.before
                    flat: true; implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                    text: qsTr("Undo")
                    onClicked: root.c.undoNote(card.messageIndex, card.blockIndex)
                }
                Button {
                    objectName: "aiNoteOpen"
                    visible: !!card.applied || card.updates
                    flat: true; implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                    text: qsTr("Open")
                    onClicked: root.linkActivated("owelk://note/" + (card.applied ? card.applied.noteId : card.block.id))
                }
            }
        }
    }
    // Marks an answer proposes for its paper (a reading guide): each passage with its comment, ticked to be added.
    // Add to Paper keeps the ticked ones as highlights with comments, together (one undo); Remove takes them off.
    // Whether they are on the paper is read from the paper, so a chat opened later or on another computer shows it.
    component MarksCard: Rectangle {
        id: marksCard
        property var marks: []
        property int messageIndex: -1
        readonly property string origin: root.c ? root.c.markOrigin(messageIndex) : ""
        property int revision: 0
        // Unticked marks (by position), the ones last sent (by position) and what became of each.
        property var skipped: []
        property var sent: []
        property var results: []
        property bool adding: false
        property bool expanded: false
        readonly property int onPaper: (revision, origin.length ? researchStore.aiMarks(origin).length : 0)
        readonly property int ticked: marks.length - skipped.length
        readonly property bool hasPaper: !!root.c && !!root.c.thread.source && root.c.thread.source.toString().length > 0
        readonly property int shown: expanded ? marks.length : Math.min(marks.length, 4)
        Connections {
            target: researchStore
            function onHighlightsChanged() { marksCard.revision++ }
            function onAiMarksAdded(origin, results, error) {
                if (origin !== marksCard.origin) return
                marksCard.adding = false
                if (!error.length) marksCard.results = results
            }
        }
        function statusOf(index) {
            const at = sent.indexOf(index)
            return at >= 0 && results[at] ? results[at].status : ""
        }
        function add() {
            const chosen = []
            for (let i = 0; i < marks.length; ++i) if (skipped.indexOf(i) < 0) chosen.push(i)
            if (!chosen.length || !root.c.addMarks(messageIndex, chosen)) return
            sent = chosen; results = []; adding = true
        }
        implicitHeight: marksColumn.implicitHeight + 20
        radius: Theme.radius
        color: Theme.raised
        border.width: 1; border.color: Theme.separator
        ColumnLayout {
            id: marksColumn
            x: 10; y: 10; width: parent.width - 20
            spacing: 6
            RowLayout {
                Layout.fillWidth: true
                spacing: 6
                Icon { name: "highlight"; size: Theme.fontBody; color: Theme.icon }
                Label {
                    Layout.fillWidth: true
                    text: qsTr("Marks for the paper")
                    elide: Text.ElideRight; textFormat: Text.PlainText
                    font.weight: Font.DemiBold; color: Theme.text
                }
                Label {
                    text: marksCard.marks.length
                    font.pixelSize: Theme.fontCaption; color: Theme.textTertiary
                }
            }
            // What each ink means here.
            Flow {
                Layout.fillWidth: true
                spacing: 10
                Repeater {
                    model: [{type: "claim", name: qsTr("Claim")}, {type: "term", name: qsTr("Term")}, {type: "method", name: qsTr("Method")}, {type: "result", name: qsTr("Result")}]
                    delegate: Row {
                        required property var modelData
                        spacing: 4
                        Rectangle { width: 8; height: 8; radius: 2; anchors.verticalCenter: parent.verticalCenter; color: researchStore.aiMarkColor(modelData.type) }
                        Label { text: modelData.name; font.pixelSize: Theme.fontCaption; color: Theme.textTertiary }
                    }
                }
            }
            Repeater {
                model: marksCard.marks.slice(0, marksCard.shown)
                delegate: RowLayout {
                    id: markRow
                    required property var modelData
                    required property int index
                    readonly property string status: marksCard.statusOf(index)
                    objectName: "aiMark-" + marksCard.messageIndex + "-" + index
                    Layout.fillWidth: true
                    spacing: 6
                    CheckBox {
                        objectName: "aiMarkTick-" + markRow.index
                        visible: marksCard.onPaper === 0
                        Layout.alignment: Qt.AlignTop
                        padding: 0
                        checked: marksCard.skipped.indexOf(markRow.index) < 0
                        onToggled: marksCard.skipped = checked ? marksCard.skipped.filter(function(i) { return i !== markRow.index }) : marksCard.skipped.concat([markRow.index])
                    }
                    Rectangle { Layout.preferredWidth: 3; Layout.fillHeight: true; radius: 1.5; color: researchStore.aiMarkColor(markRow.modelData.type) }
                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 1
                        // Page, how it shows (comment, margin label, region) and its words or figure.
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 4
                            Icon {
                                visible: markRow.modelData.kind !== "highlight"
                                Layout.alignment: Qt.AlignTop
                                name: ({comment: "comment", text: "text", region: "area"})[markRow.modelData.kind] || "highlight"
                                size: Theme.fontSmall; color: Theme.icon
                            }
                            Label {
                                Layout.fillWidth: true
                                text: qsTr("p. ") + markRow.modelData.page + "  " + (markRow.modelData.kind === "region" ? markRow.modelData.figure : markRow.modelData.quote)
                                textFormat: Text.PlainText; wrapMode: Text.Wrap; maximumLineCount: 2; elide: Text.ElideRight
                                font.pixelSize: Theme.fontSmall; color: Theme.text
                            }
                        }
                        Label {
                            visible: markRow.modelData.body.length > 0
                            Layout.fillWidth: true
                            text: markRow.modelData.body
                            textFormat: Text.PlainText; wrapMode: Text.Wrap; maximumLineCount: 2; elide: Text.ElideRight
                            font.pixelSize: Theme.fontSmall; color: Theme.textSecondary
                        }
                        Label {
                            visible: markRow.status === "missing" || markRow.status === "overlap"
                            text: markRow.status === "missing" ? qsTr("Not found on the page") : qsTr("Already marked there")
                            font.pixelSize: Theme.fontCaption; color: Theme.textTertiary
                        }
                        // The place, to look before adding.
                        TapHandler { onTapped: { const link = root.c.markLink(markRow.modelData); if (link.length) root.linkActivated(link) } }
                        HoverHandler { cursorShape: Qt.PointingHandCursor }
                    }
                }
            }
            Button {
                objectName: "aiMarksMore"
                visible: marksCard.marks.length > 4
                flat: true; implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                text: marksCard.expanded ? qsTr("Show fewer") : qsTr("Show all ") + marksCard.marks.length
                onClicked: marksCard.expanded = !marksCard.expanded
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 4
                Button {
                    objectName: "aiMarksAdd"
                    visible: marksCard.onPaper === 0
                    enabled: marksCard.hasPaper && marksCard.ticked > 0 && !marksCard.adding
                    highlighted: true
                    implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                    text: qsTr("Add to Paper")
                    onClicked: marksCard.add()
                }
                Label {
                    visible: marksCard.onPaper > 0
                    text: qsTr("On the paper · ") + marksCard.onPaper
                    font.pixelSize: Theme.fontSmall; color: Theme.textSecondary
                }
                Item { Layout.fillWidth: true }
                Button {
                    objectName: "aiMarksRemove"
                    visible: marksCard.onPaper > 0
                    flat: true; implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                    text: qsTr("Remove")
                    onClicked: root.c.removeMarks(marksCard.messageIndex)
                }
            }
        }
    }
    // An answer: Markdown as rich text that can be selected and copied; links open in Owelk. Its size,
    // spacing and drawing are the reader's (Settings › Appearance › Text).
    component AnswerText: TextEdit {
        property string markdown
        readOnly: true; selectByMouse: true
        textFormat: TextEdit.RichText; wrapMode: TextEdit.WrapAtWordBoundaryOrAnywhere
        text: markdown.length ? researchStore.markdownHtml(markdown, Theme.accent, Theme.text, Theme.answerSize, Theme.textTertiary, Theme.answerLineHeight) : ""
        renderType: Theme.answerNative ? TextEdit.NativeRendering : TextEdit.QtRendering
        color: Theme.text; font.pixelSize: Theme.answerSize
        selectionColor: Theme.mix(Theme.accent, Theme.field, .65); selectedTextColor: Theme.text
        // A drag over an answer with a table would thicken the table's letters (Theme.redrawText): the whole answer
        // is drawn whenever the TextEdit draws its selection again, which is on each of these.
        onSelectedTextChanged: Theme.redrawText(this)
        onCursorPositionChanged: Theme.redrawText(this)
        onLinkActivated: function(link) { root.linkActivated(link) }
        HoverHandler { cursorShape: parent.hoveredLink.length > 0 ? Qt.PointingHandCursor : Qt.IBeamCursor }
        LinkReporter { link: parent.hoveredLink }
        ContextTap { onRequested: function(point) { root.openTextMenu(parent, point.position) } }
        Keys.onPressed: function(event) {
            if (event.matches(StandardKey.Copy) && selectedText.length) { researchStore.copyText(root.selectionText(this)); event.accepted = true }
        }
    }
    // The selected text of a message; formulas come back as their LaTeX rather than vanishing.
    function selectionText(target) {
        if (target.textFormat !== TextEdit.RichText) return target.selectedText
        return researchStore.plainTextWithMath(target.getFormattedText(target.selectionStart, target.selectionEnd))
    }
    // Right-click on a question or an answer: Copy, Select All, and Ask About This, which quotes the
    // selection at the top of the question box. One menu serves every message.
    function openTextMenu(target, at) {
        textMenu.target = target
        textMenu.kept = target.persistentSelection
        target.persistentSelection = true // The menu takes focus; the selection stays.
        textMenu.popup(target, at.x, at.y)
    }
    // Ask About This: the passage joins the next question as an attachment chip above the box.
    function quote(text) {
        textMenu.target = null // The question box keeps the focus once the menu closes.
        root.c.quote(text)
        question.forceActiveFocus()
    }
    Menu {
        id: textMenu
        objectName: "aiTextMenu"
        property Item target: null
        property bool kept: false
        readonly property bool selected: target !== null && target.selectedText.length > 0
        onClosed: if (target) { target.persistentSelection = kept; if (selected) target.forceActiveFocus() }
        MenuItem { objectName: "aiTextCopy"; text: qsTr("Copy"); enabled: textMenu.selected; onTriggered: researchStore.copyText(root.selectionText(textMenu.target)) }
        MenuItem {
            objectName: "aiTextSelectAll"; text: qsTr("Select All")
            enabled: textMenu.target !== null && textMenu.target.length > 0
            onTriggered: textMenu.target.selectAll()
        }
        MenuSeparator {}
        MenuItem {
            objectName: "aiTextAsk"; text: qsTr("Ask About This"); enabled: textMenu.selected
            onTriggered: { const target = textMenu.target; target.persistentSelection = textMenu.kept; root.quote(root.selectionText(target)) }
        }
    }
    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 8
        spacing: 6
        RowLayout {
            Layout.fillWidth: true; Layout.minimumWidth: 0
            spacing: 2
            IconButton {
                objectName: "aiThreadsButton"
                visible: !root.inTab
                icon.name: "threads"; description: root.threadsOpen ? qsTr("Hide Threads") : qsTr("Show Threads")
                tint: root.threadsOpen ? Theme.accent : Theme.icon
                onClicked: root.threadsToggled()
            }
            // A click on the title renames the chat in place (Return or a click elsewhere keeps it, Escape
            // does not).
            Label {
                id: threadTitle
                objectName: "aiThreadTitle"
                visible: !titleField.visible
                Layout.fillWidth: true; Layout.minimumWidth: 0
                text: root.c && root.c.threadId.length ? (root.c.thread.title || qsTr("Chat")) : qsTr("New Chat")
                elide: Text.ElideRight; textFormat: Text.PlainText
                font.pixelSize: Theme.fontBody; font.weight: Font.DemiBold; color: Theme.text
                Rectangle {
                    z: -1
                    visible: titleDrag.containsMouse && titleDrag.enabled
                    x: -4; y: -2; width: Math.min(parent.width, parent.contentWidth) + 8; height: parent.height + 4
                    radius: Theme.radiusSmall; color: Theme.hover
                }
                // Dragged into the document area, the conversation opens there in a tab of its own: beside a
                // paper as a split, or among a strip's tabs, like a dragged tab.
                MouseArea {
                    id: titleDrag
                    objectName: "aiTitleDrag"
                    anchors.fill: parent
                    enabled: !!root.c && root.c.threadId.length > 0
                    readonly property bool canDrag: !root.inTab && !!root.c && !!root.c.workspace
                    hoverEnabled: true
                    preventStealing: true
                    property point start
                    property bool moving: false
                    function follow(mouse) {
                        if (!canDrag) return
                        const p = mapToItem(null, mouse.x, mouse.y)
                        if (!moving && Math.abs(p.x - start.x) + Math.abs(p.y - start.y) > 8) moving = true
                        if (moving) root.c.workspace.dragChat(root.c.threadId, parent.text, p.x, p.y)
                    }
                    onPressed: function(mouse) { start = mapToItem(null, mouse.x, mouse.y); moving = false }
                    onPositionChanged: function(mouse) { if (pressed) follow(mouse) }
                    onReleased: function(mouse) {
                        follow(mouse)
                        if (moving) root.c.workspace.finishDrag(false)
                        else titleField.begin()
                        moving = false
                    }
                    onCanceled: { if (moving) root.c.workspace.finishDrag(true); moving = false }
                }
            }
            TextField {
                id: titleField
                objectName: "aiThreadTitleField"
                visible: false
                Layout.fillWidth: true; Layout.minimumWidth: 0
                implicitHeight: Theme.controlHeightSmall
                font.pixelSize: Theme.fontBody; font.weight: Font.DemiBold
                function begin() {
                    text = root.c.thread.title || ""
                    visible = true
                    selectAll(); forceActiveFocus()
                }
                function finish(keep) {
                    if (!visible) return
                    visible = false
                    if (keep && root.c && root.c.threadId.length && text.trim().length && text.trim() !== (root.c.thread.title || ""))
                        root.c.renameThread(root.c.threadId, text)
                }
                onAccepted: finish(true)
                onActiveFocusChanged: if (!activeFocus) finish(true)
                Keys.onShortcutOverride: function(event) { if (event.key === Qt.Key_Escape) event.accepted = true }
                Keys.onEscapePressed: finish(false)
                // Another conversation shown meanwhile: nothing is renamed.
                Connections { target: root.c; function onThreadIdChanged() { titleField.finish(false) } }
            }
            // The tab shows the conversation from then on, so the panel closes rather than show it twice.
            IconButton {
                objectName: "aiOpenInTab"
                visible: !root.inTab && !!root.c && root.c.threadId.length > 0
                icon.name: "external"; description: qsTr("Open in New Tab")
                onClicked: root.openInTabRequested(root.c.threadId)
            }
            IconButton { objectName: "aiNewThread"; visible: !root.inTab; icon.name: "add"; description: qsTr("New chat"); onClicked: { root.c.newThread(); root.focusQuestion() } }
            IconButton {
                id: chatMore
                objectName: "aiChatMore"
                visible: !!root.c && root.c.threadId.length > 0
                icon.name: "more"; description: qsTr("More")
                onClicked: chatMenu.popup(chatMore, 0, chatMore.height)
                Menu {
                    id: chatMenu
                    objectName: "aiChatMenu"
                    MenuItem {
                        objectName: "aiSaveChat"
                        text: qsTr("Save as Note")
                        enabled: !!root.c && root.c.messages.length > 1
                        onTriggered: root.c.saveChatAsNote()
                    }
                    MenuSeparator {}
                    MenuItem {
                        objectName: "aiDeleteChat"
                        text: qsTr("Delete Chat…"); palette.windowText: Theme.danger
                        enabled: !!root.c && !root.c.thread.trashed
                        onTriggered: { deleteChat.chat = root.c.threadId; deleteChat.open() }
                    }
                }
            }
            ConfirmDialog {
                id: deleteChat
                objectName: "aiDeleteChatConfirm"
                property string chat: ""
                title: qsTr("Delete this chat?")
                message: qsTr("It moves to the Trash in the Library, where it can be restored.")
                actionText: qsTr("Delete")
                // Later: a chat tab closes with its chat, and this dialog with the tab.
                onConfirmed: { const c = root.c, id = chat; Qt.callLater(function() { c.deleteChat(id) }) }
            }
        }
        Rectangle { Layout.fillWidth: true; height: 1; color: Theme.separator }
        // A conversation opened from a note while it is in the Trash: readable, continued once restored.
        RowLayout {
            objectName: "aiTrashedBanner"
            visible: !!root.c && !!root.c.thread.trashed
            Layout.fillWidth: true
            Layout.leftMargin: 10; Layout.rightMargin: 6; Layout.topMargin: 6
            Label {
                Layout.fillWidth: true
                text: qsTr("This conversation is in the Trash.")
                wrapMode: Text.Wrap; font.pixelSize: Theme.fontSmall; color: Theme.textSecondary
            }
            Button {
                objectName: "aiRestoreThread"
                text: qsTr("Restore")
                implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                onClicked: root.c.restoreThread()
            }
        }
        // The conversation: earlier turns, then the streaming answer. Mouse drags select text (the
        // wheel and trackpad scroll); the view follows a streaming answer only while at the bottom.
        ListView {
            id: conversation
            objectName: "aiConversation"
            Layout.minimumWidth: 0
            Layout.fillWidth: true; Layout.fillHeight: true
            clip: true
            spacing: 10
            acceptedButtons: Qt.NoButton
            // Every turn is laid out, not only those on screen: a view guesses the height of turns it has not
            // made, and a short question beside a long answer made that guess swing while the scroll bar was
            // dragged, so the conversation jumped under the pointer. A conversation opens with its last screen;
            // the turns above it are laid out a few at a time after that (layOut), and then all of them stay.
            displayMarginBeginning: 1000000; displayMarginEnd: 1000000
            property bool laidOut: true
            ScrollBar.vertical: ScrollBar { objectName: "aiConversationScrollBar" }
            // The turns, each as its JSON. reload() keeps the turns that did not change, so a question or an answer
            // adds only its own turn and nothing else is laid out again. The view stays where it was (at the end
            // while following); another conversation opens where it was last read in any view, else at its end.
            model: ListModel { id: turns }
            property var shownTurns: []
            property string shownThread: ""
            function reload() {
                const c = root.c
                const other = !c || c.threadId !== shownThread || (count > 0 && c.messages.length === 0)
                const list = (c ? c.messages : []).map(function(message) { return JSON.stringify(message) })
                const place = other && c ? c.placeOf(c.threadId) : null
                const back = !!place && !place.end && place.index < list.length
                const wasFollowing = (following || other) && !back, y = contentY
                // Not drawn to the end while the turns change (onCountChanged).
                if (back) following = false
                let same = 0
                if (!other) while (same < list.length && same < shownTurns.length && list[same] === shownTurns[same]) ++same
                settling = true
                if (same === 0 && list.length) { laidOut = false; displayMarginBeginning = 0; displayMarginEnd = 0 }
                if (turns.count > same) turns.remove(same, turns.count - same)
                if (list.length > same) turns.append(list.slice(same).map(function(json) { return {json: json} }))
                shownTurns = list
                shownThread = c ? c.threadId : ""
                forceLayout()
                pendingPlace = back ? place : null
                if (wasFollowing) positionViewAtEnd()
                else if (back) toPlace()
                else contentY = Math.max(originY, Math.min(y, contentHeight + originY - height))
                settling = false
                following = wasFollowing
                if (wasFollowing) Qt.callLater(toEnd)
                if (!laidOut && !resized.running) layOut.restart()
            }
            // Where the conversation was read, gone back to again once the view has its width and the turns are laid
            // out (a view just made wraps its turns more than once); the reader scrolling it first lets it go.
            property var pendingPlace: null
            function toPlace() {
                const place = pendingPlace
                if (!place || place.index >= count) return
                const wasSettling = settling
                settling = true
                positionViewAtIndex(place.index, ListView.Beginning)
                const top = itemAtIndex(place.index)
                if (top) contentY = Math.max(originY, Math.min(top.y + place.offset, contentHeight + originY - height))
                settling = wasSettling
            }
            onMovementStarted: pendingPlace = null
            // A narrower or wider chat wraps every turn again: while it changes only those on screen, and the
            // others once it has stopped. The turns follow turnWidth, set here after the others are let go.
            property real turnWidth: 0
            function resizing() {
                if (count && laidOut) {
                    laidOut = false
                    settling = true
                    displayMarginBeginning = 0; displayMarginEnd = 0
                    forceLayout()
                    settling = false
                }
                turnWidth = width
                if (!count) return
                layOut.stop()
                resized.restart()
            }
            onWidthChanged: resizing()
            Timer { id: resized; interval: 150; onTriggered: layOut.start() }
            // About 8 ms of each frame: the margins grow a screen at a time until the first and the last turn are
            // made; the turns already on screen stay where they are.
            Timer {
                id: layOut
                interval: 16; repeat: true
                onTriggered: {
                    const view = conversation, started = Date.now(), step = Math.max(view.height, 400)
                    if (view.width < 50) return
                    while (Date.now() - started < 8) {
                        if (view.count === 0 || (view.itemAtIndex(0) && view.itemAtIndex(view.count - 1))) {
                            view.displayMarginBeginning = 1000000; view.displayMarginEnd = 1000000
                            if (view.pendingPlace) { view.forceLayout(); view.toPlace(); view.pendingPlace = null }
                            view.laidOut = true
                            stop()
                            return
                        }
                        view.displayMarginBeginning += step; view.displayMarginEnd += step
                        view.forceLayout()
                    }
                }
            }
            Connections { target: root.c; function onMessagesChanged() { conversation.reload() } }
            Component.onCompleted: { turnWidth = width; reload() }
            property bool following: true
            property bool settling: false
            // Worked out when asked: in onContentYChanged the binding below may not have caught up yet.
            function atEnd() { return contentHeight <= height || contentY + height >= contentHeight + originY - 24 }
            readonly property bool nearEnd: atEnd()
            function toEnd() { following = true; settling = true; positionViewAtEnd(); settling = false }
            // Where it is read, kept for its conversation whenever it moves (AiController.keepPlace): the turn at the top
            // and how far into it, or its end while following.
            function keepPlace() {
                if (!root.c || !shownThread.length || shownThread !== root.c.threadId || pendingPlace) return
                if (following || !count || atEnd()) { root.c.keepPlace(shownThread, {end: true}); return }
                let index = indexAt(1, contentY)
                if (index < 0) index = indexAt(1, contentY + spacing + 1)
                const top = index >= 0 ? itemAtIndex(index) : null
                root.c.keepPlace(shownThread, top ? {index: index, offset: contentY - top.y} : null)
            }
            function follow() { if (following) Qt.callLater(toEnd) }
            // The question an answer replies to: the nearest user turn above it.
            function toQuestion(index) {
                const list = root.c ? root.c.messages : []
                let at = index
                while (at > 0 && list[at].role !== "user") --at
                // It stops following even when the question is on the last screen.
                settling = true
                positionViewAtIndex(at, ListView.Beginning)
                settling = false
                following = false
                keepPlace()
            }
            onContentYChanged: if (!settling) { following = atEnd(); keepPlace() }
            onFollowingChanged: if (following) keepPlace()
            onCountChanged: follow()
            // The turns' column: in a wide chat, about 48 characters of answer wide and centred (Settings ›
            // AI › Answer text); the view itself stays full width, so it scrolls anywhere.
            readonly property real column: Theme.answerWidth > 0 ? Math.min(turnWidth, Theme.answerWidth) : turnWidth
            readonly property real inset: (turnWidth - column) / 2
            delegate: Item {
                id: turn
                required property string json
                required property int index
                readonly property var modelData: JSON.parse(json)
                width: conversation.turnWidth
                height: message.height
                ColumnLayout {
                    id: message
                    readonly property var modelData: turn.modelData
                    readonly property int index: turn.index
                    // An answer's text and the notes it proposes.
                    readonly property var parts: modelData.role === "assistant" && root.c ? root.c.noteBlocks(modelData.content) : ({text: "", notes: [], marks: [], plain: ""})
                    // The last question and its answer can be edited or asked again (AiController.canRedo).
                    readonly property bool lastTurn: !!root.c && root.c.canRedo && index >= root.c.messages.length - 2
                    x: conversation.inset
                    width: conversation.column
                    spacing: 4
                    HoverHandler { id: messageHover }
                    // What went with the question, above it.
                    Flow {
                        readonly property var sent: message.modelData.role === "user" ? root.sentAttachments(message.modelData) : []
                        objectName: "aiSent-" + message.index
                        visible: sent.length > 0
                        Layout.fillWidth: true
                        Layout.leftMargin: Math.min(40, conversation.column * 0.12)
                        // Right-aligned like the question; filled from the right, so the list is reversed.
                        layoutDirection: Qt.RightToLeft
                        spacing: 4
                        Repeater {
                            model: parent.sent.slice().reverse()
                            delegate: AttachmentChip {
                                required property int index
                                objectName: "aiSentChip-" + message.index + "-" + index
                            }
                        }
                    }
                    Bubble {
                        visible: message.modelData.role === "user"
                        objectName: "aiQuestion-" + message.index
                        text: message.modelData.display || ""
                        // Beside the last question while the pointer is on it.
                        IconButton {
                            objectName: "aiEditQuestion"
                            visible: message.lastTurn && message.modelData.role === "user" && !root.c.editing.length && (messageHover.hovered || hovered)
                            anchors.right: parent.left; anchors.rightMargin: 2; anchors.verticalCenter: parent.verticalCenter
                            implicitWidth: 24; implicitHeight: 24; glyphSize: Theme.fontBody
                            icon.name: "edit"; description: qsTr("Edit question")
                            onClicked: root.c.editLast()
                        }
                    }
                    ThinkingFold {
                        readonly property var context: message.modelData.context || ({})
                        objectName: "aiThought-" + message.index
                        Layout.fillWidth: true
                        summary: message.modelData.role === "assistant" ? (context.thinking || "") : ""
                        seconds: context.thinkingSeconds || 0
                    }
                    AnswerText {
                        visible: message.modelData.role === "assistant" && message.parts.text.length > 0
                        objectName: "aiMessage-" + message.index
                        Layout.fillWidth: true
                        markdown: visible ? message.parts.text : ""
                    }
                    Repeater {
                        model: message.modelData.role === "assistant" ? message.parts.notes : []
                        delegate: NoteCard {
                            required property var modelData
                            required property int index
                            Layout.fillWidth: true
                            objectName: "aiNoteCard-" + message.index + "-" + index
                            block: modelData
                            messageIndex: message.index
                            blockIndex: index
                        }
                    }
                    // Made only for an answer that proposes marks: the card reads the paper's marks on each change.
                    Loader {
                        active: message.modelData.role === "assistant" && message.parts.marks.length > 0
                        visible: active
                        Layout.fillWidth: true
                        sourceComponent: Component {
                            MarksCard {
                                objectName: "aiMarksCard-" + message.index
                                marks: message.parts.marks
                                messageIndex: message.index
                            }
                        }
                    }
                    Label {
                        objectName: "aiCutOff-" + message.index
                        readonly property var context: message.modelData.context || ({})
                        visible: message.modelData.role === "assistant" && !!(context.cutOff || context.stopped || context.interrupted)
                        text: context.closed ? (message.modelData.content.length ? qsTr("Owelk was closed before the answer finished.") : qsTr("Owelk was closed before the answer came."))
                            : context.stopped ? qsTr("Stopped.") : context.interrupted ? qsTr("The connection ended before the answer did.") : qsTr("Stopped at the length limit.")
                        textFormat: Text.PlainText; color: Theme.textTertiary; font.pixelSize: Theme.fontSmall
                    }
                    // Nothing to copy or keep when Owelk closed before the answer came; the last can be asked again.
                    RowLayout {
                        readonly property bool written: (message.modelData.content || "").length > 0
                        visible: message.modelData.role === "assistant" && (written || message.lastTurn)
                        spacing: 0
                        IconButton { visible: parent.written; icon.name: "copy"; description: qsTr("Copy answer"); glyphSize: Theme.fontBody; onClicked: researchStore.copyText(message.parts.plain) }
                        // A new note, or one of the notes about this paper (a menu when there are some).
                        IconButton {
                            id: saveNoteButton
                            objectName: "aiSaveNote-" + message.index
                            visible: parent.written
                            icon.name: "export"; description: qsTr("Save as note"); glyphSize: Theme.fontBody
                            onClicked: {
                                const notes = root.c.paperNotes()
                                if (!notes.length) { root.c.saveAsNote(message.index); return }
                                saveNoteMenu.notes = notes
                                saveNoteMenu.popup(saveNoteButton, 0, saveNoteButton.height)
                            }
                            Menu {
                                id: saveNoteMenu
                                objectName: "aiSaveNoteMenu"
                                property var notes: []
                                MenuItem { objectName: "aiSaveNewNote"; text: qsTr("New Note"); onTriggered: root.c.saveAsNote(message.index) }
                                MenuSeparator {}
                                Instantiator {
                                    model: saveNoteMenu.notes
                                    delegate: MenuItem {
                                        required property var modelData
                                        text: qsTr("Add to \u201c") + modelData.title + "\u201d"
                                        onTriggered: root.c.saveAsNote(message.index, modelData.id)
                                    }
                                    onObjectAdded: function(index, item) { saveNoteMenu.insertItem(index + 2, item) }
                                    onObjectRemoved: function(index, item) { saveNoteMenu.removeItem(item) }
                                }
                            }
                        }
                        IconButton {
                            objectName: "aiToQuestion-" + message.index
                            visible: parent.written
                            icon.name: "toQuestion"; description: qsTr("Back to the question"); glyphSize: Theme.fontBody
                            onClicked: conversation.toQuestion(message.index)
                        }
                        IconButton {
                            objectName: "aiAskAgain"
                            visible: message.lastTurn
                            icon.name: "reload"; description: qsTr("Ask again"); glyphSize: Theme.fontBody
                            onClicked: root.c.askAgain()
                        }
                        // A new conversation with the turns up to here (in a chat tab, in a tab of its own).
                        IconButton {
                            objectName: "aiBranch-" + message.index
                            visible: parent.written
                            icon.name: "add"; description: qsTr("New chat from here"); glyphSize: Theme.fontBody
                            onClicked: {
                                const id = root.c.branchFrom(message.index)
                                if (!id.length) return
                                if (root.inTab && root.c.workspace) root.c.workspace.openAiThread(id, true)
                                else root.c.openThread(id)
                            }
                        }
                    }
                    // Under the last answer: questions it suggests asking next; a click asks one.
                    Flow {
                        id: followUps
                        objectName: "aiFollowUps"
                        readonly property var questions: message.modelData.role === "assistant" && message.lastTurn && !root.c.editing.length
                            ? (message.modelData.context || {}).followUps || [] : []
                        visible: questions.length > 0
                        Layout.fillWidth: true
                        spacing: 4
                        Repeater {
                            model: followUps.questions
                            delegate: Chip {
                                required property string modelData
                                required property int index
                                objectName: "aiFollowUp-" + index
                                width: Math.min(implicitWidth, followUps.width)
                                text: modelData
                                onClicked: { const question = modelData; Qt.callLater(function() { root.c.send(question) }) }
                            }
                        }
                    }
                }
            }
            footer: ColumnLayout {
                x: conversation.inset
                width: conversation.column
                spacing: 4
                Bubble {
                    visible: root.c && root.c.pendingQuestion.length > 0
                    objectName: "aiPendingQuestion"
                    Layout.topMargin: 10
                    text: root.c ? root.c.pendingQuestion : ""
                }
                ThinkingFold {
                    objectName: "aiThinking"
                    Layout.fillWidth: true
                    live: root.c && root.c.streaming && root.c.answer.length === 0
                    visible: root.c && root.c.streaming && (live || shown)
                    summary: root.c ? root.c.thinkingText : ""
                    seconds: root.c ? root.c.thinkingSeconds : 0
                    onSummaryChanged: conversation.follow()
                }
                AnswerText {
                    id: liveAnswer
                    objectName: "aiAnswer"
                    // The answer as drawn: while it streams, at most every 50 ms (each drawing converts the whole
                    // answer so far to rich text and lays it out again); emptied at once for a new question.
                    property string drawn: root.c ? root.c.answer : ""
                    Timer { id: liveRedraw; interval: 50; onTriggered: liveAnswer.drawn = root.c ? root.c.answer : "" }
                    Connections {
                        target: root.c
                        function onAnswerChanged() {
                            if (!root.c.answer.length) { liveRedraw.stop(); liveAnswer.drawn = "" }
                            else if (!liveRedraw.running) liveRedraw.start()
                        }
                    }
                    readonly property var parts: root.c && drawn.length ? root.c.noteBlocks(drawn) : ({text: "", notes: [], marks: [], preparing: false, preparingMarks: false})
                    visible: parts.text.length > 0
                    Layout.fillWidth: true
                    markdown: visible ? parts.text : ""
                    onTextChanged: conversation.follow()
                }
                // Asked while the answer above was coming: each goes next, in order (× takes one back); Send now
                // stops that answer and sends this one first. After a Stop or a failure they wait for Send.
                Repeater {
                    model: root.c ? root.c.queuedHere : []
                    onCountChanged: conversation.follow()
                    delegate: RowLayout {
                        id: waiting
                        required property var modelData
                        required property int index
                        objectName: "aiQueued-" + index
                        Layout.fillWidth: true
                        Layout.topMargin: 4
                        spacing: 4
                        Item { Layout.fillWidth: true }
                        Label {
                            text: root.c && root.c.streaming ? qsTr("Next") : qsTr("Waiting")
                            font.pixelSize: Theme.fontCaption; color: Theme.textTertiary
                        }
                        Bubble {
                            Layout.maximumWidth: conversation.column * .75
                            text: waiting.modelData.question
                            opacity: .7
                        }
                        Button {
                            objectName: "aiQueuedSend-" + waiting.index
                            readonly property bool now: root.c && root.c.streaming
                            enabled: root.c && !root.c.sendingNow.length
                            flat: true; font.pixelSize: Theme.fontSmall; implicitHeight: Theme.controlHeightSmall
                            text: now ? qsTr("Send now") : qsTr("Send")
                            ToolTip.visible: now && hovered; ToolTip.delay: 450
                            ToolTip.text: qsTr("Stop the answer above and send this now")
                            onClicked: root.c.sendNow(waiting.index)
                        }
                        IconButton {
                            objectName: "aiQueuedRemove-" + waiting.index
                            icon.name: "close"; glyphSize: Theme.fontSmall
                            implicitWidth: 22; implicitHeight: 22
                            description: qsTr("Do not ask this")
                            onClicked: root.c.unqueue(waiting.index)
                        }
                    }
                }
                Label {
                    objectName: "aiPreparingNote"
                    visible: liveAnswer.parts.notes.length > 0 || liveAnswer.parts.marks.length > 0 || liveAnswer.parts.preparing
                    text: liveAnswer.parts.preparingMarks || (liveAnswer.parts.marks.length > 0 && !liveAnswer.parts.preparing) ? qsTr("Writing marks for the paper…") : qsTr("Writing a note…")
                    textFormat: Text.PlainText; color: Theme.textTertiary; font.pixelSize: Theme.fontSmall
                }
                Label {
                    objectName: "aiError"
                    visible: root.c && root.c.error.length > 0
                    Layout.fillWidth: true; Layout.topMargin: 6
                    text: root.c ? root.c.error : ""; wrapMode: Text.WrapAtWordBoundaryOrAnywhere; textFormat: Text.PlainText
                    color: Theme.danger; font.pixelSize: Theme.fontSmall
                }
                // A paper translated a page at a time: the next page, in the same thread.
                Button {
                    objectName: "aiTranslateNext"
                    visible: root.c && root.c.canTranslateNext
                    Layout.topMargin: 4
                    text: root.c ? qsTr("Translate Page ") + (root.c.translatePage + 2) : ""
                    icon.name: "forward"
                    onClicked: root.c.translateNext()
                }
                Button {
                    objectName: "aiOpenSettings"
                    visible: root.c && root.c.error.indexOf("Settings") >= 0
                    text: qsTr("Open Settings…"); implicitHeight: Theme.rowHeight - 2
                    onClicked: root.settingsRequested()
                }
            }
            Label {
                id: emptyHint
                objectName: "aiEmptyHint"
                anchors.centerIn: parent
                width: parent.width - 16
                visible: conversation.count === 0 && !!root.c && !root.c.streaming && !root.c.pendingQuestion.length && !root.c.error.length
                text: qsTr("Ask about the paper, or a selection, page or figure. Earlier chats are in Threads.")
                wrapMode: Text.WrapAtWordBoundaryOrAnywhere; horizontalAlignment: Text.AlignHCenter
                color: Theme.textTertiary; font.pixelSize: Theme.fontSmall
            }
            // A new chat about a paper: a reading guide in one click (an overview, then marks for its key passages).
            Button {
                objectName: "aiReadingGuide"
                anchors.top: emptyHint.bottom; anchors.topMargin: 10
                anchors.horizontalCenter: parent.horizontalCenter
                visible: emptyHint.visible && root.c.guidePaper().toString().length > 0
                implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                text: qsTr("Reading Guide")
                ToolTip.visible: hovered; ToolTip.delay: 450
                ToolTip.text: qsTr("An overview of the paper and the order to read it, with marks for its key passages")
                onClicked: root.c.begin({action: "guide", scope: "paper", source: root.c.guidePaper(), page: 0, label: "Reading Guide"})
            }
            // Scrolled up while newer text sits below: one click back to the latest.
            IconButton {
                id: toLatest
                objectName: "aiToLatest"
                anchors.horizontalCenter: parent.horizontalCenter
                anchors.bottom: parent.bottom; anchors.bottomMargin: 8
                z: 2
                visible: !conversation.nearEnd && conversation.count > 0
                icon.name: "toLatest"; description: qsTr("Go to the latest")
                background: Rectangle {
                    implicitWidth: Theme.controlHeight; implicitHeight: Theme.controlHeight
                    radius: height / 2
                    color: toLatest.hovered ? Theme.hover : Theme.raised
                    border.color: Theme.border
                }
                onClicked: conversation.toEnd()
            }
        }
        // An edited question: sent, it replaces the last turn.
        RowLayout {
            objectName: "aiEditing"
            visible: !!root.c && root.c.editing.length > 0
            Layout.fillWidth: true; Layout.minimumWidth: 0
            Layout.leftMargin: conversation.inset; Layout.rightMargin: conversation.inset
            spacing: 4
            Icon { name: "edit"; size: Theme.fontSmall; color: Theme.textSecondary }
            Label {
                Layout.fillWidth: true; Layout.minimumWidth: 0
                text: qsTr("Editing the last question; sending replaces it and its answer.")
                elide: Text.ElideRight; color: Theme.textSecondary; font.pixelSize: Theme.fontCaption
            }
            IconButton {
                objectName: "aiCancelEdit"
                implicitWidth: 22; implicitHeight: 22; glyphSize: Theme.fontSmall
                icon.name: "close"; description: qsTr("Cancel editing")
                onClicked: root.c.cancelEdit()
            }
        }
        // Attachments for the next turn; × removes one. Images show a thumbnail.
        Flow {
            id: attachmentRow
            objectName: "aiAttachments"
            Layout.fillWidth: true; Layout.minimumWidth: 0
            Layout.leftMargin: conversation.inset; Layout.rightMargin: conversation.inset
            spacing: 4
            visible: root.c && root.c.attachments.length > 0
            Repeater {
                model: root.c ? root.c.attachments : []
                delegate: AttachmentChip {
                    required property int index
                    objectName: "aiChip-" + modelData.kind + (modelData.kind === "image" || modelData.kind === "extra" ? "-" + modelData.index : "")
                    removable: !modelData.fixed
                    onRemoved: { const kind = modelData.kind, at = modelData.index; Qt.callLater(function() { root.c.detach(kind, at) }) }
                }
            }
            // Several papers or a collection: each read whole for the next question (a request per paper, then
            // the answer from what each says) instead of an overview of each and passages.
            Chip {
                objectName: "aiReadEach"
                visible: root.c && root.c.readEachOffered && root.c.readEachCount >= 2
                enabled: root.c && root.c.readEachCount <= 8
                checked: root.c && root.c.readsEach
                text: enabled ? qsTr("Read each paper in full") : qsTr("Read each in full: up to 8 papers")
                ToolTip.text: qsTr("One request per paper, then the answer from what each says. Slower, and uses more of your AI allowance.")
                onClicked: root.c.setReadEach(!checked)
            }
        }
        // The question box grows with its text up to a limit, then scrolls (the scroll bar shows only
        // while scrolling). From three lines on, the corner button makes it taller or back.
        Item {
            id: composer
            objectName: "aiComposer"
            property bool expanded: false
            readonly property bool tall: question.lineCount >= 3
            readonly property real limit: expanded ? Math.max(140, root.height * 0.5) : 140
            Layout.minimumWidth: 0
            Layout.fillWidth: true
            Layout.leftMargin: conversation.inset; Layout.rightMargin: conversation.inset
            // Expanded, the box keeps its larger height (like Zed or ChatGPT) until collapsed or sent.
            Layout.preferredHeight: expanded ? limit : Math.min(limit, Math.max(56, question.implicitHeight))
            onTallChanged: if (!tall) expanded = false
            ScrollView {
                id: questionScroll
                objectName: "aiQuestionScroll"
                anchors.fill: parent
                ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
                TextArea {
                    id: question
                    objectName: "aiQuestion"
                    // A click elsewhere in the window takes the cursor out (Main.qml); the box, its
                    // attachments and the bar under it (send, model, attach) keep it.
                    property bool releaseFocusOnOutsidePress: true
                    property var keepFocusWithin: [composer, attachmentRow, bar]
                    placeholderText: root.c && root.c.suggestion.length ? root.c.suggestion : root.c && root.c.spec.scope === "library" ? (root.c.spec.collection ? qsTr("Ask this collection…") : qsTr("Ask your library…")) : root.c && root.c.threadId.length ? qsTr("Ask a follow-up…") : qsTr("Ask about the paper…")
                    wrapMode: TextEdit.Wrap
                    font.pixelSize: Theme.answerSize - 1
                    rightPadding: composer.tall ? 28 : 8
                    // Typing with nothing open starts a chat about the paper in the reader (its chip shows).
                    onActiveFocusChanged: if (activeFocus && root.c) root.c.ensureConversation()
                    // The conversation keeps what is typed (AiController.draft): another one opened shows its own.
                    onTextChanged: if (root.c) root.c.draft = text
                    // Return sends (while an answer is coming, it waits to go next), Shift+Return adds a line; pasting
                    // an image attaches it.
                    Keys.onPressed: function(event) {
                        if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter) && !(event.modifiers & Qt.ShiftModifier)) {
                            Qt.inputMethod.commit() // the last Korean character may still be composing
                            if (root.c.streaming ? root.c.queue(text) : root.c.send(text)) { text = ""; composer.expanded = false }
                            event.accepted = true
                        } else if (event.key === Qt.Key_Right && !(event.modifiers & (Qt.ShiftModifier | Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier))
                                   && !text.length && !preeditText.length && root.c.suggestion.length) {
                            // The grey suggestion becomes text to change.
                            text = root.c.suggestion
                            cursorPosition = text.length
                            event.accepted = true
                        } else if (event.matches(StandardKey.Paste) && root.c.pasteImage()) {
                            event.accepted = true
                        }
                    }
                }
            }
            IconButton {
                objectName: "aiComposerSize"
                visible: composer.tall
                anchors.top: parent.top; anchors.right: parent.right; anchors.margins: 3
                implicitWidth: 22; implicitHeight: 22; glyphSize: Theme.fontSmall
                icon.name: composer.expanded ? "collapse" : "expand"
                description: composer.expanded ? qsTr("Smaller question box") : qsTr("Larger question box")
                onClicked: { composer.expanded = !composer.expanded; question.forceActiveFocus() }
            }
        }
        // Composer bar, one row: context, model, reasoning effort, fast mode, web search, Send. When the panel
        // is narrow the model name is shortened first, then the gaps, then every control is a little narrower;
        // every control stays visible.
        RowLayout {
            id: bar
            Layout.fillWidth: true; Layout.minimumWidth: 0
            Layout.leftMargin: conversation.inset; Layout.rightMargin: conversation.inset
            readonly property int controls: 3 + (effortButton.visible ? 1 : 0) + (fastButton.visible ? 1 : 0) + (webSearchButton.visible ? 1 : 0)
            // Its width from the column around it, which is set before the bar's own (no second layout pass).
            readonly property real room: parent.width - conversation.inset * 2
            readonly property real controlWidth: Math.min(Theme.iconButton, Math.floor(room / controls))
            // A gap after each control (the last before the space that pushes Send to the right).
            spacing: Math.max(0, Math.min(room < Theme.fontBody * 16 ? 2 : 4, Math.floor((room - controls * Theme.iconButton) / controls)))
            IconButton {
                id: attachButton
                objectName: "aiAttachButton"
                Layout.maximumWidth: bar.controlWidth
                icon.name: "attach"
                description: qsTr("Add context")
                onClicked: attachMenu.popup(attachButton, 0, -attachMenu.implicitHeight)
                Menu {
                    id: attachMenu
                    objectName: "aiAttachMenu"
                    MenuItem { objectName: "aiAttachPaper"; text: qsTr("This Paper"); enabled: root.c && root.c.reader !== null && root.c.reader.source.toString().length > 0; onTriggered: root.c.attachPaper() }
                    // The GitHub repositories the paper in the reader names, only when it does (named when several).
                    Instantiator {
                        model: root.c && root.c.reader ? root.c.reader.githubLinks : []
                        delegate: MenuItem {
                            required property string modelData
                            objectName: "aiAttachCode"
                            text: qsTr("Code") + (root.c && root.c.reader && root.c.reader.githubLinks.length > 1 ? " · " + modelData.split("/").slice(3).join("/") : "")
                            onTriggered: { root.c.attachCode({source: root.c.reader.source, repository: modelData}); root.focusQuestion() }
                        }
                        onObjectAdded: function(index, item) { attachMenu.insertItem(1 + index, item) }
                        onObjectRemoved: function(index, item) { attachMenu.removeItem(item) }
                    }
                    MenuItem { objectName: "aiAttachPapers"; text: qsTr("Papers…"); onTriggered: picker.begin("papers") }
                    MenuItem { objectName: "aiAttachCollection"; text: qsTr("Collection…"); onTriggered: picker.begin("collection") }
                    MenuItem { objectName: "aiAttachLibrary"; text: qsTr("Whole Library"); onTriggered: root.c.attachCollection("", "") }
                    MenuItem { objectName: "aiAttachNote"; text: qsTr("Note…"); onTriggered: picker.begin("notes") }
                    MenuSeparator {}
                    MenuItem { objectName: "aiAttachRegion"; text: qsTr("Region of the PDF…"); enabled: root.c && root.c.reader !== null; onTriggered: root.c.captureRegion() }
                    MenuItem { objectName: "aiAttachImage"; text: qsTr("Image…"); onTriggered: imageDialog.open() }
                }
            }
            Chip {
                id: modelButton
                trailingIcon: "down"
                Layout.fillWidth: true
                Layout.minimumWidth: bar.controlWidth
                Layout.maximumWidth: implicitWidth
                objectName: "aiModelButton"
                text: root.c ? root.c.modelLabel : ""
                ToolTip.text: qsTr("Model")
                onClicked: { root.c.loadModels(); modelFilter.text = ""; modelMenu.open() }
            }
            Chip {
                id: effortButton
                trailingIcon: "down"
                objectName: "aiEffortButton"
                Layout.maximumWidth: compact ? bar.controlWidth : Theme.fontBody * 7
                visible: root.c && root.c.efforts.length > 0
                // A narrow panel shows a gauge instead of the effort's name.
                compact: bar.width < Theme.fontBody * 22
                icon.name: "effort"
                text: root.c ? root.c.effortName(root.c.effectiveEffort) : ""
                ToolTip.text: qsTr("Reasoning effort")
                onClicked: effortMenu.popup(effortButton, 0, -effortMenu.implicitHeight)
                Menu {
                    id: effortMenu
                    objectName: "aiEffortMenu"
                    Instantiator {
                        model: root.c ? root.c.efforts : []
                        delegate: MenuItem {
                            required property string modelData
                            objectName: "aiEffort-" + modelData
                            text: root.c.effortName(modelData)
                            checkable: true; checked: root.c.effectiveEffort === modelData
                            onTriggered: root.c.setEffort(modelData)
                        }
                        onObjectAdded: function(index, item) { effortMenu.insertItem(index, item) }
                        onObjectRemoved: function(index, item) { effortMenu.removeItem(item) }
                    }
                }
            }
            IconButton {
                id: fastButton
                objectName: "aiFastButton"
                Layout.maximumWidth: bar.controlWidth
                visible: root.c && root.c.fastAvailable
                icon.name: "fast"
                checkable: true
                checked: root.c && root.c.effectiveFast
                description: qsTr("Fast mode")
                onClicked: root.c.setFast(checked)
            }
            // The provider's own web search, for recent work and what the paper does not say.
            IconButton {
                id: webSearchButton
                objectName: "aiWebSearchButton"
                Layout.maximumWidth: bar.controlWidth
                visible: root.c && root.c.webSearchAvailable
                icon.name: "globe"
                checkable: true
                checked: root.c && root.c.searchesWeb
                description: checked ? qsTr("Web search on: the AI may search the web through %1").arg(root.c ? root.c.providerInfo.sends || "" : "")
                                     : qsTr("Search the web")
                onClicked: root.c.setWebSearch(checked)
            }
            Item { Layout.fillWidth: true; Layout.minimumWidth: 0 }
            IconButton {
                id: sendButton
                objectName: "aiSend"
                Layout.alignment: Qt.AlignBottom
                Layout.maximumWidth: bar.controlWidth; Layout.maximumHeight: bar.controlWidth
                primary: true
                // While an answer comes: Stop, or with a question typed, send it to go next.
                readonly property bool typed: question.text.trim().length > 0
                readonly property bool stopping: root.c && root.c.streaming && !typed
                icon.name: stopping ? "stop" : "send"
                glyphSize: stopping ? Theme.fontSmall : Theme.iconSize
                description: stopping ? qsTr("Stop") : root.c && root.c.streaming ? qsTr("Ask next · ") + Platform.keys("Return") : qsTr("Send · ") + Platform.keys("Return")
                enabled: stopping || typed || (root.c && root.c.attachments.length > 0)
                onClicked: {
                    if (stopping) { root.c.stop(); return }
                    Qt.inputMethod.commit() // the last Korean character may still be composing
                    if (root.c.streaming ? root.c.queue(question.text) : root.c.send(question.text)) question.text = ""
                }
            }
        }
    }
    // Images, PDFs and papers dragged from the Library are attached to the next question: an outline while
    // something is over the panel, and the attachments row lights up once it is dropped.
    DropArea {
        id: drops
        objectName: "aiDrop"
        anchors.fill: parent
        keys: ["text/uri-list", "owelk/paper"]
        onDropped: function(drop) {
            const before = root.c.attachments.length
            if (drop.source && drop.source.paperUrls) root.c.attachPapers(drop.source.paperUrls)
            else {
                const pdfs = drop.urls.filter(function(url) { return /\.pdf$/i.test(url.toString()) })
                if (pdfs.length) root.c.attachPapers(pdfs)
                for (const url of drop.urls) root.c.attachImage(url)
            }
            drop.accept()
            root.attached(root.c.attachments.length > before)
        }
        Rectangle {
            objectName: "aiDropHint"
            anchors.fill: parent; anchors.margins: 4
            visible: drops.containsDrag
            z: 10
            radius: Theme.radiusLarge
            color: "transparent"
            border.width: 2; border.color: Theme.accent
            Label { anchors.centerIn: parent; text: qsTr("Attach"); font.pixelSize: Theme.fontSmall; color: Theme.textSecondary }
        }
    }
    // The attachments row lights up after a drop (once laid out); nothing new (already attached, not a
    // picture or PDF) says so.
    function attached(added) {
        if (added) { flashLater.restart(); return }
        researchStore.notify(qsTr("Nothing new to attach: pictures and PDFs only, each once."))
    }
    Timer {
        id: flashLater
        interval: 30
        onTriggered: {
            const at = attachmentRow.mapToItem(root, 0, 0)
            attachedFlash.x = at.x - 3; attachedFlash.y = at.y - 3
            attachedFlash.width = attachmentRow.width + 6; attachedFlash.height = attachmentRow.height + 6
            flashFade.restart()
        }
    }
    Rectangle {
        id: attachedFlash
        objectName: "aiAttachedFlash"
        z: 5
        radius: Theme.radius
        color: Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, .14)
        border.color: Theme.accent; border.width: 2
        opacity: 0
        NumberAnimation on opacity { id: flashFade; running: false; from: 1; to: 0; duration: 1000; easing.type: Easing.InQuad }
    }
    // Papers (open tabs first, then the Library; several can be chosen) or a collection, to ask about.
    Popup {
        id: picker
        objectName: "aiPicker"
        property string mode: "papers"
        property var chosen: []
        function begin(what) { mode = what; chosen = []; pickerFilter.text = ""; open() }
        function toggle(url) { chosen = chosen.indexOf(url) >= 0 ? chosen.filter(function(u) { return u !== url }) : chosen.concat([url]) }
        function attach() {
            if (!chosen.length) return
            const urls = chosen.slice()
            close()
            root.c.attachPapers(urls)
        }
        function choose(row) {
            if (mode === "papers") toggle(row.url)
            else if (mode === "notes") { close(); root.c.attachNote(row.id) }
            else { close(); root.c.attachCollection(row.id, row.name) }
        }
        parent: attachButton
        y: -height - 4
        margins: 6
        width: Math.max(240, Math.min(320, root.width))
        padding: 8
        onOpened: pickerFilter.forceActiveFocus()
        readonly property string needle: pickerFilter.text.trim()
        readonly property var rows: {
            if (!visible || !root.c) return []
            const words = needle.toLowerCase()
            const match = function(name) { return !words.length || name.toLowerCase().indexOf(words) >= 0 }
            if (mode === "notes")
                return researchStore.notes(false).filter(function(n) { return match(n.title || "") && (root.c.spec.noteIds || []).indexOf(n.id) < 0 })
                    .map(function(n) { return {type: "note", id: n.id, name: n.title || qsTr("Untitled note")} })
            if (mode === "collection")
                return researchStore.collections().filter(function(c) { return match(c.name) })
                    .map(function(c) { return {type: "collection", id: c.id, name: c.name, count: c.count} })
            const current = root.c.spec, list = [], seen = {}
            const taken = function(url) {
                return (!!current.source && researchStore.sameSource(current.source, url)) || (current.papers || []).some(function(p) { return researchStore.sameSource(p, url) })
            }
            const tabs = root.c.openTabPapers().filter(function(url) { return !taken(url) })
                .map(function(url) { return {type: "paper", url: url, name: researchStore.displayName(url)} }).filter(function(r) { return match(r.name) })
            if (tabs.length) list.push({type: "section", name: qsTr("Open Tabs")})
            tabs.forEach(function(r) { seen[r.url] = true; list.push(r) })
            const library = researchStore.libraryDocuments({text: needle, limit: 40})
                .map(function(d) { return {type: "paper", url: d.url.toString(), name: d.name} })
                .filter(function(r) { return !seen[r.url] && !taken(r.url) })
            if (library.length) list.push({type: "section", name: qsTr("Library")})
            library.forEach(function(r) { list.push(r) })
            return list
        }
        contentItem: ColumnLayout {
            spacing: 4
            TextField {
                id: pickerFilter
                objectName: "aiPickerFilter"
                Layout.fillWidth: true
                implicitHeight: Theme.controlHeight
                font.pixelSize: Theme.fontSmall
                placeholderText: picker.mode === "papers" ? qsTr("Search papers") : picker.mode === "notes" ? qsTr("Search notes") : qsTr("Search collections")
                Keys.onEscapePressed: picker.close()
                Keys.onReturnPressed: {
                    if (picker.mode === "papers") picker.attach()
                    else { const first = picker.rows.find(function(r) { return r.type === "collection" || r.type === "note" }); if (first) picker.choose(first) }
                }
            }
            ListView {
                id: pickerList
                objectName: "aiPickerList"
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(300, Math.max(contentHeight, Theme.rowHeight))
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                model: picker.rows
                delegate: ItemDelegate {
                    id: pick
                    required property var modelData
                    required property int index
                    readonly property bool section: modelData.type === "section"
                    readonly property bool picked: modelData.type === "paper" && picker.chosen.indexOf(modelData.url) >= 0
                    objectName: "aiPick-" + index
                    width: ListView.view.width
                    implicitHeight: Theme.rowHeight - 2
                    enabled: !section
                    highlighted: picked
                    leftPadding: section ? 4 : 26
                    contentItem: Label {
                        text: pick.modelData.name
                        elide: Text.ElideRight; textFormat: Text.PlainText
                        font.pixelSize: pick.section ? Theme.fontCaption : Theme.fontSmall
                        font.weight: pick.section ? Font.DemiBold : Font.Normal
                        color: pick.section ? Theme.textTertiary : pick.picked ? Theme.selectedText : Theme.text
                    }
                    Icon {
                        visible: !pick.section
                        x: 6; anchors.verticalCenter: parent.verticalCenter
                        name: pick.modelData.type === "collection" ? "folder" : pick.modelData.type === "note" ? "note" : pick.picked ? "check" : "document"
                        size: Theme.fontBody; color: pick.picked ? Theme.selectedText : Theme.textTertiary
                    }
                    onClicked: picker.choose(modelData)
                }
                Label {
                    anchors.centerIn: parent
                    visible: pickerList.count === 0
                    text: picker.mode === "papers" ? qsTr("No paper found.") : picker.mode === "notes" ? qsTr("No note found.") : qsTr("No collection found.")
                    color: Theme.textTertiary; font.pixelSize: Theme.fontSmall
                }
            }
            RowLayout {
                visible: picker.mode === "papers"
                Layout.fillWidth: true
                Label {
                    Layout.fillWidth: true
                    text: picker.chosen.length ? picker.chosen.length + qsTr(" chosen") : qsTr("Up to 3 are read whole; more are searched.")
                    elide: Text.ElideRight; font.pixelSize: Theme.fontCaption; color: Theme.textTertiary
                }
                Button {
                    objectName: "aiPickerAttach"
                    text: qsTr("Attach")
                    highlighted: true
                    enabled: picker.chosen.length > 0
                    implicitHeight: Theme.controlHeightSmall; font.pixelSize: Theme.fontSmall
                    onClicked: picker.attach()
                }
            }
        }
    }
    Native.FileDialog {
        id: imageDialog
        title: qsTr("Attach images")
        fileMode: Native.FileDialog.OpenFiles
        nameFilters: ["Images (*.png *.jpg *.jpeg *.gif *.webp *.heic)"]
        onAccepted: { for (const url of selectedFiles) root.c.attachImage(url) }
    }
    // Model picker: every set-up provider's models, grouped by company, with a filter.
    Popup {
        id: modelMenu
        objectName: "aiModelMenu"
        parent: modelButton
        y: -height - 4
        // Stays inside the window, however narrow the panel.
        margins: 6
        width: Math.max(220, Math.min(300, root.width))
        height: Math.min(440, pickerColumn.implicitHeight + 16)
        padding: 8
        onOpened: modelFilter.forceActiveFocus()
        contentItem: ColumnLayout {
            id: pickerColumn
            spacing: 4
            TextField {
                id: modelFilter
                objectName: "aiModelFilter"
                Layout.fillWidth: true
                implicitHeight: Theme.controlHeight
                font.pixelSize: Theme.fontSmall
                placeholderText: qsTr("Search models")
                Keys.onEscapePressed: modelMenu.close()
            }
            Flickable {
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(360, modelColumn.implicitHeight)
                clip: true
                contentHeight: modelColumn.implicitHeight
                ColumnLayout {
                    id: modelColumn
                    width: parent.width
                    spacing: 1
                    Repeater {
                        model: root.c ? root.c.ai.providers.filter(function(p) { return p.configured || p.id === "ollama" }) : []
                        delegate: ColumnLayout {
                            id: providerSection
                            required property var modelData
                            readonly property string needle: modelFilter.text.trim().toLowerCase()
                            readonly property var list: (root.c.models[modelData.id] || []).filter(function(m) {
                                return !needle.length || (m.name + " " + m.id + " " + providerSection.modelData.name).toLowerCase().indexOf(needle) >= 0
                            })
                            visible: !needle.length || list.length > 0
                            Layout.fillWidth: true
                            spacing: 1
                            Label { text: root.c.companyName(providerSection.modelData.id); font.pixelSize: Theme.fontCaption; font.weight: Font.DemiBold; color: Theme.textTertiary; Layout.topMargin: 4; Layout.leftMargin: 4 }
                            readonly property bool loaded: root.c.models[modelData.id] !== undefined
                            Label {
                                visible: !providerSection.loaded && !providerSection.needle.length
                                text: qsTr("Loading…")
                                font.pixelSize: Theme.fontCaption; color: Theme.textTertiary; Layout.leftMargin: 10
                            }
                            // A provider that lists no models (or is signed out) still runs its own default.
                            ItemDelegate {
                                objectName: "aiModel-" + providerSection.modelData.id + "-default"
                                visible: providerSection.loaded && (root.c.models[providerSection.modelData.id] || []).length === 0 && !providerSection.needle.length
                                Layout.fillWidth: true
                                implicitHeight: Theme.rowHeight - 2
                                highlighted: root.c.ai.provider === providerSection.modelData.id && !root.c.model
                                contentItem: Label { text: qsTr("Default model"); font.pixelSize: Theme.fontSmall; color: Theme.text }
                                onClicked: {
                                    const provider = providerSection.modelData.id, controller = root.c
                                    modelMenu.close()
                                    Qt.callLater(function() { controller.chooseModel(provider, "") })
                                }
                            }
                            Repeater {
                                model: providerSection.list
                                delegate: ItemDelegate {
                                    id: modelRow
                                    required property var modelData
                                    readonly property bool current: root.c.ai.provider === providerSection.modelData.id && root.c.model === modelData.id
                                    objectName: "aiModel-" + providerSection.modelData.id + "-" + modelData.id
                                    Layout.fillWidth: true
                                    implicitHeight: Theme.rowHeight - 2
                                    highlighted: current
                                    // The name, then a small bolt when the model has a fast mode; a check marks the one in use.
                                    contentItem: RowLayout {
                                        spacing: 4
                                        Label { Layout.maximumWidth: modelRow.availableWidth - 40; text: modelRow.modelData.name; elide: Text.ElideRight; font.pixelSize: Theme.fontSmall; color: modelRow.current ? Theme.selectedText : Theme.text }
                                        Icon { visible: !!modelRow.modelData.fast; name: "fast"; size: Theme.fontCaption; color: Theme.textTertiary }
                                        Item { Layout.fillWidth: true }
                                        Icon { visible: modelRow.current; name: "check"; size: Theme.fontBody; color: Theme.selectedText }
                                    }
                                    // Choosing rebuilds this list (the provider list changes), so act after the handler returns.
                                    onClicked: {
                                        const provider = providerSection.modelData.id, model = modelData.id, controller = root.c
                                        modelMenu.close()
                                        Qt.callLater(function() { controller.chooseModel(provider, model) })
                                    }
                                }
                            }
                        }
                    }
                    // Providers that are not set up yet, in one line.
                    ItemDelegate {
                        objectName: "aiModelSetup"
                        readonly property var missing: root.c ? root.c.ai.providers.filter(function(p) { return !p.configured && p.id !== "ollama" }) : []
                        visible: missing.length > 0 && !modelFilter.text.length
                        Layout.fillWidth: true; Layout.topMargin: 4
                        implicitHeight: Theme.rowHeight - 2
                        contentItem: Label {
                            text: qsTr("Set up ") + parent.missing.map(function(p) { return root.c.companyName(p.id) }).join(", ") + "…"
                            elide: Text.ElideRight; font.pixelSize: Theme.fontCaption; color: Theme.textTertiary
                        }
                        onClicked: { modelMenu.close(); root.settingsRequested() }
                    }
                }
            }
        }
    }
}
