import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Dialogs as Native
import Owelk.Ui

// Where the Library's PDFs and other downloads go, what papers and their files are called, what Owelk looks up
// about them, and how long the Trash keeps things.
ColumnLayout {
    id: root
    objectName: "librarySettings"
    spacing: 22
    function downloadFolder() { const f = researchStore.setting("downloadFolder"); return f.length ? f : researchStore.downloadTarget("x").directory }
    Native.FolderDialog {
        id: folderDialog
        title: qsTr("Download folder for web PDFs")
        onAccepted: if (researchStore.setSetting("downloadFolder", researchStore.localPath(selectedFolder))) folderField.text = root.downloadFolder()
    }
    // Read again after a change here.
    property int revision: 0
    Connections { target: researchStore; function onSettingsChanged() { root.revision++ } }
    property bool keepPdfs: researchStore.setting("library.keepPdfs", "1") === "1"
    // Read again after copying or when papers change.
    readonly property int outside: researchStore.documentsRevision >= 0 && !researchStore.copyingPdfs ? researchStore.outsidePdfCount() : 0
    // File names from paper details: every part in its order, on or off ("author,year,title,-arxiv").
    readonly property var nameKeys: ["title", "author", "year", "arxiv"]
    readonly property var nameLabels: ({title: qsTr("Title"), author: qsTr("First author"), year: qsTr("Year"), arxiv: qsTr("arXiv ID")})
    readonly property var nameParts: {
        revision
        const list = researchStore.setting("pdfNames.parts", "title").split(",").filter(function(p) { return p.length })
            .map(function(p) { return {key: p.replace(/^-/, ""), on: p[0] !== "-"} })
            .filter(function(p) { return root.nameKeys.indexOf(p.key) >= 0 })
        root.nameKeys.forEach(function(k) { if (!list.some(function(p) { return p.key === k })) list.push({key: k, on: false}) })
        // Nothing on (or nothing saved): the title, as before.
        if (!list.some(function(p) { return p.on })) list.find(function(p) { return p.key === "title" }).on = true
        return list
    }
    readonly property var namesOn: nameParts.filter(function(p) { return p.on }).map(function(p) { return p.key })
    function saveNames(list) {
        researchStore.setSetting("pdfNames.parts", list.map(function(p) { return (p.on ? "" : "-") + p.key }).join(","))
        revision++
    }
    function moveName(index, step) {
        const list = nameParts.slice(), to = index + step
        if (to < 0 || to >= list.length) return
        const item = list.splice(index, 1)[0]
        list.splice(to, 0, item)
        saveNames(list)
    }
    function switchName(index, on) {
        const list = nameParts.map(function(p) { return {key: p.key, on: p.on} })
        list[index].on = on
        saveNames(list)
    }
    SettingsGroup {
        objectName: "settingsGroup-pdfFiles"
        title: qsTr("Files")
        note: qsTr("Like a note app, Owelk keeps its own copy of every PDF you open, add or download, in its data folder. The original files are never moved or deleted; you can remove them yourself.")
            + (root.keepPdfs ? " " + qsTr("Downloaded PDFs go there too; other downloads go to the folder set here.") : "")
        SettingsRow {
            objectName: "settingsRow-keepPdfs"
            label: qsTr("Keep PDFs in Owelk")
            Switch {
                objectName: "keepPdfs"
                checked: root.keepPdfs
                onToggled: { researchStore.setSetting("library.keepPdfs", checked ? "1" : "0"); root.keepPdfs = checked }
            }
        }
        SettingsRow {
            objectName: "settingsRow-copyPdfs"
            visible: root.keepPdfs && (root.outside > 0 || researchStore.copyingPdfs)
            label: researchStore.copyingPdfs ? qsTr("Copying PDFs…") : root.outside + (root.outside === 1 ? qsTr(" paper still reads its PDF from elsewhere") : qsTr(" papers still read their PDFs from elsewhere"))
            detail: qsTr("Each copy is checked byte for byte before the paper uses it.")
            Button {
                objectName: "copyPdfsIn"
                text: qsTr("Copy Into Owelk")
                enabled: !researchStore.copyingPdfs
                onClicked: researchStore.copyPdfsIntoLibrary()
            }
        }
        SettingsRow {
            objectName: "settingsRow-pdfFolder"
            label: qsTr("PDF folder")
            Button { objectName: "showPapersFolder"; text: qsTr("Show Folder"); onClicked: Qt.openUrlExternally(researchStore.papersFolderUrl()) }
        }
        SettingsRow {
            objectName: "settingsRow-downloadFolder"
            label: root.keepPdfs ? qsTr("Other downloads to") : qsTr("Download to")
            wide: true
            TextField { id: folderField; objectName: "downloadFolderField"; Layout.fillWidth: true; readOnly: true; text: root.downloadFolder() }
            IconButton { icon.name: "open"; description: qsTr("Choose a folder…"); onClicked: folderDialog.open() }
        }
        // PDFs attached to AI chats from elsewhere stay while a chat (in the Trash too), an answer, a note or a mark has
        // them; those nothing has any more go only when asked, on every computer (ResearchStore::cleanUpChatAttachments).
        SettingsRow {
            id: chatFilesRow
            objectName: "settingsRow-chatAttachments"
            readonly property var unused: (researchStore.documentsRevision, researchStore.chatAttachmentCleanup())
            label: qsTr("Unused chat attachments")
            detail: unused.count > 0
                ? unused.count + (unused.count === 1 ? qsTr(" PDF no chat uses any more") : qsTr(" PDFs no chat uses any more"))
                  + (unused.bytes > 0 ? " · " + Math.max(1, Math.round(unused.bytes / 1048576)) + " MB" : "")
                : qsTr("None. A PDF attached to a chat stays while a chat, answer, note or mark uses it.")
            Button {
                objectName: "cleanUpChatAttachments"
                text: qsTr("Clean Up…")
                enabled: chatFilesRow.unused.count > 0
                onClicked: cleanUpConfirm.open()
            }
            ConfirmDialog {
                id: cleanUpConfirm
                objectName: "cleanUpChatAttachmentsConfirm"
                title: qsTr("Remove unused chat attachments?")
                message: chatFilesRow.unused.names.slice(0, 5).join(", ") + (chatFilesRow.unused.count > 5 ? ", …" : "")
                    + "\n\n" + qsTr("They go from every computer, with the shared folder's copies and pictures no chat has any more. Files you attached from your own folders stay where they are.")
                actionText: qsTr("Remove")
                onConfirmed: researchStore.cleanUpChatAttachments()
            }
        }
    }
    SettingsGroup {
        objectName: "settingsGroup-insights"
        title: qsTr("Paper insights")
        note: qsTr("When enabled, Owelk sends only DOI or arXiv IDs to Semantic Scholar for summaries and citation counts. PDFs and notes are not sent. Checks once a day; refreshes results after 30 days.")
        SettingsRow {
            objectName: "settingsRow-insights"
            label: qsTr("Summaries and citation counts")
            Switch {
                objectName: "libraryInsightsSwitch"
                checked: researchStore.libraryInsights.enabled
                onToggled: researchStore.setSetting("library.insights", checked ? "1" : "0")
            }
        }
        SettingsRow {
            objectName: "settingsRow-arxivVersions"
            label: qsTr("Newer arXiv versions")
            detail: qsTr("Once a day, sends only the arXiv IDs of your papers to arxiv.org to find newer versions.")
            Switch {
                objectName: "arxivVersionsSwitch"
                checked: researchStore.arxivVersions.enabled
                onToggled: researchStore.setSetting("library.arxivVersions", checked ? "1" : "0")
            }
        }
    }
    // Which paper details make a paper's name (shown in Owelk and given to its file), in which order.
    SettingsGroup {
        objectName: "settingsGroup-pdfNames"
        title: qsTr("Paper names")
        note: qsTr("Example: ") + researchStore.sampleFileName(root.namesOn).replace(/\.pdf$/, "")
            + qsTr(". Owelk shows papers by this name (Library, tabs, search); downloads and Rename Now name their files the same way.")
            + " " + qsTr("A downloaded PDF is named from its paper when its first page shows the title; files already in the Library keep their names, and existing files are never overwritten.")
        Repeater {
            model: root.nameParts
            delegate: SettingsRow {
                id: partRow
                required property var modelData
                required property int index
                objectName: "pdfNamePart-" + modelData.key
                label: root.nameLabels[modelData.key]
                opacity: modelData.on ? 1 : .55
                IconButton {
                    objectName: "pdfNameUp-" + partRow.modelData.key
                    icon.name: "up"; description: qsTr("Move up")
                    enabled: partRow.index > 0
                    onClicked: root.moveName(partRow.index, -1)
                }
                IconButton {
                    objectName: "pdfNameDown-" + partRow.modelData.key
                    icon.name: "down"; description: qsTr("Move down")
                    enabled: partRow.index < root.nameParts.length - 1
                    onClicked: root.moveName(partRow.index, 1)
                }
                Switch {
                    objectName: "pdfNameSwitch-" + partRow.modelData.key
                    checked: partRow.modelData.on
                    // One part stays on.
                    enabled: !(partRow.modelData.on && root.namesOn.length === 1)
                    onToggled: root.switchName(partRow.index, checked)
                }
            }
        }
        // PDFs added or opened from elsewhere keep their file names in Owelk's folder until renamed here.
        SettingsRow {
            objectName: "settingsRow-renamePdfs"
            label: qsTr("Kept PDFs")
            detail: qsTr("Rename Owelk's copies the same way. Files outside Owelk's folder are never renamed.")
            Button {
                objectName: "renameKeptPdfs"
                text: qsTr("Rename Now")
                onClicked: researchStore.renamePapersToTitles(researchStore.libraryDocuments({}).map(function(d) { return d.url }))
            }
        }
        SettingsRow {
            objectName: "settingsRow-namePdfs"
            label: qsTr("Downloaded PDFs")
            ComboBox {
                objectName: "webPdfNamesBox"
                Layout.preferredWidth: 260
                model: [qsTr("From the paper"), qsTr("Name from the website")]
                currentIndex: researchStore.setting("web.pdfNames", "title") === "original" ? 1 : 0
                onActivated: function(index) { researchStore.setSetting("web.pdfNames", index === 1 ? "original" : "title") }
            }
        }
    }
    // Papers other programs add with `owelk --add` (PaperIntake). Turning it on is the OK to send them to the AI
    // chosen in Settings › AI, as nobody is asked then.
    SettingsGroup {
        objectName: "settingsGroup-fileAdded"
        title: qsTr("Papers added by command")
        SettingsRow {
            id: filingRow
            objectName: "settingsRow-fileAdded"
            readonly property var ai: researchStore.ai
            readonly property var provider: (root.revision, ai.providers.find(function(p) { return p.id === ai.provider })) || ({})
            readonly property bool usable: !!provider.configured || provider.id === "ollama"
            label: qsTr("File them with AI")
            detail: !usable ? qsTr("Set up AI in Settings › AI first.")
                : qsTr("A paper added with owelk --add goes to a collection that fits, or to a new one. Sends its title, authors, year and abstract and the names of your collections to ") + (provider.sends || provider.name) + "."
            Switch {
                objectName: "fileAddedSwitch"
                enabled: filingRow.usable
                checked: (root.revision, researchStore.setting("library.fileAdded", "0") === "1" && !!filingRow.provider.consented && filingRow.usable)
                onToggled: {
                    // Read first: the consent is a setting too, and saving it reads this switch again.
                    const on = checked
                    if (on) researchStore.ai.giveConsent(researchStore.ai.provider)
                    researchStore.setSetting("library.fileAdded", on ? "1" : "0")
                }
            }
        }
    }
    SettingsGroup {
        objectName: "settingsGroup-trash"
        title: qsTr("Trash")
        SettingsRow {
            objectName: "settingsRow-trash"
            label: qsTr("Empty the Trash")
            detail: qsTr("Deleted papers, notes and AI conversations wait in Library › Trash until then")
            ComboBox {
                objectName: "trashDaysBox"
                Layout.preferredWidth: 160
                readonly property var days: [7, 30, 0]
                model: [qsTr("After 7 days"), qsTr("After 30 days"), qsTr("Never")]
                currentIndex: Math.max(0, days.indexOf(researchStore.trashDays()))
                onActivated: function(index) { researchStore.setSetting("trash.days", String(days[index])) }
            }
        }
    }
}
