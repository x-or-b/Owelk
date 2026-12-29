import QtQuick
import QtTest
import Owelk.Ui
import QtQuick.Pdf
import "../qml" as App
import "../qml/WorkspaceTree.js" as Tree

Item {
    width: 1440; height: 930
    App.Main { id: workspace }
    Component { id: followAuthorComponent; App.FollowAuthorDialog {} }
    TestCase {
        name: "Library"
        when: windowShown
        function cleanupTestCase() { workspace.visible = false }
        function init() {
            workspace.width = 1440; workspace.height = 930
            workspace.documents.restore({})
            workspace.homeVisible = true
        }
        function visualChild(item, name) {
            if (!item) return null
            if (item.objectName === name) return item
            const children = item.children || []
            for (let i = 0; i < children.length; ++i) { const found = visualChild(children[i], name); if (found) return found }
            return null
        }
        function activeTab() {
            const d = workspace.documents, g = Tree.find(d.tree, d.activeGroup)
            return g.tabs.find(function(t) { return t.id === g.activeTab })
        }
        function library() {
            let view = null
            tryVerify(function() { view = findChild(workspace.documents.groupView(workspace.documents.activeGroup), "libraryView"); return view !== null && view.width > 0 && view.height > 0 }, 5000)
            return view
        }
        function test_missingDetailsSaysWhatLookUpSends() {
            const paper = testInput.uniqueFixture("missing details.pdf")
            verify(researchStore.rememberDocument(paper))
            verify(researchStore.updateDocumentDetails(paper, {title: "No Authors Here", doi: "10.1/abc"}))
            workspace.homeVisible = false
            workspace.documents.openLibrary({missing: true})
            const view = library()
            tryVerify(function() { return view.rows.some(function(r) { return researchStore.sameSource(r.url, paper) }) })
            verify(visualChild(view, "librarySidebar-missing-true") !== null)
            tryCompare(visualChild(view, "libraryMissingBar"), "visible", true)
            verify(visualChild(view, "libraryLookUpMissing").visible)
            // Nothing is sent from here; given its details, it leaves the view.
            verify(researchStore.updateDocumentDetails(paper, {title: "No Authors Here", authors: "Ada Lovelace", year: "2020", doi: "10.1/abc"}))
            tryVerify(function() { return !view.rows.some(function(r) { return researchStore.sameSource(r.url, paper) }) })
        }
        function test_homeTabForYouGearOpensItsSettings() {
            researchStore.forYou.saveTopics([])
            workspace.homeVisible = false
            workspace.documents.newHomeTab()
            tryCompare(activeTab(), "kind", "home")
            let gear = null
            tryVerify(function() {
                gear = visualChild(workspace.documents.groupView(workspace.documents.activeGroup), "homeForYouHeadingSettings")
                return gear !== null && gear.visible
            })
            gear.clicked()
            const settings = findChild(workspace, "settingsDialog")
            tryCompare(settings, "opened", true)
            compare(settings.page, "foryou")
            settings.close(); tryCompare(settings, "visible", false)
        }
        function test_summariesAreOptInAndRowsGrow() {
            verify(!researchStore.libraryInsights.enabled)
            const paper = testInput.uniqueFixture("insights row.pdf")
            verify(researchStore.rememberDocument(paper))
            verify(researchStore.updateDocumentDetails(paper, {title: "Insights row", doi: "10.1234/insights"}))
            findChild(workspace, "homeView").libraryFilterRequested({})
            const view = library()
            view.query = "10.1234/insights"
            tryVerify(function() { return view.rows.length === 1 })
            const id = view.rows[0].id
            let row = null
            tryVerify(function() { row = findChild(view, "libraryPaper-" + id); return row !== null })
            const plainHeight = row.height
            verify(!findChild(row, "libraryPaperSummary-" + id).visible)
            researchStore.setSetting("citations.baseUrl", testInput.webFixture("/graph/v1").toString())
            researchStore.setSetting("library.insights", "1")
            tryVerify(function() { return view.rows.length === 1 && view.rows[0].tldr !== undefined }, 5000)
            tryVerify(function() { row = findChild(view, "libraryPaper-" + id); return row && row.height > plainHeight })
            compare(findChild(row, "libraryPaperSummary-" + id).text, "A compact summary for the library row.")
            verify(findChild(row, "libraryPaperMeta-" + id).text.indexOf("42 citations") >= 0)
            researchStore.setSetting("library.insights", "0")
            tryVerify(function() { return view.rows.length === 1 && view.rows[0].tldr === undefined })
            tryVerify(function() { row = findChild(view, "libraryPaper-" + id); return row && row.height === plainHeight })
        }
        function test_newerArxivVersionIsAPaperOfItsOwn() {
            const paper = testInput.uniqueFixture("arxiv v1.pdf")
            verify(researchStore.rememberDocument(paper))
            verify(researchStore.updateDocumentDetails(paper, {title: "Versioned Paper", arxiv: "2401.12345v1"}))
            findChild(workspace, "homeView").libraryFilterRequested({})
            const view = library()
            view.query = "Versioned Paper"
            tryVerify(function() { return view.rows.length === 1 })
            const id = view.rows[0].id
            // Off until turned on: nothing asked, nothing shown.
            verify(!researchStore.arxivVersions.enabled)
            verify(view.rows[0].arxivLatest === undefined)
            researchStore.setSetting("arxivVersions.baseUrl", testInput.webFixture("/api").toString())
            researchStore.setSetting("arxivVersions.pdfBaseUrl", testInput.webFixture("/pdf").toString())
            researchStore.setSetting("library.arxivVersions", "1")
            tryVerify(function() { return view.rows.length === 1 && view.rows[0].arxivLatest === 3 }, 5000)
            compare(view.rows[0].arxivVersion, 1)
            let chip = null
            tryVerify(function() { chip = findChild(view, "arxivLatest-" + id); return chip !== null && chip.visible })
            compare(chip.text, "v3 available")
            // Asked first; then v3 comes as a paper of its own, linked to this one, which keeps its file and marks.
            chip.clicked()
            let dialog = null
            tryVerify(function() { dialog = findChild(view, "arxivLatestDialog"); return dialog !== null && dialog.opened })
            dialog.accept()
            view.query = ""
            tryVerify(function() { return researchStore.libraryDocuments({}).some(function(p) { return /2401\.12345v3\.pdf$/.test(p.url.toString()) }) }, 10000)
            const newer = researchStore.libraryDocuments({}).find(function(p) { return /2401\.12345v3\.pdf$/.test(p.url.toString()) })
            const original = researchStore.libraryDocuments({}).find(function(p) { return p.id === id })
            compare(original.url, paper)
            verify(testInput.fileExists(paper))
            verify(researchStore.backlinks("document", newer.id).some(function(b) { return b.id === id }))
            compare(original.arxivNewer.toString(), newer.url.toString())
            researchStore.setSetting("library.arxivVersions", "0")
            tryVerify(function() { return !researchStore.arxivVersions.enabled })
        }
        function test_publishedVersionIsOfferedNotFilledIn() {
            const paper = testInput.uniqueFixture("arxiv published.pdf")
            verify(researchStore.rememberDocument(paper))
            verify(researchStore.updateDocumentDetails(paper, {title: "Published Preprint", arxiv: "2401.12345v3"}))
            researchStore.setSetting("arxivVersions.baseUrl", testInput.webFixture("/api").toString())
            researchStore.setSetting("library.arxivVersions", "1")
            findChild(workspace, "homeView").libraryFilterRequested({})
            const view = library()
            view.query = "Published Preprint"
            tryVerify(function() { return view.rows.length === 1 && view.rows[0].publishedDoi !== undefined }, 5000)
            const id = view.rows[0].id
            // Nothing is changed by itself: the paper still has no DOI.
            compare(researchStore.documentDetails(paper).doi, "")
            let chip = null
            tryVerify(function() { chip = findChild(view, "arxivPublished-" + id); return chip !== null && chip.visible })
            chip.clicked()
            let details = null
            tryVerify(function() { details = findChild(view, "paperDetails"); return details !== null && details.opened })
            // The buttons sit inside the dialog with room below them.
            const save = findChild(details, "saveDetails")
            verify(details.background.height - save.mapToItem(details.background, 0, save.height).y >= 12)
            compare(findChild(details, "detailsPublishedText").text, "Published in Robotics: Science and Systems 2024  ·  DOI 10.15607/RSS.2024.XX.001")
            // Apply fills the form; Save keeps it.
            findChild(details, "applyPublished").clicked()
            compare(researchStore.documentDetails(paper).doi, "")
            findChild(details, "saveDetails").clicked()
            tryCompare(details, "opened", false)
            compare(researchStore.documentDetails(paper).doi, "10.15607/RSS.2024.XX.001")
            tryVerify(function() { return !chip.visible })
            view.query = ""
            researchStore.setSetting("library.arxivVersions", "0")
        }
        function test_wordsListOpensEditsAndRemovesWithUndo() {
            const paper = testInput.uniqueFixture("words paper.pdf")
            verify(researchStore.rememberDocument(paper))
            researchStore.saveWord({source: paper, page: 2, from: Qt.point(150, 185), to: Qt.point(215, 185), term: "occlusion", meaning: "**occlusion** — 가림. Hidden from view."})
            tryVerify(function() { return researchStore.words("occlusion").length === 1 }, 10000)
            findChild(workspace, "homeView").libraryFilterRequested({view: "words"})
            const view = library()
            compare(view.view, "words")
            const words = findChild(view, "libraryWords")
            tryVerify(function() { return words.visible && words.rows.length >= 1 })
            findChild(words, "wordsQuery").text = "occlusion"
            tryCompare(words.rows, "length", 1)
            let row = null
            tryVerify(function() { row = findChild(words, "word-0"); return row !== null })
            compare(findChild(words, "wordMeaning-0").text, "occlusion — 가림. Hidden from view.")
            // Edit the meaning.
            words.rows[0] && findChild(words, "wordMeaningDialog").begin(words.rows[0])
            const dialog = findChild(words, "wordMeaningDialog")
            tryCompare(dialog, "opened", true)
            findChild(dialog, "wordMeaningField").text = "Hidden behind something."
            dialog.accept()
            tryCompare(findChild(words, "wordMeaning-0"), "text", "Hidden behind something.")
            // Removed, then back with Undo.
            const id = words.rows[0].id
            words.remove([id])
            tryCompare(words.rows, "length", 0)
            verify(findChild(words, "wordsUndoBar").visible)
            findChild(words, "wordsUndo").clicked()
            tryCompare(words.rows, "length", 1)
            // A click opens the paper at the word's page.
            mouseClick(findChild(words, "word-0"))
            tryVerify(function() { const t = activeTab(); return t && t.kind !== "library" && researchStore.sameSource(t.source, paper) }, 5000)
            tryCompare(workspace.currentReader, "currentPage", 2, 5000)
            researchStore.removeWords([id])
        }
        function test_readingTimeOnHomeAndInTheLibrary() {
            const paper = testInput.uniqueFixture("reading time.pdf")
            verify(researchStore.rememberDocument(paper))
            const date = function(ago) {
                const d = new Date(); d.setDate(d.getDate() - ago)
                return d.getFullYear() + "-" + String(d.getMonth() + 1).padStart(2, "0") + "-" + String(d.getDate()).padStart(2, "0")
            }
            verify(researchStore.recordReading(paper, date(1), 40 * 60))
            verify(researchStore.recordReading(paper, date(0), 25 * 60))
            // The Home in front (Home tabs closed by earlier tests may still be around, hidden).
            const shownHome = function(item) {
                if (!item || item.visible === false) return null
                if (item.objectName === "homeView") return item
                const children = item.children || []
                for (let i = 0; i < children.length; ++i) { const found = shownHome(children[i]); if (found) return found }
                return null
            }
            let home = null, card = null
            tryVerify(function() { home = shownHome(workspace.contentItem); card = visualChild(home, "homeReading"); return card !== null && card.visible })
            const calendar = researchStore.readingCalendar(7)
            verify(calendar.today >= 25 * 60)
            const minutes = function(seconds) { const m = Math.floor(seconds / 60); return m < 60 ? m + " min" : Math.floor(m / 60) + " h" + (m % 60 ? " " + m % 60 + " min" : "") }
            compare(visualChild(home, "homeReadingToday").text, minutes(calendar.today))
            compare(visualChild(home, "homeReadingWeek").text, minutes(calendar.week))
            compare(visualChild(home, "homeReadingHeading").detail, "2 days in a row")
            // Today is the last square; hovering it says the day, the minutes and the papers.
            const grid = visualChild(home, "homeReadingGrid")
            // Scrolled into view (For You from earlier tests may push it down).
            let flick = card
            while (flick && flick.flicking === undefined) flick = flick.parent
            flick.contentY = Math.max(0, Math.min(flick.contentHeight - flick.height, card.mapToItem(flick.contentItem, 0, 0).y - 20))
            waitForRendering(grid)
            const last = card.cells.length - 1
            mouseMove(grid, Math.floor(last / 7) * 14 + 5, last % 7 * 14 + 5)
            const tip = findChild(grid, "homeReadingDay")
            tryCompare(tip, "visible", true)
            verify(tip.text.indexOf(minutes(calendar.today)) > 0, tip.text)
            mouseMove(grid, -20, -20)
            verify(visualChild(home, "homeReadingCompare").visible)
            // Below: the papers read in the last seven days; a day clicked shows that day's, the arrow keys move it.
            const title = visualChild(home, "homeReadingPapersTitle")
            compare(title.text, "Most read in the last 7 days")
            const headerHeight = visualChild(home, "homeReadingPapersHeader").height
            const paperTime = function() {
                for (let i = 0; i < 5; ++i) {
                    const row = findChild(card, "homeReadingPaper-" + i)
                    if (row && researchStore.sameSource(row.modelData.source, paper)) return row.contentItem.children[2].text
                }
                return ""
            }
            compare(paperTime(), "1 h 5 min")
            // Today, as the squares are now (their count follows the card's width).
            const today = card.cells.length - 1
            mouseClick(grid, Math.floor(today / 7) * 14 + 5, today % 7 * 14 + 5)
            compare(card.chosen, card.cells[today].day)
            verify(title.text.indexOf(minutes(calendar.today)) > 0, title.text)
            tryCompare({get t() { return paperTime() }}, "t", "25 min")
            compare(visualChild(home, "homeReadingPapersHeader").height, headerHeight)
            verify(findChild(card, "homeReadingKeys").focus)
            testInput.keyClick(findChild(card, "homeReadingKeys"), Qt.Key_Up)
            compare(card.chosen, card.cells[today - 1].day)
            tryCompare({get t() { return paperTime() }}, "t", "40 min")
            mouseClick(visualChild(home, "homeReadingWeekButton"))
            compare(card.chosenIndex, -1)
            compare(title.text, "Most read in the last 7 days")
            // Turned off in Settings › General › Home, it is not shown; the boxes after it move up.
            const recentRow = home.placeOf("recent").row
            researchStore.setSetting("home.sections", "-reading")
            tryCompare(card, "visible", false)
            compare(home.placeOf("recent").row, recentRow - 1)
            researchStore.setSetting("home.sections", "")
            tryCompare(card, "visible", true)
            // The Library row and the paper's details show the time read.
            home.libraryFilterRequested({})
            const view = library()
            view.query = "reading time"
            tryVerify(function() { return view.rows.length === 1 })
            const id = view.rows[0].id
            let time = null
            tryVerify(function() { time = findChild(view, "libraryReadTime-" + id); return time !== null && time.visible })
            compare(time.text, "Read for 1 h 5 min")
            // At the row's right, not in the line of authors and year.
            const meta = findChild(view, "libraryPaperMeta-" + id)
            verify(meta.text.indexOf("Read for") < 0, meta.text)
            verify(time.mapToItem(view, 0, 0).x > meta.mapToItem(view, meta.width, 0).x)
            view.query = ""
        }
        function test_readingDotFollowsTheState() {
            // Added, not opened: an accent dot.
            const paper = testInput.copyFixture("reading dot.pdf")
            compare(researchStore.addDocuments([paper], ""), 1)
            workspace.homeVisible = true
            findChild(workspace, "homeView").libraryFilterRequested({})
            let view = library()
            const libraryTab = activeTab().id
            view.query = "reading dot"
            let id = ""
            tryVerify(function() { return view.rows.length === 1 && (id = view.rows[0].id).length > 0 })
            let dot = null
            const findDot = function() { view = library(); dot = findChild(view, "libraryReadingDot-" + id); return dot !== null }
            tryVerify(findDot)
            compare(dot.state, "unread")
            verify(Qt.colorEqual(dot.color, Theme.accent))
            // Read for five minutes: an accent ring while reading, also when the Library comes back. Opened
            // alone, it stays unread.
            workspace.openDocument(paper)
            tryCompare(activeTab(), "kind", undefined)
            compare(researchStore.documentDetails(paper).readingState, "unread")
            verify(researchStore.recordReading(paper, Qt.formatDate(new Date(), "yyyy-MM-dd"), 300))
            workspace.documents.activateTab(libraryTab)
            tryVerify(function() { return findDot() && dot.state === "reading" })
            verify(Qt.colorEqual(dot.color, "transparent"))
            verify(dot.border.width > 0 && Qt.colorEqual(dot.border.color, Theme.accent))
            // Marked read: no mark.
            verify(researchStore.setReadingState(paper, "read"))
            tryVerify(function() { return findDot() && dot.state === "read" })
            compare(dot.opacity, 0)
            view.query = ""
        }
        function test_libraryTabFiltersAndOpensPapers() {
            verify(researchStore.rememberDocument(fixtureSource))
            const second = testInput.copyFixture("library second.pdf")
            verify(researchStore.rememberDocument(second))
            verify(researchStore.setReadingState(second, "read"))
            const home = findChild(workspace, "homeView")
            waitForPolish(home); wait(50) // Home lists many papers in a full run; click once laid out.
            findChild(home, "homeRecentHeading").opened()
            compare(activeTab().kind, "library")
            const view = library()
            tryVerify(function() { return view.rows.length >= 2 })
            const total = view.rows.length
            // Sidebar filters persist with the tab.
            mouseClick(visualChild(view, "librarySidebar-state-read"))
            tryVerify(function() { return view.rows.length >= 1 && view.rows.every(function(r) { return r.readingState === "read" }) })
            compare(activeTab().filter.state, "read")
            verify(Tree.validate(workspace.documents.snapshot().tree, {}, 0))
            mouseClick(visualChild(view, "librarySidebar-all-"))
            tryVerify(function() { return view.rows.length === total })
            // A collection groups papers without copying them.
            const id = researchStore.createCollection("Library test collection")
            verify(researchStore.setDocumentCollection(second, id, true))
            tryVerify(function() { return visualChild(view, "librarySidebar-collection-" + id) !== null })
            mouseClick(visualChild(view, "librarySidebar-collection-" + id))
            tryVerify(function() { return view.rows.length === 1 })
            compare(view.rows[0].url.toString(), second.toString())
            // The star toggles favorites in place.
            const row = view.rows[0]
            mouseClick(visualChild(view, "libraryFavorite-" + row.id))
            tryVerify(function() { return view.rows.length === 1 && view.rows[0].favorite })
            // The query field narrows by title, author or file name.
            mouseClick(visualChild(view, "librarySidebar-all-"))
            visualChild(view, "libraryQuery").text = "library second"
            tryVerify(function() { return view.rows.length === 1 })
            // Clicking a paper opens it as a new tab next to the library.
            mouseClick(visualChild(view, "libraryPaper-" + view.rows[0].id))
            tryCompare(activeTab(), "kind", undefined)
            verify(researchStore.sameSource(activeTab().source, second))
            researchStore.deleteCollection(id)
        }
        function test_libraryStaysAsItWasBehindOtherTabs() {
            workspace.documents.openLibrary({})
            const view = library(), libraryTab = activeTab().id
            const sortBox = visualChild(view, "librarySort")
            sortBox.activated(1)
            compare(view.sort, "added")
            // A paper opened from it, then the Library again: the same view, in the same order. Behind the paper it
            // reads nothing and catches up once shown.
            workspace.openDocument(fixtureSource)
            tryCompare(activeTab(), "kind", undefined)
            verify(!view.visible)
            verify(researchStore.setFavorite(fixtureSource, true))
            tryCompare(view, "stale", true)
            workspace.documents.activateTab(libraryTab)
            compare(library(), view)
            compare(view.sort, "added")
            compare(sortBox.currentIndex, 1)
            tryCompare(view, "stale", false)
            verify(researchStore.setFavorite(fixtureSource, false))
            sortBox.activated(0)
        }
        function visibleChild(item, name) {
            if (!item || !item.visible) return null
            if (item.objectName === name) return item
            for (let i = 0; i < item.children.length; ++i) { const f = visibleChild(item.children[i], name); if (f) return f }
            return null
        }
        function test_libraryPanelFilesTabsIntoCollections() {
            const topic = researchStore.createCollection("Panel Topic")
            workspace.filesVisible = true; workspace.filesSide = "left"
            workspace.documents.restore({})
            workspace.openDocument(fixtureSource)
            tryVerify(function() { return workspace.currentReader && workspace.currentReader.pdfReady }, 10000)
            // Other test files leave other panels in this dock; show the Library panel.
            workspace.setPanelShown("files", true); workspace.closeOthers("files")
            let panel = null
            tryVerify(function() { panel = findChild(workspace, "libraryPanel"); return panel !== null })
            tryVerify(function() { return visibleChild(panel, "panelCollection-Panel Topic") !== null })
            waitForPolish(workspace); wait(50)
            // Drag the open paper's tab onto the collection: it is filed there and stays open.
            const d = workspace.documents
            const tab = Tree.leaves(d.tree)[0].activeTab
            const row = visibleChild(panel, "panelCollection-Panel Topic")
            const point = row.mapToItem(null, row.width / 2, row.height / 2)
            d.dragTitle = "dragged"
            d.dragTab(tab, point.x, point.y)
            compare(d.dropTarget.collection, topic)
            verify(row.highlighted)
            d.finishDrag(false)
            tryVerify(function() { return researchStore.libraryDocuments({collection: topic}).length === 1 })
            verify(Tree.owner(d.tree, tab) !== null, "the tab stays open")
            // Clicking the collection unfolds it to its papers (all of them); a paper there opens.
            const name = researchStore.displayName(fixtureSource)
            mouseClick(visibleChild(panel, "panelCollection-Panel Topic"))
            let paperRow = null
            tryVerify(function() { paperRow = visibleChild(panel, "panelCollectionPaper-" + name); return paperRow !== null })
            verify(researchStore.setting("library.openCollections").indexOf(topic) >= 0, "remembered open")
            mouseClick(paperRow)
            tryVerify(function() { return workspace.currentReader && researchStore.sameSource(workspace.currentReader.source, fixtureSource) })
            // Clicked again it folds; Open in Library (its menu) shows it in the Library.
            mouseClick(visibleChild(panel, "panelCollection-Panel Topic"))
            tryVerify(function() { return visibleChild(panel, "panelCollectionPaper-" + name) === null })
            mouseClick(visibleChild(panel, "panelCollection-Panel Topic"), 20, 10, Qt.RightButton)
            const shelfMenu = findChild(panel, "panelCollectionMenu")
            tryCompare(shelfMenu, "opened", true)
            shelfMenu.itemAt(0).triggered(); shelfMenu.close()
            const view = library()
            tryVerify(function() { return view.filter.collection === topic })
            // Favorites unfold in the panel; Open Library goes to the whole Library.
            mouseClick(visibleChild(panel, "panelFavorites"))
            tryCompare(panel, "favoritesOpen", true)
            mouseClick(visibleChild(panel, "panelFavorites"))
            tryCompare(panel, "favoritesOpen", false)
            mouseClick(visibleChild(panel, "panelOpenLibrary"))
            tryVerify(function() { return Object.keys(view.filter).length === 0 })
            // New and renamed collections from the panel.
            mouseClick(visibleChild(panel, "panelNewCollection"))
            const nameDialog = findChild(panel, "panelCollectionName")
            tryCompare(nameDialog, "opened", true)
            findChild(nameDialog, "panelCollectionNameField").text = "Made in Panel"
            nameDialog.accept()
            tryVerify(function() { return visibleChild(panel, "panelCollection-Made in Panel") !== null })
            researchStore.deleteCollection(researchStore.collections().find(function(c) { return c.name === "Made in Panel" }).id)
            // Sections fold, and stay folded.
            mouseClick(visibleChild(panel, "collectionsSection"))
            tryCompare(panel, "collectionsOpen", false)
            compare(researchStore.setting("library.section.collections"), "0")
            mouseClick(visibleChild(panel, "collectionsSection"))
            tryCompare(panel, "collectionsOpen", true)
            researchStore.deleteCollection(topic)
        }
        function test_deletedPaperWaitsInTheTrash() {
            const copy = testInput.copyFixture("to delete.pdf")
            verify(researchStore.addDocuments([copy], "") === 1)
            workspace.documents.openLibrary({})
            const view = library()
            tryVerify(function() { return view.rows.some(function(r) { return researchStore.sameSource(r.url, copy) }) })
            const row = view.rows.find(function(r) { return researchStore.sameSource(r.url, copy) })
            waitForPolish(view); wait(50)
            mouseClick(visualChild(view, "libraryPaper-" + row.id), 60, 12, Qt.RightButton)
            const menu = findChild(view, "paperMenu")
            tryCompare(menu, "opened", true)
            findChild(menu, "deletePaperOption").triggered()
            tryVerify(function() { return !view.rows.some(function(r) { return researchStore.sameSource(r.url, copy) }) })
            verify(testInput.fileExists(copy), "the PDF file waits with the paper")
            // In the Trash (with notes and AI conversations) until restored.
            mouseClick(visualChild(view, "libraryTrashTab"))
            compare(view.view, "trash")
            tryVerify(function() { return view.trashRows.some(function(r) { return r.kind === "paper" && r.id === row.id }) })
            tryVerify(function() { return findChild(view, "restore-paper-" + row.id) !== null })
            findChild(view, "restore-paper-" + row.id).clicked()
            mouseClick(visualChild(view, "libraryPapersTab"))
            compare(view.view, "papers")
            tryVerify(function() { return view.rows.some(function(r) { return researchStore.sameSource(r.url, copy) }) })
            compare(view.trashCount, 0)
        }
        function test_deleteKeysAskFirst() {
            // The chosen collection: Backspace asks, Return confirms (its papers would stay).
            const id = researchStore.createCollection("Keyboard collection")
            workspace.documents.openLibrary({})
            const view = library()
            tryVerify(function() { return visualChild(view, "librarySidebar-collection-" + id) !== null })
            waitForPolish(view); wait(50)
            mouseClick(visualChild(view, "librarySidebar-collection-" + id))
            compare(view.filter.collection, id)
            // (The click gives the sidebar the keys; offscreen windows are not active, so the test hands it to it.)
            const confirm = findChild(view, "collectionConfirm")
            testInput.keyClick(findChild(view, "librarySidebar"), Qt.Key_Backspace)
            tryCompare(confirm, "opened", true)
            testInput.keyClick(confirm.contentItem, Qt.Key_Return)
            tryVerify(function() { return !researchStore.collections().some(function(c) { return c.id === id }) })
            compare(view.filter.collection, undefined)
            // A row chosen in the Trash: Delete asks; Escape keeps it, Return deletes it for good.
            const note = researchStore.createNote("Keyboard note", "x")
            verify(researchStore.deleteNote(note))
            mouseClick(visualChild(view, "libraryTrashTab"))
            tryVerify(function() { return visualChild(view, "trashed-note-" + note) !== null })
            waitForPolish(view); wait(50)
            mouseClick(visualChild(view, "trashed-note-" + note), 40, 10)
            const purge = findChild(view, "purgeConfirm"), trash = findChild(view, "libraryTrash")
            testInput.keyClick(trash, Qt.Key_Delete)
            tryCompare(purge, "opened", true)
            testInput.keyClick(purge.contentItem, Qt.Key_Escape)
            tryCompare(purge, "visible", false)
            verify(researchStore.note(note).id !== undefined)
            testInput.keyClick(trash, Qt.Key_Delete)
            tryCompare(purge, "opened", true)
            testInput.keyClick(purge.contentItem, Qt.Key_Return)
            tryVerify(function() { return researchStore.note(note).id === undefined })
            mouseClick(visualChild(view, "libraryPapersTab"))
        }
        function test_libraryTabFollowsItsFilter() {
            // After a click in the sidebar, opening the Library with a filter (the Threads panel's Trash, a search
            // result) still switches the open tab, and its list is there at once.
            const note = researchStore.createNote("Waiting note", "x")
            verify(researchStore.deleteNote(note))
            workspace.documents.openLibrary({})
            const view = library()
            tryVerify(function() { return visualChild(view, "librarySidebar-favorite-true") !== null })
            waitForPolish(view); wait(50)
            mouseClick(visualChild(view, "librarySidebar-favorite-true"))
            compare(view.filter.favorite, true)
            workspace.documents.openLibrary({view: "trash"})
            compare(view.view, "trash")
            tryVerify(function() { return view.trashRows.some(function(r) { return r.kind === "note" && r.id === note }) }, 1000)
            workspace.documents.openLibrary({})
            compare(view.view, "papers")
            compare(view.filter.favorite, undefined)
            // A change elsewhere in the tab's group (a background web tab's title) keeps what is chosen.
            view.setSelecting(true)
            view.selection = ["kept"]
            const g = Tree.find(workspace.documents.tree, workspace.documents.activeGroup)
            g.probe = true; workspace.documents.sync()
            compare(view.selection, ["kept"])
            delete g.probe; workspace.documents.sync()
            view.setSelecting(false)
            researchStore.purgeNote(note)
        }
        function test_newCollectionButton() {
            workspace.documents.openLibrary({})
            const view = library()
            tryVerify(function() { return visibleChild(view, "newCollectionButton") !== null })
            waitForPolish(view); wait(50)
            mouseClick(visibleChild(view, "newCollectionButton"))
            const dialog = findChild(view, "collectionDialog")
            tryCompare(dialog, "opened", true)
            findChild(dialog, "collectionName").text = "From the plus button"
            dialog.accept()
            tryVerify(function() { return researchStore.collections().some(function(c) { return c.name === "From the plus button" }) })
            researchStore.deleteCollection(researchStore.collections().find(function(c) { return c.name === "From the plus button" }).id)
        }
        function test_unsortedMultiSelectAndBatchCollection() {
            const one = testInput.copyFixture("topic one.pdf"), two = testInput.copyFixture("topic two.pdf")
            verify(researchStore.rememberDocument(one)); verify(researchStore.rememberDocument(two))
            const topic = researchStore.createCollection("Batch Topic")
            workspace.documents.openLibrary({unsorted: true})
            const view = library()
            tryVerify(function() { return visualChild(view, "librarySidebar-unsorted-true") !== null })
            tryVerify(function() { return view.rows.some(function(r) { return researchStore.sameSource(r.url, one) }) })
            verify(view.rows.every(function(r) { return researchStore.documentOrganization(r.url).collections.length === 0 }), "only papers in no collection")
            const first = view.rows.find(function(r) { return researchStore.sameSource(r.url, one) })
            const second = view.rows.find(function(r) { return researchStore.sameSource(r.url, two) })
            waitForPolish(view); wait(50)
            // Cmd/Ctrl-click selects without opening; right-click acts on the whole selection.
            const tabs = Tree.find(workspace.documents.tree, workspace.documents.activeGroup).tabs.length
            mouseClick(visualChild(view, "libraryPaper-" + first.id), 60, 12, Qt.LeftButton, Qt.ControlModifier)
            mouseClick(visualChild(view, "libraryPaper-" + second.id), 60, 12, Qt.LeftButton, Qt.ControlModifier)
            compare(view.selection.length, 2)
            compare(Tree.find(workspace.documents.tree, workspace.documents.activeGroup).tabs.length, tabs, "nothing opened")
            verify(visualChild(view, "libraryPaper-" + first.id).highlighted)
            mouseClick(visualChild(view, "libraryPaper-" + second.id), 60, 12, Qt.RightButton)
            const batch = findChild(view, "libraryBatchMenu")
            tryCompare(batch, "opened", true)
            compare(batch.urls.length, 2)
            const sub = findChild(view, "libraryBatchCollections")
            let item = null
            for (let i = 0; i < sub.count; ++i) if (sub.itemAt(i).text.trim() === "Batch Topic") item = sub.itemAt(i)
            verify(item !== null)
            item.triggered()
            batch.close()
            // Both papers left Unsorted together.
            tryVerify(function() { return !view.rows.some(function(r) { return researchStore.sameSource(r.url, one) || researchStore.sameSource(r.url, two) }) })
            compare(researchStore.libraryDocuments({collection: topic}).length, 2)
            compare(view.selection.length, 0)
            researchStore.deleteCollection(topic)
        }
        // A paper's row, scrolled into view: papers of earlier tests can push it out, and the list starts again at its
        // top whenever papers change (the details of those just added are still being read).
        function shownRow(view, id) {
            let item = null
            tryVerify(function() {
                findChild(view, "libraryList").positionViewAtIndex(view.rows.findIndex(function(r) { return r.id === id }), ListView.Contain)
                item = visualChild(view, "libraryPaper-" + id)
                return item !== null
            })
            return item
        }
        function test_selectButtonPicksPapersWithoutOpening() {
            const one = testInput.copyFixture("select one.pdf"), two = testInput.copyFixture("select two.pdf")
            verify(researchStore.addDocuments([one, two], "") === 2)
            workspace.documents.openLibrary({})
            const view = library()
            tryVerify(function() { return view.rows.some(function(r) { return researchStore.sameSource(r.url, two) }) })
            const first = view.rows.find(function(r) { return researchStore.sameSource(r.url, one) })
            const second = view.rows.find(function(r) { return researchStore.sameSource(r.url, two) })
            waitForPolish(view); wait(50)
            const tabs = Tree.find(workspace.documents.tree, workspace.documents.activeGroup).tabs.length
            // The check button turns a click into picking; the bar holds Select All, Delete and Done.
            waitForPolish(visibleChild(view, "libraryCount").parent); wait(20)
            mouseClick(visibleChild(view, "librarySelect"))
            verify(view.selecting)
            verify(visibleChild(view, "libraryAddPdfs") === null, "the usual buttons step aside")
            verify(visibleChild(view, "librarySelect") === null)
            verify(!visibleChild(view, "libraryDeleteSelection").enabled, "Delete waits for a choice")
            mouseClick(shownRow(view, first.id), 60, 12)
            compare(view.selection.length, 1)
            compare(Tree.find(workspace.documents.tree, workspace.documents.activeGroup).tabs.length, tabs, "nothing opened")
            verify(visibleChild(shownRow(view, first.id), "librarySelectMark").chosen)
            verify(visibleChild(view, "libraryDeleteSelection").enabled)
            mouseClick(shownRow(view, first.id), 60, 12)
            compare(view.selection.length, 0, "a second click unpicks")
            waitForPolish(visibleChild(view, "libraryCount").parent); wait(20)
            mouseClick(visibleChild(view, "librarySelectAll"))
            compare(view.selection.length, view.rows.length)
            verify(view.allSelected)
            waitForPolish(visibleChild(view, "libraryCount").parent); wait(20)
            mouseClick(visibleChild(view, "librarySelectAll"))
            compare(view.selection.length, 0)
            // Backspace (or Delete) moves the chosen papers to the Trash and leaves select mode.
            mouseClick(shownRow(view, second.id), 60, 12)
            // Typing in the filter field keeps its Backspace.
            const query = visibleChild(view, "libraryQuery")
            workspace.requestActivate()
            query.text = "select"; query.forceActiveFocus(); query.cursorPosition = query.text.length
            tryVerify(function() { return query.activeFocus })
            keyClick(Qt.Key_Backspace)
            compare(query.text, "selec")
            query.text = ""
            wait(200)
            verify(view.rows.some(function(r) { return researchStore.sameSource(r.url, two) }), "nothing deleted from the field")
            mouseClick(shownRow(view, second.id), 60, 12)
            mouseClick(shownRow(view, second.id), 60, 12)
            compare(view.selection.length, 1)
            view.forceActiveFocus()
            keyClick(Qt.Key_Backspace)
            tryVerify(function() { return !view.rows.some(function(r) { return researchStore.sameSource(r.url, two) }) })
            verify(!view.selecting)
            verify(view.rows.some(function(r) { return researchStore.sameSource(r.url, one) }))
            // Done (or Esc) leaves without deleting.
            waitForPolish(visibleChild(view, "libraryCount").parent); wait(20)
            mouseClick(visibleChild(view, "librarySelect"))
            mouseClick(shownRow(view, first.id), 60, 12)
            keyClick(Qt.Key_Escape)
            verify(!view.selecting)
            compare(view.selection.length, 0)
            verify(visibleChild(view, "libraryAddPdfs") !== null)
            researchStore.restoreFromTrash([{kind: "paper", id: second.id}])
        }
        function test_notesSelectAskAiAndDelete() {
            const one = researchStore.createNote("Select note one", "first"), two = researchStore.createNote("Select note two", "second")
            workspace.documents.openLibrary({view: "notes"})
            const view = library()
            tryVerify(function() { return view.noteRows.some(function(n) { return n.id === two }) })
            waitForPolish(view); wait(50)
            mouseClick(visibleChild(view, "libraryNoteSelect"))
            verify(view.selecting)
            verify(!visibleChild(view, "libraryNoteAsk").enabled)
            mouseClick(visualChild(view, "libraryNote-" + one), 60, 12)
            mouseClick(visualChild(view, "libraryNote-" + two), 60, 12)
            compare(view.selection.length, 2)
            verify(visualChild(view, "libraryNote-" + one).highlighted)
            compare(activeTab().kind, "library", "nothing opened")
            // Ask AI: a new chat with both notes attached.
            waitForPolish(visibleChild(view, "libraryNoteCount").parent); wait(20)
            mouseClick(visibleChild(view, "libraryNoteAsk"))
            const ai = findChild(workspace, "aiController")
            tryVerify(function() { return (ai.spec.noteIds || []).length === 2 })
            verify(ai.attachments.filter(function(a) { return a.kind === "note" }).length === 2)
            verify(!view.selecting)
            // Backspace moves chosen notes to the Trash.
            mouseClick(visibleChild(view, "libraryNoteSelect"))
            mouseClick(visualChild(view, "libraryNote-" + two), 60, 12)
            view.forceActiveFocus()
            keyClick(Qt.Key_Backspace)
            tryVerify(function() { return researchStore.note(two).deleted })
            verify(!researchStore.note(one).deleted)
            researchStore.deleteNote(one)
        }
        function test_forYouFollowingChoosesWhatToFollow() {
            const forYou = researchStore.forYou
            researchStore.setSetting("forYou.openAlexBaseUrl", testInput.webFixture("").toString())
            forYou.saveTopics([])
            forYou.manageFollowing()
            tryVerify(function() { return activeTab().kind === "library" && activeTab().filter.manage === true })
            const view = library()
            let following = null
            tryVerify(function() { following = visualChild(view, "forYouFollowing"); return following !== null })
            const field = visualChild(following, "forYouFollowField")
            // A topic at once (no request): words and arXiv categories apart.
            field.text = "lidar odometry, cs.RO"
            const topic = visualChild(following, "forYouFollowTopic")
            tryCompare(topic, "visible", true)
            compare(topic.label, "lidar odometry")
            visualChild(following, "forYouFollowTopicButton").clicked()
            compare(forYou.topics().length, 1)
            compare(forYou.topics()[0].words, "lidar odometry")
            compare(forYou.topics()[0].categories, "cs.RO")
            compare(field.text, "")
            // Its own number per check, off, and removed.
            const key = "topic:" + forYou.topics()[0].id
            let count = null
            tryVerify(function() { count = visualChild(following, "forYouCount-" + key); return count !== null })
            count.activated(1)
            compare(forYou.perCheck(key), 5)
            count.activated(0)
            // The usual number is chosen here too, and each box says what it is.
            const usual = visualChild(following, "forYouCount")
            usual.activated(2)
            compare(researchStore.setting("forYou.perSource"), "20")
            tryCompare(count, "currentText", "Usual (20)")
            usual.activated(1)
            const toggle = visualChild(following, "forYouTopicSwitch-0")
            toggle.toggle(); toggle.toggled()
            compare(forYou.topics()[0].on, false)
            visualChild(following, "forYouRemoveTopic-0").clicked()
            compare(forYou.topics().length, 0)
            // Researchers and institutions on Return (OpenAlex), followed from the list.
            field.text = "Grace Hopper"
            visualChild(following, "forYouFollowSearch").clicked()
            let found = null
            tryVerify(function() { found = visualChild(following, "forYouFound-A777"); return found !== null }, 10000)
            compare(found.detail, "Researcher · Harvard · 40 papers")
            visualChild(following, "forYouFollowFound-A777").clicked()
            compare(forYou.people().length, 1)
            tryVerify(function() { return visualChild(following, "forYouPerson-A777") !== null })
            // A row shows its papers: a researcher's in Following, narrowed to them.
            following.sourceChosen("person:A777")
            tryCompare(view, "showingManage", false)
            compare(view.showingFollowing, true)
            compare(view.forYouSource, "person:A777")
            view.forYouSource = ""
            forYou.unfollowPerson("A777")
            compare(forYou.people().length, 0)
        }
        function test_followAuthorFromAPaper() {
            const forYou = researchStore.forYou
            researchStore.setSetting("forYou.openAlexBaseUrl", testInput.webFixture("").toString())
            const dialog = createTemporaryObject(followAuthorComponent, workspace.contentItem)
            // From the paper's record (its DOI): the last and corresponding author first, with where they work.
            dialog.begin({title: "Followed Paper", doi: "10.7/follow"})
            tryCompare(dialog, "looking", false, 10000)
            compare(dialog.authors.length, 2)
            compare(dialog.authors[0].name, "Grace Professor")
            compare(dialog.roles(dialog.authors[0]), "Last author · Corresponding · Owelk University")
            compare(dialog.institutions.length, 1)
            visualChild(dialog.contentItem, "followAuthorButton-A502").clicked()
            visualChild(dialog.contentItem, "followAuthorButton-I601").clicked()
            compare(forYou.people().map(function(p) { return p.id }).sort(), ["A502", "I601"])
            tryCompare(visualChild(dialog.contentItem, "followAuthorButton-A502"), "text", "Following")
            // No record (nor a paper of that title): look the person up by name instead.
            dialog.begin({title: "A Paper Nobody Has Indexed Yet", doi: "10.7/missing"})
            tryCompare(dialog, "looking", false, 10000)
            compare(dialog.authors.length, 0)
            verify(dialog.problem.length > 0)
            verify(visualChild(dialog.contentItem, "followAuthorSearch").visible)
            dialog.close()
            forYou.unfollowPerson("A502"); forYou.unfollowPerson("I601")
            // Every paper menu offers it.
            workspace.homeVisible = true
            findChild(workspace, "homeView").libraryFilterRequested({})
            verify(findChild(library(), "followAuthorOption") !== null)
        }
        function test_forYouFollowedResearchersOnly() {
            const forYou = researchStore.forYou
            researchStore.setSetting("forYou.openAlexBaseUrl", testInput.webFixture("").toString())
            researchStore.setSetting("forYou.delayMs", "10")
            researchStore.setSetting("forYou.ai", "0")
            verify(forYou.followPerson({id: "A777", kind: "person", name: "Grace Hopper", detail: "Harvard"}))
            forYou.refresh()
            tryVerify(function() { return !forYou.checking }, 10000)
            compare(forYou.items.length, 1)
            compare(forYou.items[0].id, "arxiv:2610.05555")
            compare(forYou.items[0].sourceName, "Grace Hopper")
            // Library › For You › Following: only the researchers and institutions followed, under their names.
            workspace.homeVisible = true
            const home = findChild(workspace, "homeView")
            home.libraryFilterRequested({view: "foryou"})
            const view = library()
            tryCompare(view, "view", "foryou")
            const tab = visibleChild(view, "libraryForYouFollowingTab")
            compare(tab.text, "Following · 1")
            mouseClick(tab)
            tryCompare(view, "showingFollowing", true)
            compare(activeTab().filter.following, true)
            compare(view.forYouRows.length, 1)
            compare(view.forYouRows[0].id, "arxiv:2610.05555")
            // Who has new papers, on the left: a click keeps only theirs, Everyone all of them.
            let person = null
            tryVerify(function() { person = visualChild(view, "libraryFollowed-person:A777"); return person !== null && person.visible })
            const everyone = visualChild(view, "libraryFollowed-everyone")
            compare(everyone.modelData.count, 1)
            compare(person.modelData.name, "Grace Hopper")
            verify(everyone.highlighted)
            mouseClick(person)
            compare(view.forYouSource, "person:A777")
            verify(person.highlighted)
            mouseClick(everyone)
            compare(view.forYouSource, "")
            // The source menu is the left column's stand-in, only when For You is narrow.
            verify(!visibleChild(view, "libraryForYouSource"))
            mouseClick(person)
            // Papers shows everything again.
            mouseClick(visibleChild(view, "libraryForYouPapersTab"))
            tryCompare(view, "showingFollowing", false)
            compare(view.forYouSource, "")
            // ⚙ opens Manage Following; Done comes back.
            mouseClick(visibleChild(view, "libraryForYouManage"))
            tryCompare(view, "showingManage", true)
            tryVerify(function() { return visualChild(view, "forYouFollowing") !== null })
            mouseClick(visibleChild(view, "libraryForYouManageDone"))
            tryCompare(view, "showingManage", false)
            // Leave For You as the next test expects it: nothing followed, nothing waiting.
            forYou.dismiss(["arxiv:2610.05555"])
            forYou.unfollowPerson("A777")
            researchStore.setSetting("forYou.ai", "1")
        }
        function test_forYouOnHomeAndInTheLibrary() {
            const forYou = researchStore.forYou
            researchStore.setSetting("forYou.arxivBaseUrl", testInput.webFixture("/api").toString())
            researchStore.setSetting("forYou.recommendBaseUrl", testInput.webFixture("/recommendations/v1").toString())
            researchStore.setSetting("forYou.delayMs", "10")
            forYou.saveTopics([]); researchStore.setSetting("forYou.collections", "")
            // Nothing followed: Home shows one line that leads to For You › Following.
            workspace.homeVisible = true
            const home = findChild(workspace, "homeView")
            waitForPolish(home); wait(50)
            verify(!forYou.configured)
            verify(visualChild(home, "homeForYouHint").visible)
            mouseClick(visualChild(home, "homeForYouHint"))
            tryVerify(function() { return activeTab().kind === "library" && activeTab().filter.manage === true })
            workspace.homeVisible = true
            // A topic: Check finds a paper. The AI, set up after the check, then says why it fits.
            researchStore.setSetting("ai.baseUrl.claude", testInput.webFixture("/").toString())
            researchStore.ai.provider = "claude"
            researchStore.ai.clearApiKey("claude")
            researchStore.setSetting("forYou.ai", "1")
            verify(!forYou.aiReady())
            verify(forYou.saveTopics([{words: "odometry", categories: "cs.RO"}]))
            verify(forYou.configured)
            forYou.refresh()
            tryVerify(function() { return !forYou.checking }, 10000)
            compare(forYou.problem, "")
            compare(forYou.items.length, 1)
            verify(!forYou.items[0].why)
            researchStore.ai.giveConsent("claude")
            verify(researchStore.ai.setApiKey("claude", "sk-ui-test-key"))
            tryVerify(function() { return !forYou.explaining && !!forYou.items[0].why }, 10000)
            compare(forYou.items[0].why, "Directly on the odometry you follow.")
            compare(forYou.items[0].score, 92)
            // Sentences from before they were summaries are written again once for the library (launch may have
            // done it already), then never again.
            forYou.summarizeOnce()
            tryVerify(function() { return !forYou.explaining && !!forYou.items[0].why }, 10000)
            verify(!forYou.summarizeOnce())
            compare(forYou.items[0].score, 92)
            compare(forYou.aiProblem, "")
            tryVerify(function() { return visualChild(home, "homeForYou-0") !== null && !visualChild(home, "homeForYouHint").visible })
            verify(visualChild(home, "homeForYouHeading").detail.indexOf("1") === 0)
            compare(visualChild(home, "homeForYouWhy-0").text, "Directly on the odometry you follow.")
            // A paper on Home opens in Library › For You, already open.
            mouseClick(visualChild(home, "homeForYou-0"), 60, 12)
            let view = library()
            tryCompare(view, "forYouOpen", forYou.items[0].id)
            workspace.homeVisible = true
            // The heading goes to Library › For You.
            const heading = visualChild(home, "homeForYouHeading").children[0]
            waitForPolish(home); wait(50)
            mouseClick(heading, 12, heading.height / 2)
            view = library()
            tryCompare(view, "view", "foryou")
            tryVerify(function() { return visualChild(view, "libraryForYou-0") !== null })
            verify(Tree.validate(workspace.documents.snapshot().tree, {}, 0), "a For You tab is a valid saved tab")
            // Period chips: All, Today, This week, This month; rows show short details, the abstract when opened.
            compare(visibleChild(view, "libraryForYouRange-all").checked, true)
            verify(visibleChild(view, "libraryForYouRange-today").enabled)
            // The pointer comes to the chip first, as a hand on the mouse does: a press with no move since Home went
            // away is not delivered to the Library offscreen.
            const today = visibleChild(view, "libraryForYouRange-today")
            mouseMove(today); wait(30)
            mouseClick(today)
            compare(view.forYouRange, "today")
            compare(view.forYouRows.length, 1)
            const meta = visualChild(view, "libraryForYouMeta-0").text
            verify(meta.indexOf("Lovelace") === 0 && meta.indexOf("Today") > 0, meta)
            verify(!visualChild(view, "libraryForYouAbstract-0").visible)
            mouseClick(visibleChild(view, "libraryForYouRange-all"))
            compare(view.forYouRange, "all")
            // A click opens the paper in place (its whole abstract, Add, its page); Open Page goes to the web.
            waitForPolish(view); wait(50)
            const libraryTab = activeTab().id
            mouseClick(visualChild(view, "libraryForYou-0"), 60, 12)
            compare(view.forYouOpen, forYou.items[0].id)
            compare(activeTab().kind, "library", "no web tab yet")
            tryVerify(function() { return visualChild(view, "libraryForYouAbstract-0").visible })
            let openPage = null
            tryVerify(function() { openPage = visibleChild(view, "libraryForYouOpenPage"); return openPage !== null })
            wait(500) // Not a double click.
            mouseClick(visualChild(view, "libraryForYou-0"), 60, 12)
            compare(view.forYouOpen, "", "a second click closes it")
            wait(500)
            mouseClick(visualChild(view, "libraryForYou-0"), 60, 12)
            tryVerify(function() { openPage = visibleChild(view, "libraryForYouOpenPage"); return openPage !== null })
            openPage.clicked()
            tryVerify(function() { return activeTab().kind === "web" && activeTab().source.indexOf("arxiv.org/abs/2609.01234") >= 0 })
            const page = activeTab().id
            workspace.documents.activateTab(libraryTab)
            workspace.documents.closeTab(page)
            view = library()
            tryCompare(view, "view", "foryou")
            // Preview: the PDF beside the list (the list moves left); Esc closes it.
            waitForPolish(view); wait(50)
            view.previewForYou(forYou.items[0].id)
            const pane = findChild(view, "forYouPreviewPane")
            tryVerify(function() { return pane.visible && view.forYouPreviewUrl.toString().length > 0 }, 10000)
            const pdfView = findChild(view, "forYouPreviewView")
            tryVerify(function() { return pdfView.visible && pdfView.document.status === PdfDocument.Ready }, 10000)
            verify(pane.width > view.width * .4)
            // ⌘/Ctrl + wheel zooms every page at once (the scale is the view's, not one page's).
            const scale = pdfView.renderScale
            mouseWheel(pdfView, pdfView.width / 2, pdfView.height / 3, 0, 240, Qt.NoButton, Qt.ControlModifier)
            tryVerify(function() { return pdfView.renderScale > scale * 1.2 })
            mouseWheel(pdfView, pdfView.width / 2, pdfView.height / 3, 0, -240, Qt.NoButton, Qt.ControlModifier)
            tryVerify(function() { return Math.abs(pdfView.renderScale - scale) < .01 })
            view.forceActiveFocus()
            keyClick(Qt.Key_Escape)
            tryCompare(pane, "visible", false)
            // Select and Add: the PDF comes into the Library with its arXiv details.
            waitForPolish(view); wait(50)
            mouseClick(visibleChild(view, "libraryForYouSelect"))
            mouseClick(visualChild(view, "libraryForYou-0"), 60, 12)
            compare(view.selection.length, 1)
            waitForPolish(visibleChild(view, "libraryForYouSelected").parent); wait(20)
            mouseClick(visibleChild(view, "libraryForYouAddSelection"))
            tryVerify(function() { return forYou.adding.length === 0 && forYou.items.length === 0 }, 10000)
            const added = researchStore.libraryDocuments({text: "Fresh Odometry From arXiv"})
            compare(added.length, 1)
            compare(researchStore.documentDetails(added[0].url).arxiv, "2609.01234")
            // Nothing new now: Home hides the box; the Library says when it last looked.
            tryVerify(function() { return !visualChild(home, "homeForYou").visible })
            tryVerify(function() { return view.forYouRows.length === 0 })
            // A paper added is not suggested again.
            forYou.refresh()
            tryVerify(function() { return !forYou.checking }, 10000)
            compare(forYou.items.length, 0, "the added paper is in the Library now")
            researchStore.deletePapers([added[0].url])
            researchStore.ai.clearApiKey("claude")
            forYou.saveTopics([])
            verify(!forYou.configured)
        }
        function test_dragPaperOntoCollection() {
            const one = testInput.copyFixture("drag one.pdf")
            verify(researchStore.addDocuments([one], "") === 1)
            const topic = researchStore.createCollection("Drag Topic")
            workspace.documents.openLibrary({})
            const view = library()
            tryVerify(function() { return view.rows.some(function(r) { return researchStore.sameSource(r.url, one) }) })
            tryVerify(function() { return visualChild(view, "librarySidebar-collection-" + topic) !== null })
            waitForPolish(view); wait(50)
            const row = visualChild(view, "libraryPaper-" + view.rows.find(function(r) { return researchStore.sameSource(r.url, one) }).id)
            const target = visualChild(view, "librarySidebar-collection-" + topic)
            const to = target.mapToItem(row, target.width / 2, target.height / 2)
            // Down, a little up and to the left (as a hand does), then onto the collection.
            mousePress(row, 80, 12)
            for (let i = 1; i <= 12; ++i) mouseMove(row, 80 + (to.x - 80) * i / 12, 12 + (to.y - 12) * i / 12)
            const ghost = findChild(view, "libraryDragGhost")
            verify(ghost.visible, "a label follows the pointer")
            mouseRelease(row, to.x, to.y)
            tryVerify(function() { return researchStore.libraryDocuments({collection: topic}).length === 1 })
            verify(!ghost.visible)
            researchStore.deleteCollection(topic)
        }
        function test_searchResultsOpenCollectionsAndScopeSearch() {
            const id = researchStore.createCollection("Zebra Collection")
            const found = researchStore.searchKnowledge("zebra coll").filter(function(r) { return r.kind === "collection" })
            compare(found.length, 1)
            workspace.openSearchResult(found[0])
            compare(activeTab().kind, "library")
            tryCompare(library(), "filter", ({collection: id}))
            researchStore.deleteCollection(id)
        }
    }
}
