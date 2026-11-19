import QtQuick
import QtQuick.Controls
import QtQuick.Pdf
import QtQuick.Shapes
import Owelk.Ui
import "StrokePath.js" as Stroke
import "WorkspaceTree.js" as Tree
import "WebSearch.js" as WebSearch
import "Platform.js" as Platform
import "Shortcuts.js" as Shortcuts

Item {
    id: root
    property url source
    property alias document: pdfDocument
    property real zoomFactor: 1
    // "width" (the default: zoom 1 fills the width), "page" (a whole page fits) or "" after a manual zoom.
    property string fitMode: "width"
    property bool pinching: false
    property bool selecting: false
    // Background PDF work (text index, paper details) waits while the reader is busy, including the
    // redraw after a zoom: both use one PDF lock, and the redraw is what the reader is looking at.
    readonly property bool interacting: pinching || selecting || sourceScroll.running || (redrawing && (loadingPages > 0 || redrawGrace.running))
    property int loadingPages: 0
    property bool redrawing: false
    function holdForRedraw() { redrawing = true; redrawGrace.restart(); redrawCap.restart() }
    Timer { id: redrawGrace; interval: 150 }
    Timer { id: redrawCap; interval: 1500; onTriggered: root.redrawing = false }
    onLoadingPagesChanged: if (loadingPages === 0 && !redrawGrace.running) redrawing = false
    onInteractingChanged: researchStore.paperIndex.setReaderInteracting(root, interacting)
    property real pinchStartZoom: 1
    property var pinchAnchor: null
    // A pinch scales the pages as they are laid out, as one picture (pinchScale, moved with the fingers by
    // pinchShift); the zoom, the layout and the rasters change once, when the fingers lift. Laying out every
    // page, mark and link at each step of the gesture made it stutter on an iPad.
    property real pinchScale: 1
    property point pinchPoint: Qt.point(0, 0)
    // The zoom shown: during a pinch, the one the fingers are making.
    readonly property real shownZoom: pinching ? pinchStartZoom * pinchScale : zoomFactor
    // The picture's offset: the anchor under the fingers, held where placeAnchor will put it at the new zoom
    // (across, the page centred or kept within the width; down, the document's ends at the view's edges), so
    // lifting the fingers moves nothing. A point p of the pages' content shows at p * pinchScale + pinchShift
    // - (contentX, contentY).
    readonly property point pinchShift: {
        const s = pinchScale, cx = pages.contentX, cy = pages.contentY
        const item = pinching && pinchAnchor ? pages.itemAtIndex(pinchAnchor.page) : null
        if (!item) return Qt.point(0, 0)
        const scale = pageScale * s, pageWidth = item.pointSize.width
        const widthThen = Math.max(pages.width, pdfDocument.maxPageWidth * scale + 40)
        const leftNow = (pages.contentWidth - pageWidth * pageScale) / 2, leftThen = (widthThen - pageWidth * scale) / 2
        const x = Math.max(0, Math.min(widthThen - pages.width, leftThen + pinchAnchor.x * scale - pinchPoint.x))
        let dy = pinchPoint.y - s * (item.y + pinchAnchor.y * pageScale) + cy
        // (The view's margins stay as they are; only the pages scale.)
        const topAt = s * pages.originY + dy - cy - pages.topMargin
        const bottomAt = s * (pages.originY + pages.contentHeight) + dy - cy + pages.bottomMargin
        if (topAt > 0) dy -= topAt
        else if (bottomAt < pages.height) dy += Math.min(pages.height - bottomAt, -topAt)
        return Qt.point(leftThen - x - s * leftNow + cx, dy)
    }
    readonly property real rasterScale: Math.max(0.1, (layoutWidth - 56) / Math.max(1, firstPageWidth)) * zoomFactor
    // The width pages are drawn for. It catches up once a resize pauses, so dragging a panel edge or a
    // split scales the pages already drawn instead of redrawing every page at every step.
    property real rasterWidth: 0
    Timer {
        id: rasterSettle
        interval: 140
        onTriggered: {
            if (root.rasterWidth === root.width) return
            // Refit once, keeping the reading position.
            if (root.ready && !root.restoring) { root.pendingPosition = root.lastPosition; root.restoring = true; restoreTimer.restart() }
            root.rasterWidth = root.width
        }
    }
    // A region dragged out to show the AI (regionSelected); nothing is saved.
    property bool captureMode: false
    property int currentPage: 0
    property string selectedText: ""
    property var activeSelection: null
    property var selectedAnchor: null
    property string tool: ""
    // A touch screen: the Pencil keeps a tool across papers, remembered: selecting (""), highlighting (the first),
    // drawing or erasing. One-off tools (a comment, a text box, an image, a region) go back to it when done. A finger
    // never takes a tool: it scrolls and asks.
    readonly property var lastingTools: ["", "highlight", "draw", "erase"]
    function savedPencilTool() {
        const t = researchStore.setting("pencil.tool", "highlight")
        return t === "select" ? "" : t === "draw" || t === "erase" ? t : "highlight"
    }
    property string pencilTool: Theme.touch ? savedPencilTool() : ""
    // The one before it, for a Pencil's double tap.
    property string previousPencilTool: pencilTool === "highlight" ? "" : "highlight"
    // The Pencil's own tool is in use: nothing to finish (no hint, Esc leaves it).
    readonly property bool toolResting: Theme.touch && tool === pencilTool
    // Done with a tool, or cancelled: back to the Pencil's from a one-off tool on a touch screen, else none.
    function endTool() { tool = Theme.touch && lastingTools.indexOf(tool) < 0 ? pencilTool : "" }
    // Highlight (also comments), drawing and text-box inks are separate and remembered; text starts navy.
    readonly property bool invertPages: Theme.invertPages && Theme.canInvertPages
    // The pointer is on a reference preview or a pinned card: drags, pinches and Ctrl+wheel belong to the card,
    // not the page.
    readonly property bool overPreview: (previewCard.visible && previewHover.hovered) || pinsHovered > 0
    readonly property string defaultTextColor: Theme.defaultTextInk
    property string markColor: savedInk("highlightColor")
    property string drawColor: savedInk("drawColor")
    property string textColor: savedInk("textColor", defaultTextColor)
    function savedInk(key, fallback) {
        const value = researchStore.setting(key)
        return Theme.annotationInks.some(function(ink) { return ink.value === value }) ? value : (fallback || Theme.defaultInk)
    }
    Connections {
        target: researchStore
        function onSettingsChanged() {
            root.markColor = root.savedInk("highlightColor"); root.drawColor = root.savedInk("drawColor")
            root.textColor = root.savedInk("textColor", root.defaultTextColor)
        }
    }
    // A page's size in PDF points (text boxes fit their font to it).
    function pagePoints(page) { return pdfDocument.pagePointSize(page) }
    // Where a point of the canvas falls on a page: {page, x, y} as fractions of that page, or null off the pages.
    function pagePointAt(px, py) {
        const at = pages.mapFromItem(root, px, py)
        const index = pages.indexAt(at.x + pages.contentX, at.y + pages.contentY)
        const holder = index >= 0 ? pages.itemAtIndex(index) : null
        if (!holder) return null
        const paper = holder.paperItem, local = paper.mapFromItem(root, px, py)
        if (local.x < 0 || local.y < 0 || local.x > paper.width || local.y > paper.height) return null
        return {page: index, x: local.x / paper.width, y: local.y / paper.height}
    }
    // Pictures dropped on a page are placed there as image annotations, centred where they land, a third of
    // the page wide (or less, to fit) in their own shape; several step down and to the right.
    function dropImages(urls, px, py) {
        const spot = pagePointAt(px, py)
        if (!spot || !ready || !documentFingerprint.length) return 0
        const points = pagePoints(spot.page)
        let placed = 0
        urls.forEach(function(url, n) {
            const size = researchStore.annotationImageSize(url)
            if (!size.width || !size.height) return
            let width = .33, height = width * points.width * size.height / size.width / points.height
            if (height > .5) { width *= .5 / height; height = .5 }
            const x = Math.max(0, Math.min(1 - width, spot.x - width / 2 + n * .03))
            const y = Math.max(0, Math.min(1 - height, spot.y - height / 2 + n * .03))
            researchStore.saveAnnotation(source, spot.page, {kind: "image", page: spot.page, imageSource: url.toString(), color: markColor,
                                                              sha256: documentFingerprint, rectangles: [{x: x, y: y, width: width, height: height}], drawing: []})
            ++placed
        })
        return placed
    }
    // A point on a page (PDF points) in this view's coordinates; a binding using it follows scrolling and
    // zoom. Far off screen (the page not laid out) it is above the view.
    function viewPoint(page, x, y) {
        const item = pages.itemAtIndex(page), top = pages.contentY, left0 = pages.contentX
        if (!item) return Qt.point(-1, -1e6)
        const left = (pages.contentWidth - item.pointSize.width * pageScale) / 2, s = pinchScale, shift = pinchShift
        return Qt.point((left + x * pageScale) * s + shift.x - left0, (item.y + y * pageScale) * s + shift.y - top)
    }
    property string documentFingerprint: ""
    property var editingMark: null
    // A mark outlined on the page while its note is hovered in the margin.
    property string focusedMark: ""
    property point markMenuPosition: Qt.point(0, 0)
    // Right-click. pagePoint: where on the page, in PDF points (what is there is looked up while the
    // button is down, so the menu can name it).
    signal contextPressed(int page, point pagePoint)
    signal contextRequested(point position, int page, point pagePoint)
    signal externalLinkRequested(url url)
    signal editRequested(var record, var selection)
    signal annotationPlaced(int page, var rectangle, var points)
    readonly property point selectionEnd: {
        // (mapToItem includes a pinch's picture; reading pinchShift follows it.)
        const cy = pages.contentY, cx = pages.contentX, scale = pageScale, shift = pinchShift
        if (!selectedAnchor) return Qt.point(-100, -100)
        const page = pages.itemAtIndex(selectedAnchor.page)
        if (!page) return Qt.point(-100, -100)
        return page.mapToItem(root, (pages.contentWidth - page.pointSize.width * scale) / 2 + selectedAnchor.to.x * scale, selectedAnchor.to.y * scale)
    }
    property var lastPosition: ({page: 0, y: 0, x: 0, zoom: 1})
    property var pendingPosition: null
    property bool restoring: false
    property var highlight: null
    property var savedHighlights: []
    property int highlightRequest: -1
    property string highlightError: ""
    // Annotations kept for another copy of this PDF (ResearchStore::adoptAnnotations).
    property int hiddenAnnotations: 0
    property string removingHighlight: ""
    property var pendingHighlightSelection: null
    // The marks shown stay until the new list arrives (no flicker, and the Annotations list keeps its cards); a
    // paper not ready shows none. A list that comes back the same changes nothing.
    function refreshHighlights() {
        if (!ready) savedHighlights = []
        highlightError = ""
        highlightRequest = ready ? researchStore.loadHighlights(source) : -1
    }
    onReadyChanged: { refreshHighlights(); loadSymbols() }
    onSourceChanged: {
        savedHighlights = []; highlightRequest = -1; highlightError = ""; pendingHighlightSelection = null; documentFingerprint = ""; tool = Theme.touch ? pencilTool : ""
        backStack = []; forwardStack = []; selectedMarkId = ""; markEdit = null; erasing = ({}); eraserDown = false; pendingStrokes = []; strokesSaving = 0
        closeLinkPreview(); hoveredLink = null; restSpot = null
        // PdfDocument may become Ready synchronously before this handler resets the request.
        afterSource.restart()
    }
    // A moment later, on the canvas's own timer: it goes with the canvas, so nothing runs on a closed reader.
    Timer { id: afterSource; interval: 0; onTriggered: { root.refreshHighlights(); root.loadSymbols() } }
    Connections {
        target: researchStore
        function onHighlightsChanged() { root.refreshHighlights() }
        function onHighlightsLoaded(request, source, highlights, error, fingerprint, hidden) {
            if (request !== root.highlightRequest || !researchStore.sameSource(root.source, source)) return
            if (JSON.stringify(highlights) !== JSON.stringify(root.savedHighlights)) root.savedHighlights = highlights
            root.highlightError = error; root.documentFingerprint = fingerprint
            root.hiddenAnnotations = hidden || 0
        }
        function onHighlightSaved(id, source) {
            if (researchStore.sameSource(root.source, source) && root.pendingHighlightSelection !== null
                && root.pendingHighlightSelection === root.selectedAnchor) root.clearSelection()
            root.pendingHighlightSelection = null
        }
    }
    Menu {
        id: highlightMenu
        objectName: "highlightMenu"
        MenuItem { text: qsTr("Edit / Comment…"); onTriggered: root.editRequested(root.editingMark, null) }
        MenuItem { objectName: "changeAnnotationColor"; text: qsTr("Change Color…"); onTriggered: markColors.open() }
        MenuItem { text: qsTr("Link to Note…"); onTriggered: linkToNote.begin("highlight", root.editingMark.id) }
        MenuItem {
            visible: !!root.editingMark && !!root.editingMark.text; height: visible ? implicitHeight : 0
            text: qsTr("Copy Text"); onTriggered: researchStore.copyText(root.editingMark.text)
        }
        MenuItem {
            objectName: "askAboutMark"
            visible: !!root.editingMark && !!root.editingMark.text && (root.editingMark.kind === "highlight" || root.editingMark.kind === "comment")
            height: visible ? implicitHeight : 0
            text: qsTr("Ask AI about This")
            onTriggered: root.markAiRequested(root.editingMark)
        }
        MenuItem {
            objectName: "askAboutRegion"
            visible: !!root.editingMark && root.editingMark.kind === "area"; height: visible ? implicitHeight : 0
            text: qsTr("Ask AI about This Region")
            onTriggered: {
                const mark = root.editingMark, r = mark.rectangles[0]
                root.figureAiRequested(mark.page, Qt.rect(r.x, r.y, r.width, r.height), "Region")
            }
        }
        MenuSeparator {}
        MenuItem {
            objectName: "removeHighlightAction"
            text: qsTr("Remove Annotation")
            palette.windowText: Theme.danger
            onTriggered: { const id = root.removingHighlight; Qt.callLater(function() { researchStore.removeHighlight(id) }) }
        }
    }
    LinkToNoteDialog { id: linkToNote }
    AnnotationColors {
        id: markColors
        objectName: "markColors"
        parent: root
        x: Math.max(4, Math.min(root.width - width - 4, root.markMenuPosition.x + 8))
        y: Math.max(4, Math.min(root.height - height - 4, root.markMenuPosition.y + 8))
        selectedColor: root.editingMark ? root.editingMark.color : root.markColor
        onChosen: function(color) { if (root.editingMark) researchStore.updateHighlight(root.editingMark.id, color, root.editingMark.body || "") }
    }
    function selectPage(page) {
        const item = pages.itemAtIndex(page)
        if (!item) return
        clearSelection(); item.selectWholePage()
    }
    property real spotlightOpacity: 0
    property real spotlightScale: .9
    property real targetScrollX: 0
    property real targetScrollY: 0
    property int sourceScrollDuration: 800
    // The page scroll bars appear while scrolling or under the pointer and stay this long (ms) after.
    readonly property int scrollBarHold: 1000
    function scrollBarShown(bar) { return bar.active || bar.hovered || bar.pressed }
    // The handles lie over the pages, so they follow the pages (Dark pages), not the app theme: ink of
    // the page's own colour, stronger under the pointer and while dragged.
    function scrollHandleColor(bar) {
        const ink = invertPages ? Theme.paperInkInverted : Theme.paperInk, paper = invertPages ? Theme.paperInverted : Theme.paper
        return Theme.mix(paper, ink, bar.pressed ? .75 : bar.hovered ? .62 : .45)
    }
    // Sideways by a number of pixels (Shift+wheel, ←/→), kept within the pages.
    function canScrollAcross(towardLeft) {
        return towardLeft ? pages.contentX > 1 : pages.contentX < pages.contentWidth - pages.width - 1
    }
    readonly property bool wide: pages.contentWidth > pages.width + 1
    // Scrolls a page wider than the view sideways; false when it is already at that edge.
    function scrollAcross(pixels) {
        if (pages.contentWidth <= pages.width) return false
        const to = Math.max(0, Math.min(pages.contentWidth - pages.width, pages.contentX + pixels))
        if (Math.abs(to - pages.contentX) < 0.5) return false
        stopSourceMotion()
        pages.contentX = to
        return true
    }
    // Going to a place: annotations and search results move quickly and flash; a place cited by an AI answer
    // (passage) moves a little slower and stays lit longer. Tune the passage values here.
    readonly property real passageScrollPace: 1.3   // × the annotation move time
    readonly property int passageLitFor: 1400        // ms the words stay fully lit
    readonly property int passageFade: 900           // ms to fade out
    property int spotlightHold: 0
    property int spotlightFade: Theme.captureFadeDuration
    readonly property bool ready: pdfDocument.status === PdfDocument.Ready
    readonly property int pageCount: pdfDocument.pageCount
    readonly property string error: source.toString().length && pdfDocument.status === PdfDocument.Error ? pdfDocument.error : ""
    // Pages are laid out for the settled width: while a panel edge or split is dragged they keep their
    // size (the view only shows more or less of them) and refit once the drag pauses.
    readonly property real layoutWidth: rasterWidth > 0 ? rasterWidth : width
    readonly property real pageScale: Math.max(0.1, (layoutWidth - 56) / Math.max(1, firstPageWidth)) * zoomFactor
    readonly property real firstPageWidth: ready ? pdfDocument.pagePointSize(0).width : 595
    property alias searchString: search.searchString
    property int matchCount: 0
    readonly property int currentMatch: search.currentResult
    signal positionChanged()
    signal activated()
    signal regionSelected(int page, rect normalizedRegion)
    // Ask AI on a figure, table or equation preview: its region with the caption (page-relative).
    signal figureAiRequested(int page, rect normalizedRegion, string label)
    // A highlight or comment on words, to ask the AI about (with its comment; a reading guide's in its own chat).
    signal markAiRequested(var mark)

    // Previous and next page (← / →, the toolbar arrows and the mouse's side buttons).
    function previousPage() { if (ready && currentPage > 0) jump(currentPage - 1, 0, 0) }
    function nextPage() { if (ready && currentPage < pageCount - 1) jump(currentPage + 1, 0, 0) }
    // A password given before (this session, or remembered) is tried first, once per opening.
    function tryKnownPassword() {
        const known = researchStore.pdfPassword(source)
        if (!known.length || passwordDialog.autoTried === source.toString()) return false
        passwordDialog.autoTried = source.toString()
        pdfDocument.password = known
        return true
    }
    function openFile(url, position) {
        const otherFile = !researchStore.sameSource(source, url)
        if (otherFile) {
            // A password belongs to one file: unload the locked file first, so clearing the password
            // does not reload it, and the next file opens without it.
            if (pdfDocument.password.length) {
                source = ""
                pdfDocument.password = ""
            }
            passwordDialog.autoTried = ""
        }
        stopSourceMotion()
        spotlight.stop()
        if (pinching) cancelPinch()
        // A finger's fling on the last paper does not carry into this one.
        pages.cancelFlick()
        pendingPosition = position || {page: 0, y: 0, x: 0, zoom: 1}
        lastPosition = pendingPosition
        restoring = true
        captureMode = false
        selecting = false
        selectedText = ""
        if (activeSelection) activeSelection.clear()
        activeSelection = null
        selectedAnchor = null
        highlight = null
        search.searchString = ""
        if (researchStore.sameSource(source, url) && ready) {
            restoreTimer.restart()
        } else {
            // A password belongs to one file: clear it once the next file is the source, so the
            // locked file is not reloaded (and asked for again) on the way out.
            source = url
        }
        if (!url.toString().length) restoring = false
    }

    function position() {
        if (!ready || restoring) return lastPosition
        let index = pages.indexAt(10, pages.contentY + 28)
        if (index < 0) index = currentPage
        const item = pages.itemAtIndex(index)
        if (!item) return lastPosition
        return {page: index, y: Math.max(0, (pages.contentY - item.y) / Math.max(1, item.height)),
                x: Math.max(0, pages.contentX / Math.max(1, pages.contentWidth)), zoom: zoomFactor, fit: fitMode}
    }

    function updatePosition() {
        if (!ready || restoring) return
        lastPosition = position()
        currentPage = lastPosition.page
        positionChanged()
    }

    function jump(page, y, x) {
        stopSourceMotion()
        if (!ready || pageCount < 1) return
        restoring = true
        const target = Math.max(0, Math.min(pageCount - 1, page))
        pages.forceLayout()
        pages.positionViewAtIndex(target, ListView.Beginning)
        pages.forceLayout()
        const item = pages.itemAtIndex(target)
        if (item) pages.contentY = item.y + Math.max(0, y || 0) * item.height
        pages.contentX = Math.max(0, x || 0) * pages.contentWidth
        pages.returnToBounds()
        currentPage = target
        afterJump.restart()
    }
    Timer { id: afterJump; interval: 0; onTriggered: { root.restoring = false; root.updatePosition() } }

    function zoom(multiplier) {
        if (!ready) return
        if (pinching) endPinch()
        const saved = position()
        restoring = true
        zoomFactor = Math.max(0.5, Math.min(4, zoomFactor * multiplier))
        fitMode = ""
        holdForRedraw()
        Qt.callLater(function() { jump(saved.page, saved.y, saved.x) })
    }

    function fitWidth() {
        zoom(1 / zoomFactor)
        fitMode = "width"
    }
    // The zoom at which the current page is wholly visible (never wider than the width).
    function fitPageZoom(page) {
        const size = pdfDocument.pagePointSize(page === undefined ? currentPage : page), widthScale = Math.max(0.1, (layoutWidth - 56) / Math.max(1, firstPageWidth))
        return size.height > 0 ? Math.max(0.5, Math.min(1, (pages.height - 24) / (size.height * widthScale))) : 1
    }
    // Shows a whole page at a time; turning pages (← / →) then reads like a book.
    function fitPage() {
        if (!ready) return
        if (pinching) endPinch()
        restoring = true
        zoomFactor = fitPageZoom()
        fitMode = "page"
        holdForRedraw()
        const page = currentPage
        Qt.callLater(function() { jump(page, 0, 0) })
    }

    function anchorAt(point) {
        const y = pages.contentY + point.y
        let index = pages.indexAt(pages.contentWidth / 2, y)
        if (index < 0) index = pages.indexAt(pages.contentWidth / 2, y + pages.spacing)
        if (index < 0) index = currentPage
        const item = pages.itemAtIndex(index)
        if (!item) return null
        const left = (pages.contentWidth - item.pointSize.width * pageScale) / 2
        return {page: index, x: (pages.contentX + point.x - left) / pageScale, y: (y - item.y) / pageScale,
            viewportX: point.x, viewportY: point.y}
    }
    function placeAnchor(anchor, point) {
        pages.forceLayout()
        pages.positionViewAtIndex(anchor.page, ListView.Beginning)
        pages.forceLayout()
        const item = pages.itemAtIndex(anchor.page)
        if (!item) return
        const left = (pages.contentWidth - item.pointSize.width * pageScale) / 2
        pages.contentX = Math.max(0, Math.min(pages.contentWidth - pages.width, left + anchor.x * pageScale - point.x))
        const low = pages.originY - pages.topMargin
        const high = Math.max(low, pages.originY + pages.contentHeight - pages.height + pages.bottomMargin)
        pages.contentY = Math.max(low, Math.min(high, item.y + anchor.y * pageScale - point.y))
    }
    function beginPinch(point) {
        stopSourceMotion()
        if (!ready || restoring || pinching) return false
        pinchAnchor = anchorAt(point)
        if (!pinchAnchor) return false
        activated()
        positionTimer.stop()
        lastPosition = position()
        pages.cancelFlick()
        pinchStartZoom = zoomFactor
        pinchScale = 1
        pinchPoint = point
        pinching = true
        restoring = true
        return true
    }
    function updatePinch(scale, point) {
        if (!pinching || !Number.isFinite(scale) || scale <= 0) return
        pinchScale = Math.max(.5, Math.min(4, pinchStartZoom * scale)) / pinchStartZoom
        pinchPoint = point
    }
    // The new zoom is laid out and drawn once, with the anchor where the picture showed it.
    function endPinch() {
        if (!pinching) return
        const zoom = pinchStartZoom * pinchScale, anchor = pinchAnchor, point = pinchPoint
        pinching = false
        pinchScale = 1
        pinchAnchor = null
        if (zoom !== zoomFactor) {
            zoomFactor = zoom
            fitMode = ""
            holdForRedraw()
        }
        placeAnchor(anchor, point)
        restoring = false
        updatePosition()
    }
    function cancelPinch() {
        if (!pinching) return
        pinchScale = 1
        pinchPoint = Qt.point(pinchAnchor.viewportX, pinchAnchor.viewportY)
        endPinch()
    }

    function zoomByWheel(event) {
        const steps = event.angleDelta.y ? event.angleDelta.y / 120 : event.pixelDelta.y / 60
        if (!steps) { event.accepted = false; return }
        activated()
        zoom(Math.pow(1.15, Math.max(-4, Math.min(4, steps))))
        event.accepted = true
    }

    function nextMatch(direction) {
        if (matchCount > 0)
            search.currentResult = (search.currentResult + direction + matchCount) % matchCount
    }

    function showSource(page, rect, passage) {
        stopSourceMotion()
        spotlight.stop()
        clearSelection()
        pages.cancelFlick()
        highlight = {page: page, rect: rect}
        spotlightOpacity = 0; spotlightScale = .9
        const oldX = pages.contentX, oldY = pages.contentY
        restoring = true
        pages.positionViewAtIndex(page, ListView.Beginning)
        pages.forceLayout()
        const item = pages.itemAtIndex(page)
        const desiredY = item ? item.y + Math.max(0, rect.y - .08) * item.height : pages.contentY
        targetScrollY = Math.max(pages.originY - pages.topMargin,
                                Math.min(desiredY, pages.originY + pages.contentHeight - pages.height + pages.bottomMargin))
        const pageWidth = pdfDocument.pagePointSize(page).width * pageScale
        const left = (pages.contentWidth - pageWidth) / 2 + rect.x * pageWidth
        // Keep the current horizontal position if the target is already visible; never trigger rebound.
        targetScrollX = rect.width * pageWidth <= pages.width && left >= oldX && left + rect.width * pageWidth <= oldX + pages.width
            ? oldX : Math.max(0, Math.min(left - 24, pages.contentWidth - pages.width))
        pages.contentX = oldX; pages.contentY = oldY
        // Give long jumps more time without making nearby annotations feel sluggish.
        sourceScrollDuration = Math.round(Math.min(1500, 700 + Math.abs(targetScrollY - oldY) / Math.max(1, pages.height) * 90) * (passage ? passageScrollPace : 1))
        spotlightHold = passage ? passageLitFor : 0
        spotlightFade = passage ? passageFade : Theme.captureFadeDuration
        sourceScroll.restart(); spotlight.restart()
    }

    function stopSourceMotion() {
        if (sourceScroll.running) {
            sourceScroll.stop()
            restoring = false
            updatePosition()
        }
    }
    ParallelAnimation {
        id: sourceScroll
        NumberAnimation { target: pages; property: "contentY"; to: root.targetScrollY; duration: root.sourceScrollDuration; easing.type: Easing.InOutSine }
        NumberAnimation { target: pages; property: "contentX"; to: root.targetScrollX; duration: root.sourceScrollDuration; easing.type: Easing.InOutSine }
        onFinished: { root.restoring = false; root.updatePosition() }
    }
    SequentialAnimation {
        id: spotlight
        PauseAnimation { duration: Math.max(0, root.sourceScrollDuration - 120) }
        ParallelAnimation {
            NumberAnimation { target: root; property: "spotlightOpacity"; to: 1; duration: 160 }
            NumberAnimation { target: root; property: "spotlightScale"; to: 1; duration: 230; easing.type: Easing.OutBack }
        }
        PauseAnimation { duration: root.spotlightHold }
        ParallelAnimation {
            objectName: "captureSpotlightFade"
            NumberAnimation { target: root; property: "spotlightOpacity"; to: 0; duration: root.spotlightFade; easing.type: Easing.InOutQuad }
        }
    }

    function copySelection() {
        if (selectedText.length) researchStore.copyText(selectedText)
    }

    function clearCrossSelection() {
        crossPages.forEach(function(index) { const holder = pages.itemAtIndex(index); if (holder) holder.clearExtension() })
        if (selectionOrigin) selectionOrigin.clearExtension()
        crossPages = []; selectionOrigin = null
    }
    function clearSelection() {
        clearCrossSelection()
        if (activeSelection) activeSelection.clear()
        activeSelection = null
        selectedText = ""
        selectedAnchor = null
    }

    TapHandler {
        enabled: root.ready && !root.captureMode && !root.pinching && (!root.tool.length || root.tool === "highlight")
        // A click on empty page also lets go of a selected text box, picture or stroke. Two clicks take the word,
        // three the sentence, as in browsers and text editors.
        onTapped: function(eventPoint) {
            if (root.fingerSelection) return
            root.activated()
            root.spanByFinger = !!eventPoint.device && eventPoint.device.type === PointerDevice.TouchScreen
            if (tapCount >= 2 && root.selectUnitAt(eventPoint.position.x, eventPoint.position.y, tapCount === 2 ? "word" : "sentence")) return
            root.clearSelection(); if (!root.markPressed) root.selectedMarkId = ""
        }
    }
    // The word or the sentence at a point of the canvas, found off the interface thread (spanFound below).
    property int spanRequest: -1
    function selectUnitAt(px, py, unit) {
        const spot = pagePointAt(px, py)
        if (!spot || !ready) return false
        const size = pagePoints(spot.page)
        spanRequest = researchStore.references.spanAt(source, spot.page, Qt.point(spot.x * size.width, spot.y * size.height), unit)
        return true
    }
    Connections {
        target: researchStore.references
        function onSpanFound(request, span) {
            if (request !== root.spanRequest || span.page === undefined) return
            const holder = pages.itemAtIndex(span.page)
            if (!holder) return
            const finger = root.fingerSelection
            if (finger && finger.page === span.page) {
                root.fingerSelection = Object.assign({}, finger, {word: {from: span.from, to: span.to}})
                holder.selectSpan(span.from, span.to)
                if (finger.pointer) root.fingerSelectTo(holder, finger.pointer)
                return
            }
            if (!finger) holder.selectSpan(span.from, span.to)
        }
    }
    // A finger held on text selects the word there; moved on before it lifts, it carries the selection (within
    // that page), and the selection's actions come when it lifts. Pages do not scroll meanwhile.
    // {page, word: {from, to} in PDF points once found, pointer: the finger on the paper}
    property var fingerSelection: null
    // The word or sentence chosen came from a finger: the Pencil's highlighting does not take it.
    property bool spanByFinger: false
    function beginFingerSelection(page, viewPoint) {
        stopSourceMotion(); pages.cancelFlick()
        closeLinkPreview(); hoveredLink = null; leaveRest(true)
        clearSelection()
        fingerSelection = {page: page, word: null, pointer: null}
        selecting = true
        spanByFinger = true
        if (!selectUnitAt(viewPoint.x, viewPoint.y, "word")) endFingerSelection()
    }
    // The finger at point (on the page's paper): the selection runs from the word to it, the word kept whole.
    function fingerSelectTo(holder, point) {
        const finger = fingerSelection
        if (!finger || holder.index !== finger.page) return
        if (!finger.word) { finger.pointer = point; return }
        const scale = pageScale, word = finger.word
        const at = holder.snapToText(Qt.point(point.x / scale, point.y / scale))
        const start = holder.snapToText(word.from), end = holder.snapToText(word.to)
        // Reading order on the page: a line above, or further left on the same line.
        const before = function(a, b) { return a.y < b.y - .5 || (Math.abs(a.y - b.y) <= .5 && a.x < b.x) }
        const from = before(at, start) ? word.to : before(end, at) ? word.from : null
        holder.spanning = true
        holder.span = null
        holder.span = from ? {from: Qt.point(from.x * scale, from.y * scale), to: Qt.point(at.x * scale, at.y * scale)}
                           : {from: Qt.point(word.from.x * scale, word.from.y * scale), to: Qt.point(word.to.x * scale, word.to.y * scale)}
        holder.spanning = false
    }
    function endFingerSelection() {
        const finger = fingerSelection
        fingerSelection = null
        selecting = false
        spanByFinger = false
        const holder = finger ? pages.itemAtIndex(finger.page) : null
        if (holder && activeSelection === holder.pageSelection) {
            selectedText = holder.pageSelection.text
            rememberSelection(holder.pageSelection)
        }
    }

    // Selections across pages: the page where the drag started (origin) keeps its press point; pages up to
    // the pointer are added in order. Each page keeps its own verified PDF selection.
    property var crossPages: []
    property var selectionOrigin: null
    property point selectionPointer: Qt.point(0, 0)
    property point selectionPress: Qt.point(0, 0)
    function trackSelectionDrag(origin, pointer, press) {
        selectionOrigin = origin; selectionPointer = pointer; selectionPress = press
        const target = anchorAt(pointer)
        const forward = target && target.page > origin.index
        crossPages.forEach(function(index) { const holder = pages.itemAtIndex(index); if (holder) holder.clearExtension() })
        if (!target || target.page === origin.index || Math.abs(target.page - origin.index) > 3) {
            origin.clearExtension()
            crossPages = []
            return
        }
        const scale = pageScale
        origin.extendSelection(press, forward ? origin.textEnd(scale) : origin.textStart(scale))
        const list = []
        for (let i = origin.index + (forward ? 1 : -1); forward ? i <= target.page : i >= target.page; i += forward ? 1 : -1) {
            const holder = pages.itemAtIndex(i)
            if (!holder) continue
            const begin = holder.textStart(scale), end = holder.textEnd(scale)
            const snapped = i === target.page ? holder.snapToText(Qt.point(target.x, target.y)) : Qt.point(0, 0)
            const at = Qt.point(snapped.x * scale, snapped.y * scale)
            if (i === target.page) holder.extendSelection(forward ? begin : at, forward ? at : end)
            else holder.extendSelection(begin, end)
            list.push(i)
        }
        crossPages = list
        refreshCrossText()
    }
    function crossSegments() {
        if (!selectionOrigin || !crossPages.length) return []
        const indexes = crossPages.concat([selectionOrigin.index]).sort(function(a, b) { return a - b })
        return indexes.map(function(index) {
            const holder = index === selectionOrigin.index ? selectionOrigin : pages.itemAtIndex(index)
            const selection = holder.pageSelection, scale = selection.renderScale
            return {page: index, text: selection.text,
                from: Qt.point(selection.from.x / scale, selection.from.y / scale), to: Qt.point(selection.to.x / scale, selection.to.y / scale)}
        }).filter(function(segment) { return segment.text.length > 0 })
    }
    function refreshCrossText() { selectedText = crossSegments().map(function(s) { return s.text }).join("\n") }
    // Scroll while a selection drag waits near the top or bottom edge.
    Timer {
        interval: 16; repeat: true
        running: root.selecting && root.selectionOrigin !== null && (root.selectionPointer.y < 24 || root.selectionPointer.y > root.height - 24)
        onTriggered: {
            const step = root.selectionPointer.y < 24 ? -Math.ceil((24 - root.selectionPointer.y) / 2) : Math.ceil((root.selectionPointer.y - root.height + 24) / 2)
            pages.contentY = Math.max(0, Math.min(pages.contentHeight - pages.height, pages.contentY + step))
            root.trackSelectionDrag(root.selectionOrigin, root.selectionPointer, root.selectionPress)
        }
    }
    function rememberSelection(selection) {
        if (crossPages.length) {
            const segments = crossSegments()
            if (!segments.length) { selectedAnchor = null; return }
            const last = segments[segments.length - 1]
            selectedText = segments.map(function(s) { return s.text }).join("\n")
            selectedAnchor = {page: last.page, text: selectedText, from: segments[0].from, to: last.to, segments: segments}
            return
        }
        // Freeze PDF-point endpoints before zoom, resizing or opening a dock changes the scale.
        selectedAnchor = selection.text.length ? {
            page: selection.page, text: selection.text,
            from: Qt.point(selection.from.x / selection.renderScale, selection.from.y / selection.renderScale),
            to: Qt.point(selection.to.x / selection.renderScale, selection.to.y / selection.renderScale)
        } : null
    }

    function highlightSelection() {
        // Not held back while earlier marks are being kept: Pencil highlights come one after another (the store
        // asks to wait only when several are still being kept).
        if (!selectedAnchor || selectedAnchor.text !== selectedText || selecting) return
        pendingHighlightSelection = selectedAnchor
        if (selectedAnchor.segments) {
            // One highlight per page, each verified against its page.
            const color = markColor
            selectedAnchor.segments.forEach(function(s) { researchStore.highlightText(source, s.page, s.from, s.to, s.text, color) })
            return
        }
        researchStore.highlightText(source, selectedAnchor.page, selectedAnchor.from, selectedAnchor.to, selectedAnchor.text, markColor)
    }

    // A whole page stays fitted when the window or split changes height.
    onHeightChanged: if (fitMode === "page" && ready && !restoring) { pendingPosition = lastPosition; restoring = true; restoreTimer.restart() }
    onWidthChanged: {
        if (rasterWidth <= 0) rasterWidth = width
        else rasterSettle.restart()
        stopSourceMotion()
        if (pinching) cancelPinch()
    }
    onVisibleChanged: if (!visible && pinching) endPinch()

    Timer {
        id: restoreTimer
        interval: 80
        onTriggered: {
            if (!root.ready) return
            const saved = root.pendingPosition || root.lastPosition
            root.fitMode = saved.fit !== undefined ? saved.fit : ((saved.zoom || 1) === 1 ? "width" : "")
            root.zoomFactor = root.fitMode === "page" ? root.fitPageZoom(saved.page || 0) : root.fitMode === "width" ? 1 : Math.max(0.5, Math.min(4, saved.zoom || 1))
            root.pendingPosition = null
            Qt.callLater(function() { root.jump(saved.page || 0, saved.y || 0, saved.x || 0) })
        }
    }
    Timer { id: positionTimer; interval: 180; onTriggered: root.updatePosition() }

    PdfDocument {
        id: pdfDocument
        source: root.source
        onStatusChanged: function(status) {
            // A locked file may also just fail to load; a known password is then tried once.
            if (status === PdfDocument.Error && !pdfDocument.password.length) root.tryKnownPassword()
            if (status === PdfDocument.Ready) {
                restoreTimer.restart()
                // A password that worked is shared with indexing, annotations, printing and AI.
                if (passwordDialog.tried.length) researchStore.rememberPdfPassword(root.source, passwordDialog.tried, passwordDialog.keep)
                passwordDialog.tried = ""
            }
        }
        onPasswordRequired: if (!root.tryKnownPassword()) passwordDialog.open()
    }

    PdfSearchModel {
        id: search
        document: pdfDocument
        currentPage: root.currentPage
        onCurrentResultChanged: {
            if (currentResult >= 0 && root.matchCount > 0) {
                const link = currentResultLink
                const size = pdfDocument.pagePointSize(link.page)
                root.jump(link.page, Math.max(0, link.location.y / size.height - 0.1), 0)
            }
        }
    }

    Connections {
        target: search
        function updateCount() {
            root.matchCount = search.rowCount()
            if (root.matchCount > 0 && search.currentResult < 0) search.currentResult = 0
        }
        function onRowsInserted() { updateCount() }
        function onRowsRemoved() { updateCount() }
        function onModelReset() { updateCount() }
    }

    // The picture theme's picture around the pages; each page shows the same part of it (pagePicture).
    PictureLayer { id: pictureBackdrop; objectName: "pdfPicture"; anchors.fill: parent }
    ListView {
        id: pages
        objectName: "pageList"
        anchors.fill: parent
        clip: true
        interactive: !root.overPreview && !root.pinching && !root.fingerSelection
        spacing: 16
        topMargin: 16
        bottomMargin: 16
        // The pinch's picture (see pinchScale) is on the content, so the view's clip and scrolling stay.
        Component.onCompleted: contentItem.transform = [pinchZoom, pinchMove]
        Scale { id: pinchZoom; xScale: root.pinchScale; yScale: root.pinchScale }
        Translate { id: pinchMove; x: root.pinchShift.x; y: root.pinchShift.y }
        // Pinching out shows more than the view: the pages kept just beyond it are drawn meanwhile.
        displayMarginBeginning: root.pinching ? height / 2 : 0
        displayMarginEnd: root.pinching ? height / 2 : 0
        model: root.ready ? pdfDocument.pageCount : 0
        contentWidth: Math.max(width, pdfDocument.maxPageWidth * root.pageScale + 40)
        // Mouse dragging selects text; scrolling uses the wheel, trackpad or scrollbar.
        acceptedButtons: Qt.NoButton
        flickableDirection: Flickable.AutoFlickDirection
        boundsBehavior: Flickable.StopAtBounds
        cacheBuffer: Math.max(0, height * 0.5)
        onContentYChanged: { if (!root.restoring) positionTimer.restart(); if ((root.linkPreview || root.pendingPreview) && !root.restoring && Math.abs(contentY - root.previewContentY) > 24) root.closeLinkPreview() }
        onContentXChanged: if (!root.restoring) positionTimer.restart()
        onMovementEnded: root.updatePosition()
        onMovementStarted: root.stopSourceMotion()
        ScrollBar.vertical: ScrollBar {
            objectName: "pdfVerticalScrollBar"
            parent: root; z: 50
            x: root.width - width; y: 0; width: 16; height: pages.height
            policy: ScrollBar.AsNeeded; interactive: true; minimumSize: .05; padding: 3
            onPressedChanged: if (pressed) root.stopSourceMotion()
            background: Item {}
            // Over the pages, shown only while scrolling or under the pointer.
            contentItem: Rectangle {
                id: verticalHandle
                implicitWidth: 8; implicitHeight: 36; radius: 4
                color: root.scrollHandleColor(parent)
                opacity: 0
                states: State {
                    name: "shown"
                    when: root.scrollBarShown(verticalHandle.parent)
                    PropertyChanges { target: verticalHandle; opacity: 1 }
                }
                transitions: Transition {
                    from: "shown"
                    SequentialAnimation {
                        PauseAnimation { duration: root.scrollBarHold }
                        NumberAnimation { target: verticalHandle; property: "opacity"; duration: 250 }
                    }
                }
            }
        }
        ScrollBar.horizontal: ScrollBar {
            objectName: "pdfHorizontalScrollBar"
            parent: root; z: 50
            x: 0; y: root.height - height; width: pages.width; height: 14
            policy: ScrollBar.AsNeeded; interactive: true; minimumSize: .05; padding: 3
            onPressedChanged: if (pressed) root.stopSourceMotion()
            background: Item {}
            contentItem: Rectangle {
                id: horizontalHandle
                implicitWidth: 36; implicitHeight: 8; radius: 4
                color: root.scrollHandleColor(parent)
                opacity: 0
                states: State {
                    name: "shown"
                    when: root.scrollBarShown(horizontalHandle.parent)
                    PropertyChanges { target: horizontalHandle; opacity: 1 }
                }
                transitions: Transition {
                    from: "shown"
                    SequentialAnimation {
                        PauseAnimation { duration: root.scrollBarHold }
                        NumberAnimation { target: horizontalHandle; property: "opacity"; duration: 250 }
                    }
                }
            }
        }
        // A mouse wheel with Shift scrolls sideways when the page is wider than the view.
        WheelHandler {
            target: null
            enabled: root.ready && !root.overPreview && pages.contentWidth > pages.width
            acceptedDevices: PointerDevice.Mouse
            acceptedModifiers: Qt.ShiftModifier
            onWheel: function(event) {
                const step = event.angleDelta.y !== 0 ? event.angleDelta.y : event.angleDelta.x
                root.scrollAcross(-step / 120 * 60)
            }
        }
        WheelHandler {
            target: null
            enabled: root.ready && !root.overPreview
            acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
            acceptedModifiers: Qt.ControlModifier
            onWheel: function(event) { root.zoomByWheel(event) }
        }
        WheelHandler {
            target: null
            enabled: root.ready && !root.overPreview && Qt.platform.os === "osx"
            acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
            // Qt maps the physical macOS Control key to MetaModifier.
            acceptedModifiers: Qt.MetaModifier
            onWheel: function(event) { root.zoomByWheel(event) }
        }

        delegate: Item {
            id: pageHolder
            readonly property alias paperItem: paper
            property real selectionScale: root.pageScale
            required property int index
            readonly property size pointSize: pdfDocument.pagePointSize(index)
            property var lineMetrics: []
            property bool metricsReady: false
            // A word or sentence chosen by clicks: the selection between these points (pixels at selectionScale)
            // until the next drag.
            property var span: null
            property bool spanning: false
            function selectSpan(from, to) {
                root.clearSelection()
                selectionScale = root.pageScale
                ensureMetrics()
                root.activeSelection = selection
                // Through null, so the same word chosen again after a clear is selected again.
                spanning = true
                span = null
                span = {from: Qt.point(from.x * root.pageScale, from.y * root.pageScale), to: Qt.point(to.x * root.pageScale, to.y * root.pageScale)}
                spanning = false
                root.selectedText = selection.text
                root.rememberSelection(selection)
                selection.forceActiveFocus()
                if (root.tool === "highlight" && !root.spanByFinger) Qt.callLater(function() { root.highlightSelection() })
            }
            function ensureMetrics() {
                if (!metricsReady) {
                    pageText.selectAll()
                    lineMetrics = selectionGeometry.lineRectangles(pageText.geometry)
                    metricsReady = true
                }
            }
            // A link under p (in the page's view coordinates).
            function linkAt(p) {
                for (let i = 0; i < pageLinks.count; ++i) {
                    const link = pageLinks.itemAt(i)
                    if (link && p.x >= link.x && p.x <= link.x + link.width && p.y >= link.y && p.y <= link.y + link.height) return link
                }
                return null
            }
            function overText(x, y) {
                return lineMetrics.some(function(r) {
                    return x >= r.x && x <= r.x + r.width && y >= r.y && y <= r.y + r.height
                })
            }
            // Part of a selection that started on another page: from/to are set by the canvas, not this page's drag.
            property bool extended: false
            property point extFrom: Qt.point(0, 0)
            property point extTo: Qt.point(0, 0)
            readonly property alias pageSelection: selection
            function extendSelection(from, to) {
                // Release hold before moving the endpoints; a held selection ignores new points.
                if (!extended) { selectionScale = root.pageScale; extended = true; selection.hold = false }
                extFrom = from; extTo = to
                selection.from = from; selection.to = to
            }
            // Selections are hit-tested to characters, so "page start/end" must be on text, not page corners.
            function textStart(scale) {
                ensureMetrics()
                const line = lineMetrics.length ? lineMetrics[0] : null
                return line ? Qt.point((line.x + .5) * scale, (line.y + line.height / 2) * scale) : Qt.point(0, 0)
            }
            function textEnd(scale) {
                ensureMetrics()
                const line = lineMetrics.length ? lineMetrics[lineMetrics.length - 1] : null
                return line ? Qt.point((line.x + line.width - .5) * scale, (line.y + line.height / 2) * scale)
                            : Qt.point(pointSize.width * scale, pointSize.height * scale)
            }
            // The nearest point on a text line (PDF points), so a drag ending in a margin still selects text.
            function snapToText(point) {
                ensureMetrics()
                let best = null, distance = Infinity
                // Vertical and horizontal distance, so a drag past a column's edge stays in that column.
                lineMetrics.forEach(function(line) {
                    const dy = point.y < line.y ? line.y - point.y : point.y > line.y + line.height ? point.y - line.y - line.height : 0
                    const dx = point.x < line.x ? line.x - point.x : point.x > line.x + line.width ? point.x - line.x - line.width : 0
                    const d = dy + dx * .5
                    if (d < distance) { distance = d; best = line }
                })
                if (!best) return point
                return Qt.point(Math.max(best.x + .5, Math.min(best.x + best.width - .5, point.x)), best.y + best.height / 2)
            }
            function clearExtension() {
                if (!extended) return
                extended = false
                if (!selectionDrag.active) selection.clear()
                selection.from = Qt.binding(function() { return selectionDrag.centroid.pressPosition })
                selection.to = Qt.binding(function() { return selectionDrag.centroid.position })
                selection.hold = Qt.binding(function() { return !selectionDrag.active })
            }
            function selectWholePage() {
                selection.selectAll(); root.activeSelection = selection; root.selectedText = selection.text
                root.selectedAnchor = {page:index,text:selection.text,from:Qt.point(0,0),to:Qt.point(pointSize.width,pointSize.height)}
            }
            PdfSelection {
                id: pageText
                visible: false
                document: pdfDocument
                page: pageHolder.index
            }
            width: pages.contentWidth
            height: pointSize.height * root.pageScale

            Rectangle {
                id: paper
                objectName: "paperPage" + pageHolder.index
                width: pageHolder.pointSize.width * root.pageScale
                height: pageHolder.height
                anchors.horizontalCenter: parent.horizontalCenter
                color: root.invertPages ? Theme.paperInverted : Theme.paper

                // The picture theme's picture through the paper, under the ink: the part of it that is
                // behind this page, as strong as around the pages.
                PictureLayer {
                    objectName: "pagePicture" + pageHolder.index
                    anchors.fill: parent
                    areaWidth: pictureBackdrop.width; areaHeight: pictureBackdrop.height
                    origin: Qt.point(pageHolder.x + paper.x - pages.contentX, pageHolder.y + paper.y - pages.contentY)
                }

                PdfPageImage {
                    id: pageImage
                    objectName: "pageImage" + pageHolder.index
                    anchors.fill: parent
                    document: pdfDocument
                    currentFrame: pageHolder.index
                    asynchronous: true
                    retainWhileLoading: true
                    cache: false
                    sourceSize.width: Math.min(4096, Math.ceil(pageHolder.pointSize.width * root.rasterScale * Screen.devicePixelRatio))
                    fillMode: Image.PreserveAspectFit
                    // Counted while drawing, so background work can wait for the pages on screen.
                    property bool counted: false
                    onStatusChanged: {
                        const loading = status === Image.Loading
                        if (loading !== counted) { counted = loading; root.loadingPages += loading ? 1 : -1 }
                    }
                    Component.onDestruction: if (counted) root.loadingPages--
                    // Dark pages (Settings → Appearance): only while the option is on, so it costs nothing otherwise.
                    layer.enabled: root.invertPages
                    layer.effect: ShaderEffect { objectName: "invertEffect"; fragmentShader: "qrc:/owelk/shaders/invert.frag.qsb" }
                }

                // Only for a page with nothing on it yet, and only when it is slow: a redraw after a zoom
                // keeps showing the previous image instead.
                Timer {
                    id: slowPage
                    property bool slow: false
                    interval: 300
                    running: pageImage.status === Image.Loading && pageImage.paintedWidth === 0
                    onRunningChanged: if (running) slow = false
                    onTriggered: slow = true
                }
                BusyIndicator {
                    objectName: "pageBusy" + pageHolder.index
                    anchors.centerIn: parent
                    running: slowPage.slow && pageImage.status === Image.Loading && pageImage.paintedWidth === 0
                    visible: running
                }

                Label {
                    anchors.centerIn: parent
                    visible: pageImage.status === Image.Error
                    text: qsTr("Cannot display this page. Please reopen the PDF.")
                    width: parent.width - 32
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                    color: Theme.textSecondary
                }

                Shape {
                    anchors.fill: parent
                    visible: pageImage.status === Image.Ready
                    ShapePath {
                        strokeWidth: -1
                        fillColor: Theme.searchMatch
                        scale: Qt.size(root.pageScale, root.pageScale)
                        PathMultiline {
                            id: matches
                            function refresh() { paths = search.boundingPolygonsOnPage(pageHolder.index) }
                            Component.onCompleted: refresh()
                        }
                    }
                    Connections {
                        target: search
                        function onCurrentPageBoundingPolygonsChanged() { matches.refresh() }
                        function onSearchStringChanged() { matches.refresh() }
                    }
                    Connections {
                        target: root
                        function onMatchCountChanged() { matches.refresh() }
                    }
                }

                MouseArea {
                    id: textHover
                    objectName: "textHover" + pageHolder.index
                    anchors.fill: parent
                    hoverEnabled: true
                    onEntered: pageHolder.ensureMetrics()
                    onPositionChanged: function(mouse) {
                        const x = mouse.x / root.pageScale, y = mouse.y / root.pageScale
                        if (pageHolder.overText(x, y)) root.restOn(pageHolder.index, Qt.point(x, y), mapToItem(root, mouse.x, mouse.y))
                        else root.leaveRest()
                    }
                    onExited: root.leaveRest()
                    acceptedButtons: Qt.RightButton
                    cursorShape: !root.captureMode && (!root.tool.length || root.tool === "highlight")
                        && containsMouse && pageHolder.overText(mouseX / root.pageScale, mouseY / root.pageScale)
                        ? Qt.IBeamCursor : Qt.ArrowCursor
                    onPressed: function(mouse) { root.contextPressed(pageHolder.index, Qt.point(mouse.x / root.pageScale, mouse.y / root.pageScale)) }
                    onClicked: function(mouse) { root.contextRequested(mapToItem(root, mouse.x, mouse.y), pageHolder.index, Qt.point(mouse.x / root.pageScale, mouse.y / root.pageScale)) }
                }
                // (Beside textHover, not in it: a handler inside a MouseArea makes it take every button.)
                // A finger has no hover: a tap on text shows what the pointer resting there would (a reference's
                // entry, a symbol's meaning), and the next tap puts it away. Links take their own taps.
                TapHandler {
                    objectName: "textTap" + pageHolder.index
                    acceptedDevices: PointerDevice.TouchScreen
                    enabled: !root.captureMode
                    onTapped: function(point) {
                        if (root.fingerSelection) return
                        const p = point.position, x = p.x / root.pageScale, y = p.y / root.pageScale
                        if (pageHolder.linkAt(p)) return
                        if (root.linkPreview || root.pendingPreview || root.symbolHint) { root.closeLinkPreview(); root.hoveredLink = null; root.leaveRest(true); return }
                        pageHolder.ensureMetrics()
                        if (pageHolder.overText(x, y)) root.restOn(pageHolder.index, Qt.point(x, y), textHover.mapToItem(root, p.x, p.y), true)
                        else root.leaveRest(true)
                    }
                }
                // A finger held still: on text it selects the word (fingerSelection), elsewhere it opens the page's
                // menu, as a right click. A moment later than a mark's or a link's own hold, which let go of the finger
                // first.
                TapHandler {
                    id: pageHold
                    objectName: "pageHold" + pageHolder.index
                    acceptedDevices: PointerDevice.TouchScreen
                    longPressThreshold: 0.55
                    enabled: !root.captureMode
                    onLongPressed: {
                        const p = pageHold.point.position, at = Qt.point(p.x / root.pageScale, p.y / root.pageScale)
                        const view = textHover.mapToItem(root, p.x, p.y)
                        if (highlightMenu.visible || root.linkPreview || root.pendingPreview) return
                        pageHolder.ensureMetrics()
                        if (pageHolder.overText(at.x, at.y)) { root.beginFingerSelection(pageHolder.index, view); return }
                        // The menu opens under the finger: it is let go, so lifting it chooses nothing.
                        Theme.cancelTouches()
                        Qt.callLater(function() {
                            root.contextPressed(pageHolder.index, at)
                            root.contextRequested(view, pageHolder.index, at)
                        })
                    }
                }
                // The finger that selects, followed wherever it goes until it lifts.
                PointHandler {
                    objectName: "fingerPoint" + pageHolder.index
                    acceptedDevices: PointerDevice.TouchScreen
                    onPointChanged: if (active && root.fingerSelection) root.fingerSelectTo(pageHolder, point.position)
                    onActiveChanged: if (!active && root.fingerSelection) Qt.callLater(root.endFingerSelection)
                }
                Repeater {
                    model: root.savedHighlights.filter(function(h) { return h.page === pageHolder.index })
                    delegate: Item {
                        id: persistentMark
                        required property var modelData
                        anchors.fill: parent
                        visible: !root.erasing[modelData.id]
                        Repeater {
                            model: persistentMark.modelData.rectangles
                            delegate: Item {
                                required property var modelData
                                required property int index
                                objectName: "savedHighlight-" + persistentMark.modelData.id
                                // While its frame is dragged, the mark follows the new box (single-box marks).
                                readonly property var shown: index === 0 && root.markEdit && root.markEdit.id === persistentMark.modelData.id ? root.markEdit.rect : modelData
                                x: shown.x * paper.width; y: shown.y * paper.height
                                width: shown.width * paper.width; height: shown.height * paper.height
                                // Highlights tint the text; comments and marked regions only outline their place.
                                Rectangle {
                                    objectName: "markShape-" + persistentMark.modelData.id
                                    readonly property bool area: persistentMark.modelData.kind === "area"
                                    readonly property bool outline: persistentMark.modelData.kind === "comment" || area
                                    readonly property color ink: persistentMark.modelData.color || Theme.accent
                                    anchors.fill: parent
                                    visible: persistentMark.modelData.kind === "highlight" || outline
                                    radius: outline ? 2 : 0
                                    color: outline ? "transparent" : Qt.rgba(ink.r, ink.g, ink.b, .28)
                                    border.width: outline ? 1.5 : 0
                                    border.color: ink
                                }
                                Rectangle {
                                    objectName: "focusedMark-" + persistentMark.modelData.id
                                    anchors.fill: parent; anchors.margins: -2
                                    visible: root.focusedMark === persistentMark.modelData.id
                                    color: "transparent"; radius: 2
                                    border.width: 2; border.color: Theme.accent
                                }
                                // A text box at its own size (PDF points; older boxes 14 pt). The editor grows the box to
                                // fit, so nothing is clipped.
                                Text {
                                    objectName: "textBox-" + persistentMark.modelData.id
                                    anchors.fill: parent
                                    visible: persistentMark.modelData.kind === "text"
                                    text: persistentMark.modelData.body || ""
                                    textFormat: Text.PlainText; wrapMode: Text.Wrap
                                    color: persistentMark.modelData.color
                                    font.pixelSize: Math.max(1, (persistentMark.modelData.fontSize || 14) * root.pageScale)
                                }
                                Image { anchors.fill: parent; visible: persistentMark.modelData.kind === "image"; source: visible ? persistentMark.modelData.image : ""; fillMode: Image.Stretch; asynchronous: true }
                                Canvas {
                                    id: savedStroke
                                    objectName: "savedStroke-" + persistentMark.modelData.id
                                    // The stored rectangle bounds the stroke centre line; pad it so round caps and
                                    // line width are never cut at the box edge.
                                    readonly property real pad: root.pageScale + 3
                                    readonly property var points: persistentMark.modelData.drawing || []
                                    // Stored points are scaled into the shown box, so a resized stroke follows live.
                                    function mapX(p) { const r = parent.modelData, b = parent.shown; return (p.x - r.x) / Math.max(1e-6, r.width) * b.width * paper.width + pad }
                                    function mapY(p) { const r = parent.modelData, b = parent.shown; return (p.y - r.y) / Math.max(1e-6, r.height) * b.height * paper.height + pad }
                                    x: -pad; y: -pad; width: parent.width + 2 * pad; height: parent.height + 2 * pad
                                    visible: persistentMark.modelData.kind === "draw"
                                    onWidthChanged: requestPaint(); onHeightChanged: requestPaint()
                                    onPaint: {
                                        const c = getContext("2d"); c.reset()
                                        c.strokeStyle = persistentMark.modelData.color; c.lineWidth = 2 * root.pageScale
                                        c.lineJoin = "round"; c.lineCap = "round"; c.beginPath()
                                        Stroke.trace(c, points, mapX, mapY); c.stroke()
                                    }
                                }
                                MouseArea {
                                    id: markArea
                                    objectName: "markArea-" + persistentMark.modelData.id
                                    readonly property bool selectable: root.adjustable(persistentMark.modelData) && !root.tool.length
                                    anchors.fill: persistentMark.modelData.kind === "draw" ? savedStroke : parent
                                    // Right: its menu. Left: selects marks that can be moved and resized; text
                                    // marks let a left press through so text can still be selected under them.
                                    acceptedButtons: Qt.LeftButton | Qt.RightButton
                                    enabled: !root.captureMode
                                    cursorShape: persistentMark.modelData.text || persistentMark.modelData.kind === "area" ? Qt.IBeamCursor : selectable ? Qt.PointingHandCursor : Qt.ArrowCursor
                                    // Only the ink is a drawing's hit area, and only the edge a region's; the space inside
                                    // keeps text actions.
                                    onPressed: function(mouse) {
                                        if (mouse.button === Qt.LeftButton && !selectable) { mouse.accepted = false; return }
                                        const edge = Math.max(6, 2 * root.pageScale)
                                        if (mouse.button === Qt.LeftButton && persistentMark.modelData.kind === "area" && mouse.x > edge
                                            && mouse.y > edge && mouse.x < width - edge && mouse.y < height - edge) { mouse.accepted = false; return }
                                        if (mouse.button === Qt.LeftButton) root.markPressed = true
                                        if (persistentMark.modelData.kind === "draw"
                                            && Stroke.distance(savedStroke.points, mouse.x, mouse.y, savedStroke.mapX, savedStroke.mapY)
                                               > Math.max(6, 2 * root.pageScale)) mouse.accepted = false
                                    }
                                    onReleased: root.markReleased()
                                    onDoubleClicked: function(mouse) {
                                        if (mouse.button === Qt.LeftButton && persistentMark.modelData.kind !== "draw") root.editRequested(persistentMark.modelData, null)
                                    }
                                    onClicked: function(mouse) {
                                        if (mouse.button === Qt.LeftButton) { root.activated(); root.selectedMarkId = persistentMark.modelData.id; return }
                                        openMenu(Qt.point(mouse.x, mouse.y))
                                    }
                                    function openMenu(p) {
                                        root.removingHighlight = persistentMark.modelData.id
                                        root.editingMark = persistentMark.modelData
                                        root.markMenuPosition = mapToItem(root, p.x, p.y)
                                        highlightMenu.popup(parent, p.x, p.y)
                                    }
                                    // A finger held on a mark: its menu, as a right click (markHold, below, which hears marks
                                    // that let a press through too); a Pencil held on one, after a moment longer.
                                    onPressAndHold: function(mouse) {
                                        if (mouse.source !== Qt.MouseEventNotSynthesized && !highlightMenu.visible) openMenu(Qt.point(mouse.x, mouse.y))
                                    }
                                }
                                ContextTap {
                                    objectName: "markHold-" + persistentMark.modelData.id
                                    acceptedDevices: PointerDevice.TouchScreen
                                    longPressThreshold: 0.4
                                    onRequested: function(point) { markArea.openMenu(markArea.mapFromItem(parent, point.position.x, point.position.y)) }
                                }
                                IconButton {
                                    objectName: "commentMarker-" + persistentMark.modelData.id + "-" + index
                                    visible: index === 0 && (!!persistentMark.modelData.body && persistentMark.modelData.kind !== "text")
                                    icon.name: "comment"
                                    // The comment shows in a card (markTip) with its Markdown and math, not as a plain tip.
                                    Accessible.name: persistentMark.modelData.body || ""
                                    anchors.right: parent.right; y: -height / 2
                                    onHoveredChanged: {
                                        if (hovered) {
                                            const at = mapToItem(root, width / 2, height)
                                            root.markTip = {mark: persistentMark.modelData, x: at.x, y: at.y}
                                        } else if (root.markTip && root.markTip.mark.id === persistentMark.modelData.id) root.markTip = null
                                    }
                                    onClicked: { root.markTip = null; root.editRequested(persistentMark.modelData, null) }
                                }
                            }
                        }
                    }
                }

                // A selected text box, picture, pen stroke or spot comment (left click on it): corner handles
                // resize it (text reflows live, pictures keep their shape, strokes scale), the frame moves it, a
                // double click edits it. Highlights and comments on a sentence stay with their text.
                Item {
                    id: markFrame
                    objectName: "markFrame" + pageHolder.index
                    readonly property var record: root.selectedMark && root.selectedMark.page === pageHolder.index ? root.selectedMark : null
                    readonly property var box: !record ? null : root.markEdit && root.markEdit.id === record.id ? root.markEdit.rect : record.rectangles[0]
                    visible: !!box && !root.captureMode
                    z: 40
                    x: box ? box.x * paper.width - 3 : 0; y: box ? box.y * paper.height - 3 : 0
                    width: box ? box.width * paper.width + 6 : 0; height: box ? box.height * paper.height + 6 : 0
                    Rectangle { anchors.fill: parent; color: "transparent"; border.color: Theme.accent; border.width: 1.5; radius: 2 }
                    // Dragging the frame moves the mark.
                    MouseArea {
                        objectName: "markMove" + pageHolder.index
                        anchors.fill: parent; anchors.margins: 6
                        cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
                        // The page list must not take the drag over halfway.
                        preventStealing: true
                        onCanceled: root.markEdit = null
                        property point origin
                        onPressed: function(mouse) { origin = mapToItem(paper, mouse.x, mouse.y); root.beginMarkEdit(markFrame.record) }
                        onPositionChanged: function(mouse) {
                            if (!pressed || !root.markEdit) return
                            const p = mapToItem(paper, mouse.x, mouse.y), start = root.markEdit.original
                            const dx = (p.x - origin.x) / paper.width, dy = (p.y - origin.y) / paper.height
                            root.updateMarkEdit({x: Math.max(0, Math.min(1 - start.width, start.x + dx)), y: Math.max(0, Math.min(1 - start.height, start.y + dy)),
                                                 width: start.width, height: start.height})
                        }
                        onReleased: root.commitMarkEdit(paper)
                        onDoubleClicked: if (markFrame.record.kind !== "draw") root.editRequested(markFrame.record, null)
                    }
                    Repeater {
                        model: ["topLeft", "topRight", "bottomLeft", "bottomRight"]
                        delegate: Rectangle {
                            id: handle
                            required property string modelData
                            objectName: "markHandle-" + modelData
                            readonly property bool atRight: modelData.indexOf("Right") > 0
                            readonly property bool atBottom: modelData.indexOf("bottom") === 0
                            width: 10; height: 10; radius: 2
                            x: atRight ? parent.width - width / 2 - 1 : -width / 2 + 1
                            y: atBottom ? parent.height - height / 2 - 1 : -height / 2 + 1
                            color: Theme.content; border.color: Theme.accent; border.width: 1.5
                            MouseArea {
                                anchors.fill: parent; anchors.margins: -4
                                cursorShape: handle.atRight === handle.atBottom ? Qt.SizeFDiagCursor : Qt.SizeBDiagCursor
                                preventStealing: true
                                onCanceled: root.markEdit = null
                                onPressed: root.beginMarkEdit(markFrame.record)
                                onPositionChanged: function(mouse) {
                                    if (!pressed || !root.markEdit) return
                                    const p = mapToItem(paper, mouse.x, mouse.y)
                                    root.resizeMarkEdit(handle.atRight, handle.atBottom, p.x / paper.width, p.y / paper.height, paper)
                                }
                                onReleased: root.commitMarkEdit(paper)
                            }
                        }
                    }
                }
                Item {
                    objectName: "selectionOverlay" + pageHolder.index
                    anchors.fill: parent
                    visible: pageImage.status === Image.Ready
                    readonly property var rectangles: selectionGeometry.stableRectangles(selection.geometry, pageHolder.lineMetrics)
                    Repeater {
                        model: parent.rectangles
                        delegate: Rectangle {
                            required property var modelData
                            x: modelData.x * root.pageScale
                            y: modelData.y * root.pageScale
                            width: modelData.width * root.pageScale
                            height: modelData.height * root.pageScale
                            color: Theme.pageSelection
                        }
                    }
                }

                PdfSelection {
                    id: selection
                    objectName: "pageSelection" + pageHolder.index
                    anchors.fill: parent
                    document: pdfDocument
                    page: pageHolder.index
                    renderScale: pageHolder.selectionScale
                    from: pageHolder.span ? pageHolder.span.from : selectionDrag.centroid.pressPosition
                    to: pageHolder.span ? pageHolder.span.to : selectionDrag.centroid.position
                    hold: !selectionDrag.active && !pageHolder.spanning
                    onTextChanged: {
                        if (root.crossPages.length) root.refreshCrossText()
                        else if (root.activeSelection === selection) {
                            root.selectedText = text
                            if (selectionDrag.active) root.rememberSelection(selection)
                        }
                    }
                }

                DragHandler {
                    id: selectionDrag
                    target: null
                    // Off while a mark is pressed or its frame dragged, so it cannot take that drag over.
                    enabled: !root.captureMode && !root.pinching && (!root.tool.length || root.tool === "highlight")
                             && !root.markEdit && !root.markPressed && !root.overPreview
                    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad | PointerDevice.Stylus
                    onCentroidChanged: {
                        if (active) root.trackSelectionDrag(pageHolder, selection.mapToItem(root, centroid.position.x, centroid.position.y), centroid.pressPosition)
                    }
                    onActiveChanged: {
                        root.selecting = active
                        if (active) {
                            pageHolder.span = null
                            root.clearCrossSelection()
                            root.stopSourceMotion()
                            // Do not reinterpret held pixel endpoints at a new zoom/viewport scale.
                            pageHolder.selectionScale = root.pageScale
                            pageHolder.ensureMetrics()
                            root.activated()
                            if (root.activeSelection && root.activeSelection !== selection)
                                root.activeSelection.clear()
                            root.activeSelection = selection
                            root.selectedAnchor = null
                            root.selectedText = selection.text
                            selection.forceActiveFocus()
                        } else if (root.activeSelection === selection) {
                            root.rememberSelection(selection)
                            if (root.tool === "highlight") Qt.callLater(function() { root.highlightSelection() })
                        }
                    }
                }

                Repeater {
                    id: pageLinks
                    model: PdfLinkModel {
                        document: pdfDocument
                        // Delegates can outlive the old page count briefly when switching tabs.
                        page: root.ready && pageHolder.index < root.pageCount ? pageHolder.index : -1
                    }
                    delegate: PdfLinkDelegate {
                        objectName: "pdfLink-" + pageHolder.index + "-" + index
                        x: rectangle.x * root.pageScale
                        y: rectangle.y * root.pageScale
                        width: rectangle.width * root.pageScale
                        height: rectangle.height * root.pageScale
                        enabled: !root.captureMode
                        onTapped: function(link) {
                            root.closeLinkPreview()
                            root.activated()
                            if (link.page >= 0) {
                                const size = pdfDocument.pagePointSize(link.page)
                                root.jumpRemembering(link.page, link.location.y / size.height, 0)
                            } else if (/^https?:\/\//i.test(url.toString())) {
                                root.externalLinkRequested(url)
                            }
                        }
                        // A finger held on a reference shows where it points, as the pointer resting on it does
                        // (a tap follows it); the card stays until the next tap or reading on.
                        TapHandler {
                            objectName: "linkHold"
                            acceptedDevices: PointerDevice.TouchScreen
                            enabled: parent.page >= 0 && !root.captureMode
                            longPressThreshold: 0.4
                            onLongPressed: {
                                const linkItem = parent, p = point.position
                                Theme.cancelTouches()
                                root.fingerRest = false
                                root.hoveredLink = {page: linkItem.page, location: linkItem.location}
                                const size = pdfDocument.pagePointSize(linkItem.page)
                                const at = linkItem.mapToItem(root, 0, 0)
                                root.requestLinkPreview({page: linkItem.page, y: size.height > 0 ? linkItem.location.y / size.height : 0,
                                                         x: at.x, top: at.y, bottom: at.y + linkItem.height})
                                root.touchPreview = true
                                root.restOn(pageHolder.index, Qt.point((linkItem.x + p.x) / root.pageScale, (linkItem.y + p.y) / root.pageScale),
                                            linkItem.mapToItem(root, p.x, p.y), true)
                            }
                        }
                        // Where any link goes, at the bottom of the window: a page of this paper, or its address.
                        HoverHandler { id: linkAddressHover; enabled: !root.captureMode }
                        LinkReporter {
                            link: !linkAddressHover.hovered ? "" : parent.page >= 0 ? "#page=" + (parent.page + 1) : parent.url.toString()
                            label: parent.page >= 0 ? qsTr("Page %1").arg(parent.page + 1) : ""
                        }
                        // Hovering a reference ([12], Fig. 3, Eq. 2) shows where it points, in place.
                        // A link scrolled away or closed while under the pointer never reports leaving.
                        Component.onDestruction: if (workingLinkHover.hovered) root.hoveredLink = null
                        HoverHandler {
                            id: workingLinkHover
                            enabled: parent.page >= 0 && !root.captureMode && root.tool === ""
                            onHoveredChanged: {
                                if (root.fingerRest) return
                                const linkItem = parent
                                // Its destination, for reading the reference entry there when the link's own
                                // text is not a recognisable reference (an author name, say).
                                root.hoveredLink = hovered ? {page: linkItem.page, location: linkItem.location} : null
                                if (hovered) {
                                    const size = pdfDocument.pagePointSize(linkItem.page)
                                    const at = linkItem.mapToItem(root, 0, 0)
                                    root.requestLinkPreview({page: linkItem.page, y: size.height > 0 ? linkItem.location.y / size.height : 0,
                                                             x: at.x, top: at.y, bottom: at.y + linkItem.height})
                                } else root.leaveLinkPreview()
                            }
                            // The link takes the hover from the text below, so it passes the pointer on for
                            // the text lookup ([12] → its reference entry) itself.
                            onPointChanged: if (hovered) {
                                const linkItem = parent, p = point.position
                                root.restOn(pageHolder.index, Qt.point((linkItem.x + p.x) / root.pageScale, (linkItem.y + p.y) / root.pageScale),
                                            linkItem.mapToItem(root, p.x, p.y))
                            }
                        }
                    }
                }

                Rectangle {
                    objectName: "captureSourceBorder" + pageHolder.index
                    visible: root.highlight !== null && root.highlight.page === pageHolder.index
                    opacity: root.spotlightOpacity
                    scale: root.spotlightScale
                    property rect region: visible ? root.highlight.rect : Qt.rect(0, 0, 0, 0)
                    // A little room around the words, so the frame never covers them.
                    readonly property real pad: Math.max(5, 4 * root.pageScale)
                    x: region.x * paper.width - pad
                    y: region.y * paper.height - pad
                    width: region.width * paper.width + pad * 2
                    height: region.height * paper.height + pad * 2
                    color: "transparent"
                    radius: Theme.radius
                    border.color: Theme.captureBorder
                    border.width: 2
                }

                Canvas {
                    objectName: "pendingStrokes" + pageHolder.index
                    anchors.fill: parent
                    readonly property var strokes: root.pendingStrokes.filter(function(s) { return s.page === pageHolder.index })
                    visible: strokes.length > 0
                    onStrokesChanged: requestPaint()
                    onWidthChanged: requestPaint()
                    onPaint: {
                        const c = getContext("2d"); c.reset()
                        c.lineWidth = 2 * root.pageScale; c.lineCap = "round"; c.lineJoin = "round"
                        strokes.forEach(function(stroke) {
                            c.strokeStyle = stroke.color; c.beginPath()
                            Stroke.trace(c, stroke.points, function(p) { return p.x * width }, function(p) { return p.y * height })
                            c.stroke()
                        })
                    }
                }
                MouseArea {
                    id: annotationArea
                    objectName: "annotationArea" + pageHolder.index
                    anchors.fill: parent
                    enabled: ["comment", "text", "image", "draw", "area", "erase"].indexOf(root.tool) >= 0
                    visible: enabled; cursorShape: Qt.CrossCursor; preventStealing: true
                    property point start
                    property point end
                    property var points: []
                    property point lastSample
                    // A finger scrolls past it: only a Pencil, a mouse or a trackpad places marks. (The handler
                    // makes the area take every button, so the press says which.)
                    PointHandler { id: annotationFinger; acceptedDevices: PointerDevice.TouchScreen }
                    onPressed: function(mouse) {
                        if (annotationFinger.active || mouse.button !== Qt.LeftButton) { mouse.accepted = false; return }
                        root.activated(); root.clearSelection(); start=Qt.point(mouse.x,mouse.y); end=start; lastSample=start
                        if (root.tool === "erase") { root.eraserDown = true; root.eraseAlong(pageHolder, start, start); return }
                        points=[{x:start.x/width,y:start.y/height}]; liveStroke.requestPaint() }
                    onPositionChanged: function(mouse) {
                        if (!pressed) return
                        end=Qt.point(Math.max(0,Math.min(width,mouse.x)),Math.max(0,Math.min(height,mouse.y)))
                        if (root.tool === "erase") { root.eraseAlong(pageHolder, lastSample, end); lastSample = end; return }
                        // Skip sub-pixel jitter; it only adds kinks to the smoothed curve.
                        if(root.tool==="draw" && points.length<5000 && Math.hypot(end.x-lastSample.x,end.y-lastSample.y)>=1.5) {
                            points.push({x:end.x/width,y:end.y/height}); lastSample=end
                        }
                        liveStroke.requestPaint()
                    }
                    onReleased: {
                        if (root.tool === "erase") { root.finishErasing(); return }
                        let x=Math.min(start.x,end.x)/width,y=Math.min(start.y,end.y)/height,w=Math.abs(end.x-start.x)/width,h=Math.abs(end.y-start.y)/height
                        if(root.tool==="draw") {
                            if((end.x!==lastSample.x||end.y!==lastSample.y) && points.length<5000) points.push({x:end.x/width,y:end.y/height})
                            x=Math.min.apply(null,points.map(function(p){return p.x}));y=Math.min.apply(null,points.map(function(p){return p.y}))
                            w=Math.max.apply(null,points.map(function(p){return p.x}))-x;h=Math.max.apply(null,points.map(function(p){return p.y}))-y
                        }
                        if(w<.005)w=root.tool==="comment"?.035:root.tool==="draw"?.005:.3
                        if(h<.005)h=root.tool==="comment"?.025:root.tool==="draw"?.005:.12
                        root.annotationPlaced(pageHolder.index,{x:x,y:y,width:Math.min(w,1-x),height:Math.min(h,1-y)},points)
                        liveStroke.requestPaint()
                    }
                    onCanceled: if (root.tool === "erase") root.finishErasing()
                    // Where the eraser is, while it is down.
                    Rectangle {
                        readonly property real reach: Math.max(8, 4 * root.pageScale)
                        visible: annotationArea.pressed && root.tool === "erase"
                        x: annotationArea.end.x - reach; y: annotationArea.end.y - reach; width: reach * 2; height: width; radius: reach
                        color: "transparent"; border.width: 1.5; border.color: Theme.textSecondary
                    }
                    Rectangle { visible: annotationArea.pressed && root.tool!=="draw" && root.tool!=="erase"; x:Math.min(annotationArea.start.x,annotationArea.end.x);y:Math.min(annotationArea.start.y,annotationArea.end.y);width:Math.abs(annotationArea.end.x-annotationArea.start.x);height:Math.abs(annotationArea.end.y-annotationArea.start.y);color:"transparent";border.color:Theme.accent }
                    Canvas { id:liveStroke;anchors.fill:parent;visible:annotationArea.pressed&&root.tool==="draw";onPaint:{const c=getContext("2d");c.reset();c.strokeStyle=root.drawColor;c.lineWidth=2*root.pageScale;c.lineCap="round";c.lineJoin="round";c.beginPath();Stroke.trace(c,annotationArea.points,function(p){return p.x*width},function(p){return p.y*height});c.stroke()} }
                }

                MouseArea {
                    id: captureArea
                    objectName: "captureArea" + pageHolder.index
                    anchors.fill: parent
                    visible: root.captureMode
                    enabled: root.captureMode
                    cursorShape: Qt.CrossCursor
                    preventStealing: true
                    property point start
                    property point end
                    onPressed: function(mouse) {
                        root.activated()
                        start = Qt.point(mouse.x, mouse.y)
                        end = start
                    }
                    onPositionChanged: function(mouse) {
                        if (pressed)
                            end = Qt.point(Math.max(0, Math.min(width, mouse.x)),
                                           Math.max(0, Math.min(height, mouse.y)))
                    }
                    onReleased: {
                        if (selectionBox.width >= 4 && selectionBox.height >= 4)
                            root.regionSelected(pageHolder.index,
                                Qt.rect(selectionBox.x / width, selectionBox.y / height,
                                        selectionBox.width / width, selectionBox.height / height))
                    }
                    Rectangle {
                        id: selectionBox
                        visible: captureArea.pressed
                        x: Math.min(captureArea.start.x, captureArea.end.x)
                        y: Math.min(captureArea.start.y, captureArea.end.y)
                        width: Math.abs(captureArea.end.x - captureArea.start.x)
                        height: Math.abs(captureArea.end.y - captureArea.start.y)
                        color: Theme.overlay
                        border.color: Theme.overlayBorder
                        border.width: 2
                    }
                }
            }
            Component.onDestruction: {
                if (root.activeSelection === selection) {
                    root.activeSelection = null
                    root.selectedText = ""
                    root.selectedAnchor = null
                }
            }
        }
    }

    PinchHandler {
        id: pinch
        target: null
        enabled: root.ready && (!root.overPreview || active)
        acceptedDevices: PointerDevice.TouchPad | PointerDevice.TouchScreen
        rotationAxis.enabled: false
        onActiveScaleChanged: if (active) root.updatePinch(activeScale, centroid.position)
        onTranslationChanged: if (active) root.updatePinch(activeScale, centroid.position)
        onActiveChanged: {
            if (active) root.beginPinch(centroid.position)
            else root.endPinch()
        }
    }

    Dialog {
        id: passwordDialog
        objectName: "pdfPasswordDialog"
        anchors.centerIn: parent
        modal: true
        title: qsTr("PDF password")
        standardButtons: Dialog.Ok | Dialog.Cancel
        property string tried: ""
        property string autoTried: ""
        property bool keep: false
        onOpened: passwordField.forceActiveFocus()
        Column {
            spacing: 8
            TextField {
                id: passwordField
                objectName: "pdfPasswordField"
                width: 260
                placeholderText: qsTr("Enter password")
                echoMode: TextInput.Password
                onAccepted: passwordDialog.accept()
            }
            CheckBox { id: rememberPassword; objectName: "pdfPasswordRemember"; text: qsTr("Remember on this computer") }
        }
        onAccepted: {
            tried = passwordField.text; keep = rememberPassword.checked
            pdfDocument.password = passwordField.text
            passwordField.clear()
        }
        onRejected: passwordField.clear()
    }
    // --- Reference previews -------------------------------------------------------------------
    property var linkPreview: null
    property var pendingPreview: null
    // Where the pages were scrolled when the preview was asked for: reading on (not layout settling) closes it.
    property real previewContentY: 0
    // A working link waits for the text lookup: a reference shows its entries, figure or equation; only a
    // link that is none of these (a section, a page) shows the place it points to (onResolved).
    function requestLinkPreview(spec) { pendingPreview = spec; previewContentY = pages.contentY; previewHide.stop() }
    // A preview a finger asked for (held on a reference) stays until a tap or reading on: no hover leaves it.
    property bool touchPreview: false
    function leaveLinkPreview() { if (touchPreview) return; pendingPreview = null; if (!previewHover.hovered) previewHide.restart() }
    function closeLinkPreview() { previewHide.stop(); linkPreview = null; pendingPreview = null; touchPreview = false; fingerRest = false }
    // --- Pinned cards ------------------------------------------------------------------------------
    // Figures, tables and equations pinned from their previews float over the pages, up to three per tab (a
    // fourth replaces the oldest). pinTab is the tab in front (set by its group); a tab's pins go when it closes.
    property string pinTab: ""
    property var pinsByTab: ({})
    readonly property var pinnedCards: (pinsByTab[pinTab] || []).filter(function(p) { return p.source === root.source.toString() })
    // Where each card was moved and sized (by id), kept across tab switches without redrawing the others.
    property var pinPlaces: ({})
    property int pinsHovered: 0
    property int pinCount: 0
    function pin(spec) {
        const same = function(p) { return p.page === spec.page && p.kind === spec.kind && (p.label || "") === (spec.label || "") }
        const kept = (pinsByTab[pinTab] || []).filter(function(p) { return p.source !== root.source.toString() || !same(p) })
        const mine = kept.filter(function(p) { return p.source === root.source.toString() })
        const dropped = mine.length >= 3 ? mine[0].id : ""
        const next = Object.assign({}, pinsByTab)
        next[pinTab] = kept.filter(function(p) { return p.id !== dropped }).concat([{
            id: "pin" + (++pinCount), source: root.source.toString(), page: spec.page, y: spec.y || 0, kind: spec.kind,
            label: spec.label || "", rect: spec.rect || Qt.rect(0, 0, 0, 0), float: spec.float || null}])
        pinsByTab = next
    }
    function unpin(id) {
        const next = Object.assign({}, pinsByTab)
        next[pinTab] = (pinsByTab[pinTab] || []).filter(function(p) { return p.id !== id })
        pinsByTab = next
        delete pinPlaces[id]
    }
    // The group's tabs now; pins of tabs that are gone go too.
    function keepPins(tabIds) {
        const gone = Object.keys(pinsByTab).filter(function(tab) { return tab.length && tabIds.indexOf(tab) < 0 })
        if (!gone.length) return
        const next = Object.assign({}, pinsByTab)
        gone.forEach(function(tab) { (next[tab] || []).forEach(function(p) { delete root.pinPlaces[p.id] }); delete next[tab] })
        pinsByTab = next
    }
    // A pinned card's first size: the last one used for its kind (Settings keep it), else one that fits it.
    function pinSize(spec) {
        const saved = researchStore.setting("reader.pinSize." + spec.kind, "").split("x").map(Number)
        if (saved.length === 2 && saved[0] > 0 && saved[1] > 0) return Qt.size(saved[0], saved[1])
        const w = 360, a = spec.float
        return Qt.size(w, spec.kind === "equation" ? 150 : a && a.width > 0 ? a.height * (w - 16) / a.width + 16 + Theme.iconButton + 7 : 280)
    }
    // A citation shows its reference entries as a list (one or several); figures, tables and
    // equations keep the page view.
    function citedEntries(target) {
        if (target.entries && target.entries.length) return target.entries
        if ((target.kind !== "citation" && target.kind !== "author") || !target.text) return []
        return [{label: target.label, text: target.text, page: target.page, top: target.top, current: false}]
    }
    function goToEntry(entry) {
        const page = entry.page, top = Math.max(0, entry.top - .03)
        closeLinkPreview()
        jumpRemembering(page, top, 0)
    }
    // --- Adjusting a mark (text box, picture, pen stroke, spot comment) ---------------------------
    property string selectedMarkId: ""
    // A left press on a mark: the page's own tap (clear on empty space) leaves its selection alone.
    property bool markPressed: false
    function markReleased() { Qt.callLater(function() { markPressed = false }) }
    readonly property var selectedMark: selectedMarkId.length ? (savedHighlights.find(function(m) { return m.id === root.selectedMarkId }) || null) : null
    // While a frame is dragged: {id, kind, rect (shown), original (stored)}.
    property var markEdit: null
    onToolChanged: {
        selectedMarkId = ""
        if (Theme.touch && lastingTools.indexOf(tool) >= 0 && tool !== pencilTool) {
            previousPencilTool = pencilTool
            pencilTool = tool
            researchStore.setSetting("pencil.tool", tool.length ? tool : "select")
        }
    }
    onCaptureModeChanged: selectedMarkId = ""
    // Saving reloads the marks (briefly none): the selection stays, its frame returns with the mark.
    // Pen strokes drawn and still being kept: shown where they were drawn until the marks come back with them.
    property var pendingStrokes: []
    property int strokesSaving: 0
    function keepStroke(page, points, color) { strokesSaving++; pendingStrokes = pendingStrokes.concat([{page: page, points: points, color: color}]) }
    Connections {
        target: researchStore
        function onAnnotationFinished(ok, id) {
            if (root.strokesSaving > 0) root.strokesSaving--
            // Refused: no marks come back to replace it.
            if (!ok && root.strokesSaving === 0) root.pendingStrokes = []
        }
    }
    onSavedHighlightsChanged: {
        if (strokesSaving === 0 && pendingStrokes.length) pendingStrokes = []
        if (!pendingMarkSave) markEdit = null
        // What the eraser took is gone from the list now: nothing left to hide.
        if (!eraserDown && Object.keys(erasing).length) erasing = ({})
    }
    // --- The eraser ---------------------------------------------------------------------------------------
    // It takes the pen strokes and highlights it passes over (a highlight with a note stays: its menu removes it).
    // What it takes hides at once and goes when it lifts, in one step that one undo brings back.
    property var erasing: ({})
    property bool eraserDown: false
    function erasable(mark) { return mark.kind === "draw" || (mark.kind === "highlight" && !(mark.body || "").length) }
    // The eraser moved from one point to another of a page's paper (pixels).
    function eraseAlong(holder, from, to) {
        const paperItem = holder.paperItem, w = paperItem.width, h = paperItem.height
        const reach = Math.max(8, 4 * pageScale)
        const steps = Math.max(1, Math.ceil(Math.hypot(to.x - from.x, to.y - from.y) / (reach / 2)))
        const samples = []
        for (let i = 0; i <= steps; ++i) samples.push(Qt.point(from.x + (to.x - from.x) * i / steps, from.y + (to.y - from.y) * i / steps))
        const near = function(r, pad) {
            return samples.some(function(p) { return p.x >= r.x * w - pad && p.x <= (r.x + r.width) * w + pad && p.y >= r.y * h - pad && p.y <= (r.y + r.height) * h + pad })
        }
        const mapX = function(p) { return p.x * w }, mapY = function(p) { return p.y * h }
        let taken = null
        savedHighlights.forEach(function(mark) {
            if (mark.page !== holder.index || erasing[mark.id] || !erasable(mark) || !mark.rectangles || !mark.rectangles.length) return
            const hit = mark.kind === "draw"
                ? near(mark.rectangles[0], reach) && samples.some(function(p) { return Stroke.distance(mark.drawing || [], p.x, p.y, mapX, mapY) <= reach })
                : mark.rectangles.some(function(r) { return near(r, reach / 4) })
            if (!hit) return
            if (!taken) taken = Object.assign({}, erasing)
            taken[mark.id] = true
        })
        if (taken) erasing = taken
    }
    function finishErasing() {
        eraserDown = false
        const ids = Object.keys(erasing)
        if (ids.length && researchStore.eraseAnnotations(ids) === 0) erasing = ({})
    }
    function adjustable(mark) {
        return mark.kind === "text" || mark.kind === "image" || mark.kind === "draw" || mark.kind === "area" || (mark.kind === "comment" && !mark.text)
    }
    function beginMarkEdit(mark) {
        if (!mark) return
        // A change still being saved continues from where it was left, not from the stored box.
        const r = markEdit && markEdit.id === mark.id ? markEdit.rect : mark.rectangles[0]
        markEdit = {id: mark.id, kind: mark.kind, rect: Object.assign({}, r), original: Object.assign({}, r)}
    }
    function updateMarkEdit(rect) { if (markEdit) markEdit = Object.assign({}, markEdit, {rect: rect}) }
    // A corner dragged to (fx, fy): the opposite corner stays. Pictures keep their shape; a text box is
    // never shorter than its text at the new width.
    function resizeMarkEdit(right, bottom, fx, fy, paperItem) {
        if (!markEdit) return
        // A text box keeps room for a few characters.
        const o = markEdit.original, minimum = markEdit.kind === "text" ? .04 : .01
        let left = right ? o.x : Math.min(fx, o.x + o.width - minimum), rightEdge = right ? Math.max(fx, o.x + minimum) : o.x + o.width
        let top = bottom ? o.y : Math.min(fy, o.y + o.height - minimum), bottomEdge = bottom ? Math.max(fy, o.y + minimum) : o.y + o.height
        left = Math.max(0, left); top = Math.max(0, top); rightEdge = Math.min(1, rightEdge); bottomEdge = Math.min(1, bottomEdge)
        let width = rightEdge - left, height = bottomEdge - top
        if (markEdit.kind === "image") {
            // Same shape as before, in page points.
            const aspect = (o.height * paperItem.height) / Math.max(1e-6, o.width * paperItem.width)
            height = width * paperItem.width * aspect / paperItem.height
            if (!bottom) top = o.y + o.height - height
            if (top < 0 || top + height > 1) return
        }
        if (markEdit.kind === "text") {
            const mark = selectedMark
            textMeasure.width = width * paperItem.width
            textMeasure.font.pixelSize = Math.max(1, (mark && mark.fontSize ? mark.fontSize : 14) * pageScale)
            textMeasure.text = mark ? mark.body || "" : ""
            const needed = textMeasure.contentHeight / paperItem.height
            if (height < needed) { height = Math.min(needed, 1 - top); if (!bottom) top = Math.max(0, o.y + o.height - height) }
        }
        updateMarkEdit({x: left, y: top, width: width, height: height})
    }
    Text { id: textMeasure; visible: false; wrapMode: Text.Wrap; textFormat: Text.PlainText }
    function commitMarkEdit(paperItem) {
        if (!markEdit) return
        const mark = savedHighlights.find(function(m) { return m.id === root.markEdit.id })
        if (!mark) { markEdit = null; return }
        // Measured against the stored box (a stroke's points are stored for it).
        const r = markEdit.rect, o = mark.rectangles[0]
        if ((Math.abs(r.x - o.x) + Math.abs(r.y - o.y) + Math.abs(r.width - o.width) + Math.abs(r.height - o.height)) < 1e-4) { if (!pendingMarkSave && !researchStore.busy) markEdit = null; return }
        const spec = Object.assign({}, mark, {rectangles: [r], imageSource: ""})
        // A stroke's points move and scale with its box.
        if (mark.kind === "draw")
            spec.drawing = (mark.drawing || []).map(function(p) {
                return {x: Math.max(0, Math.min(1, r.x + (p.x - o.x) / Math.max(1e-6, o.width) * r.width)),
                        y: Math.max(0, Math.min(1, r.y + (p.y - o.y) / Math.max(1e-6, o.height) * r.height))}
            })
        // Still saving the previous change: this one follows as soon as that is done.
        // The paper is kept with it: the tab may show another paper by then.
        if (researchStore.busy) pendingMarkSave = {source: source, page: mark.page, spec: spec}
        else researchStore.saveAnnotation(source, mark.page, spec)
    }
    property var pendingMarkSave: null
    Connections {
        target: researchStore
        function onBusyChanged() {
            if (researchStore.busy || !root.pendingMarkSave) return
            const next = root.pendingMarkSave
            root.pendingMarkSave = null
            researchStore.saveAnnotation(next.source, next.page, next.spec)
        }
    }
    Connections {
        target: researchStore
        function onAnnotationFinished(success, id) { if (!success && root.markEdit) root.markEdit = null }
    }
    function removeSelectedMark() {
        if (!selectedMarkId.length) return false
        const id = selectedMarkId
        selectedMarkId = ""
        researchStore.removeHighlight(id)
        return true
    }
    // --- Back to where you were ----------------------------------------------------------------
    // Following a link, a preview or the outline remembers the spot left; Back (the pill, or Cmd+[ on macOS)
    // returns there and Forward goes again. Scrolling and page turns are not remembered.
    property var backStack: []
    property var forwardStack: []
    function jumpRemembering(page, y, x) {
        if (!ready) return
        backStack = backStack.concat([position()]).slice(-20)
        forwardStack = []
        jump(page, y, x || 0)
    }
    function goBack() {
        if (!backStack.length) return false
        const target = backStack[backStack.length - 1]
        forwardStack = forwardStack.concat([position()]).slice(-20)
        backStack = backStack.slice(0, -1)
        jump(target.page, target.y, target.x)
        return true
    }
    function goForward() {
        if (!forwardStack.length) return false
        const target = forwardStack[forwardStack.length - 1]
        backStack = backStack.concat([position()]).slice(-20)
        forwardStack = forwardStack.slice(0, -1)
        jump(target.page, target.y, target.x)
        return true
    }
    // The spot Back returns to, while the reader is more than half a page away from it.
    readonly property var backTarget: backStack.length ? backStack[backStack.length - 1] : null
    readonly property bool awayFromBack: !!backTarget && Math.abs(lastPosition.page + lastPosition.y - backTarget.page - backTarget.y) > .5
    Rectangle {
        id: backPill
        objectName: "jumpBackPill"
        visible: root.awayFromBack && !root.captureMode
        z: 55
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom; anchors.bottomMargin: 26
        width: backRow.implicitWidth + 8; height: Theme.controlHeight + 4
        radius: height / 2
        color: Theme.raised
        border.color: Theme.border
        Row {
            id: backRow
            anchors.centerIn: parent
            spacing: 2
            ToolButton {
                objectName: "jumpBackButton"
                height: Theme.controlHeight
                icon.name: "back"
                text: qsTr("Back to p. ") + (root.backTarget ? root.backTarget.page + 1 : "")
                ToolTip.visible: hovered; ToolTip.delay: 500; ToolTip.text: qsTr("Back") + (backKeys.length ? " · " + Platform.keys(backKeys) : "")
                readonly property string backKeys: Shortcuts.keys("jumpBack", Shortcuts.parse(researchStore.setting("shortcuts")), Qt.platform.os)
                onClicked: root.goBack()
            }
            IconButton {
                objectName: "jumpBackDismiss"
                anchors.verticalCenter: parent.verticalCenter
                icon.name: "close"; description: qsTr("Forget this spot")
                onClicked: root.backStack = []
            }
        }
    }
    // A cited paper: look it up (its DOI or arXiv page, or a search for the entry), in a web tab.
    function findPaper(entry) {
        const url = Tree.referenceUrl(entry, WebSearch.template(researchStore))
        closeLinkPreview()
        if (url.length) externalLinkRequested(url)
    }
    // Papers without working links (most publisher PDFs): resting the pointer on "[12]", "Fig. 3",
    // "Table II" or "Eq. (4)" finds the target from the text (ReferenceFinder). Nothing runs until the
    // pointer rests on text.
    property var restSpot: null
    property int referenceRequest: -1
    // A working link under the pointer: {page, location} of its destination.
    property var hoveredLink: null
    property bool referenceFallback: false
    // byFinger: a finger's tap or hold, which no tool takes (it only scrolls and asks). It is looked up at once,
    // and what it shows stays until the next tap or reading on (fingerRest): lifting a finger reports the
    // pointer leaving, which is no reason to let it go.
    property bool fingerRest: false
    function restOn(page, point, viewPoint, byFinger) {
        if (fingerRest && !byFinger) return
        if (!ready || captureMode || (tool.length && !byFinger) || selecting || pinching) { referenceRest.stop(); return }
        // The hint stays while the pointer is on its symbol.
        if (symbolHint) {
            const b = symbolHint.box, slack = 1.5
            if (page !== symbolHint.page || point.x < b.x - slack || point.x > b.x + b.width + slack
                    || point.y < b.y - slack || point.y > b.y + b.height + slack) symbolHint = null
        }
        // Moving off the reference that opened the card lets it go (unless the pointer goes into the card).
        if (linkPreview && linkPreview.fromText && Math.abs(viewPoint.x - linkPreview.anchorX) + Math.abs(viewPoint.y - linkPreview.anchorY) > 18) leaveLinkPreview()
        restSpot = {page: page, x: point.x, y: point.y, viewX: viewPoint.x, viewY: viewPoint.y}
        if (byFinger) { fingerRest = true; referenceRest.stop(); resolveReference(restSpot); return }
        referenceRest.restart()
    }
    function leaveRest(byFinger) {
        if (fingerRest && !byFinger) return
        fingerRest = false
        referenceRest.stop()
        restSpot = null
        symbolHint = null
        if (linkPreview && linkPreview.fromText) leaveLinkPreview()
    }
    function resolveReference(spot) {
        referenceFallback = false
        referenceRequest = researchStore.references.resolve(source, spot.page, Qt.point(spot.x, spot.y))
        // A few pixels off a glyph still count, at any zoom.
        if (symbols.length && symbolHints && !symbolHint)
            symbolRequest = researchStore.references.wordAt(source, spot.page, Qt.point(spot.x, spot.y), Math.max(.5, 3 / pageScale))
    }
    // Symbol hints: once the paper's symbols are listed (Document panel › Symbols), resting on one
    // shows what it means. [{symbol (LaTeX), text (as printed), meaning, page (0: background)}]
    property var symbols: []
    property bool symbolHints: researchStore.setting("ai.symbolHints", "1") === "1"
    property int symbolRequest: -1
    // {entry, x, y}: the symbol shown and where the pointer rested.
    property var symbolHint: null
    function loadSymbols() { symbols = ready ? researchStore.ai.notation(source) : []; symbolHint = null }
    Connections {
        target: researchStore.ai
        function onNotationChanged(paper) { if (researchStore.sameSource(paper, root.source)) root.loadSymbols() }
    }
    Connections {
        target: researchStore
        function onSettingsChanged() { root.symbolHints = researchStore.setting("ai.symbolHints", "1") === "1" }
    }
    // The symbol for the word under the pointer, compared in plain forms (𝑥 as x, no spaces): the word as
    // printed, a shorter start of it (ωmi for ωm), or a Greek letter or operator inside it. Plain words never
    // match ("a" and "I" are words).
    function symbolFor(word) {
        const w = (word.plainWord || word.word || "").replace(/[.,;:]+$/, ""), glyph = word.plainGlyph || word.glyph || ""
        if (!w.length || /^(a|A|I)$/.test(w)) return null
        const printed = function(form) { return symbols.find(function(s) { return (s.match || s.text || []).indexOf(form) >= 0 }) || null }
        let found = printed(w)
        for (let n = w.length - 1; !found && n >= 1 && w.length <= 8; --n) {
            const start = w.slice(0, n)
            if (n >= 2 || /[^\x00-\x7F]/.test(start)) found = printed(start)
        }
        if (!found && /[^\x00-\x7F]/.test(glyph)) found = printed(glyph)
        return found
    }
    Connections {
        target: researchStore.references
        function onWordFound(request, word) {
            if (request !== root.symbolRequest || !root.restSpot) return
            const entry = word.word ? root.symbolFor(word) : null
            root.symbolHint = entry ? {entry: entry, page: word.page, box: Qt.rect(word.x, word.y, word.width, word.height),
                                       x: root.restSpot.viewX, y: root.restSpot.viewY} : null
        }
    }
    Timer { id: referenceRest; interval: 350; onTriggered: if (root.restSpot) root.resolveReference(root.restSpot) }
    Connections {
        target: researchStore.references
        function onResolved(request, target) {
            if (request !== root.referenceRequest || !root.restSpot) return
            const spot = root.restSpot
            const fallback = root.referenceFallback
            root.referenceFallback = false
            if (target.page === undefined) {
                // A link whose text is no reference: the entry at its destination, if it is one.
                if (!fallback && root.hoveredLink) {
                    root.referenceFallback = true
                    root.referenceRequest = researchStore.references.entryAt(root.source, root.hoveredLink.page, root.hoveredLink.location)
                } else if (fallback && root.hoveredLink && root.pendingPreview && !root.linkPreview) {
                    // Not a reference at all: the place the link points to.
                    root.linkPreview = root.pendingPreview
                }
                return
            }
            if (fallback) {
                // Keep the link's own destination; add what the entry says (for Find Paper and the outline).
                const shown = root.linkPreview || root.pendingPreview
                if (!shown || !root.hoveredLink) return
                previewHide.stop()
                root.linkPreview = Object.assign({}, shown, {kind: target.kind, label: target.label, text: target.text || "", entries: root.citedEntries(target),
                                                             rect: Qt.rect(target.x, target.y, target.width, target.height), float: target.float || null})
                return
            }
            const half = 8 * root.pageScale
            previewHide.stop()
            root.previewContentY = pages.contentY
            root.linkPreview = {page: target.page, y: target.top, x: spot.viewX, kind: target.kind, top: spot.viewY - half, bottom: spot.viewY + half,
                                rect: Qt.rect(target.x, target.y, target.width, target.height), label: target.label, text: target.text || "", entries: root.citedEntries(target),
                                fromText: true, anchorX: spot.viewX, anchorY: spot.viewY, float: target.float || null}
        }
    }
    Timer { id: previewHide; interval: 250; onTriggered: if (!previewHover.hovered && !root.touchPreview) root.linkPreview = null }
    onLinkPreviewChanged: if (!linkPreview && !pendingPreview) touchPreview = false
    // A comment's card while the pointer is on its marker: the comment as written, Markdown and math drawn; a reading
    // guide's says that the AI wrote it.
    property var markTip: null
    Rectangle {
        id: markTipCard
        objectName: "markTip"
        visible: root.markTip !== null && root.linkPreview === null
        z: 58
        readonly property var mark: root.markTip ? root.markTip.mark : ({})
        width: Math.min(360, Math.max(markTipAi.visible ? markTipAi.implicitWidth : 0, markTipText.contentWidth) + 20)
        height: Math.min(320, markTipColumn.implicitHeight + 14)
        x: root.markTip ? Math.max(8, Math.min(root.width - width - 8, root.markTip.x - width / 2)) : 0
        y: root.markTip ? (root.markTip.y + 6 + height < root.height ? root.markTip.y + 6 : Math.max(8, root.markTip.y - height - 30)) : 0
        clip: true
        radius: Theme.radius
        color: Theme.raised
        border.color: Theme.border
        Column {
            id: markTipColumn
            x: 10; y: 7
            spacing: 3
            Label {
                id: markTipAi
                visible: !!markTipCard.mark.aiOrigin
                text: qsTr("AI comment")
                font.pixelSize: Theme.fontCaption; font.weight: Font.DemiBold; color: Theme.textTertiary
            }
            // As written (line breaks, * and _ kept); with math, drawn as Markdown with its line breaks.
            Text {
                id: markTipText
                objectName: "markTipText"
                readonly property string body: markTipCard.mark.body || ""
                readonly property bool math: /\$[^$\n]+\$|\$\$/.test(body)
                width: 340
                wrapMode: Text.Wrap
                textFormat: math ? Text.RichText : Text.PlainText
                text: !markTipCard.visible ? "" : math ? researchStore.markdownHtml(body.replace(/\n/g, "  \n"), Theme.accent, Theme.text, Theme.fontSmall) : body
                color: Theme.text
                font.pixelSize: Theme.fontSmall
            }
        }
    }
    Rectangle {
        id: symbolTip
        objectName: "symbolHint"
        visible: root.symbolHint !== null && root.linkPreview === null
        z: 58
        readonly property var entry: root.symbolHint ? root.symbolHint.entry : ({})
        width: Math.min(320, symbolText.contentWidth + 16)
        height: symbolText.contentHeight + 10
        x: root.symbolHint ? Math.max(8, Math.min(root.width - width - 8, root.symbolHint.x + 10)) : 0
        y: root.symbolHint ? (root.symbolHint.y + 18 + height < root.height ? root.symbolHint.y + 18 : root.symbolHint.y - height - 10) : 0
        radius: Theme.radius
        color: Theme.raised
        border.color: Theme.border
        Text {
            id: symbolText
            x: 8; y: 5
            width: 304
            wrapMode: Text.Wrap
            textFormat: Text.RichText
            text: symbolTip.visible ? researchStore.markdownHtml("$" + symbolTip.entry.symbol + qsTr("$ \u2014 ") + symbolTip.entry.meaning
                                                                 + (symbolTip.entry.page > 0 ? qsTr(" · *p. ") + symbolTip.entry.page + "*" : qsTr(" · *background*")),
                                                                 Theme.accent, Theme.text, Theme.fontSmall) : ""
            color: Theme.text
            font.pixelSize: Theme.fontSmall
        }
    }
    Rectangle {
        id: previewCard
        objectName: "linkPreview"
        visible: root.linkPreview !== null
        z: 60
        readonly property var spec: root.linkPreview || ({page: 0, y: 0, x: 0, top: 0, bottom: 0})
        // Figures and tables get a taller card, zoomed to their column.
        readonly property bool showsFloat: spec.kind === "figure" || spec.kind === "table"
        // A citation ([5], [3, 5], [12–14], Vaswani et al.): its reference entries as a list instead of the page.
        readonly property bool showsList: !!spec.entries && spec.entries.length > 0
        // A figure or table found with its caption (ReferenceFinder::floatRegion): shown whole, fitted to
        // the card, with no outline; the reader can zoom inside the card and ask AI about it.
        readonly property var area: showsFloat && spec.float ? spec.float : null
        readonly property real fitScale: area ? (width - 16) / Math.max(1, area.width) : 1
        // The reader's zoom inside the card (PreviewContent).
        readonly property real zoom: previewLoader.item ? previewLoader.item.zoom : 1
        function setZoom(next) { if (previewLoader.item) previewLoader.item.setZoom(next) }
        width: Math.min(560, root.width - 32)
        height: showsList ? Math.min(entryList.contentHeight + 12, root.height * .45)
              : area ? Math.min(root.height * .75, Math.max(180, area.height * fitScale + 16 + 40))
              : showsFloat ? Math.min(420, root.height * .62) : Math.min(240, root.height * .45)
        // Below the reference when there is room, otherwise above it.
        x: Math.max(8, Math.min(root.width - width - 8, spec.x - 40))
        y: spec.bottom + height + 12 < root.height ? spec.bottom + 6 : Math.max(8, spec.top - height - 6)
        radius: Theme.radiusLarge
        color: root.invertPages ? Theme.paperInverted : Theme.paper
        // The card is a piece of page: its text is ink for that paper, not the app theme's text colour.
        readonly property color ink: root.invertPages ? Theme.paperInkInverted : Theme.paperInk
        // The page view stays this far inside the edge, so its square corners stay within the rounded outline.
        readonly property int inset: 4
        clip: true
        // Created only while shown, so references cost nothing until hovered.
        Loader {
            id: previewLoader
            active: previewCard.visible && !previewCard.showsList
            anchors.fill: parent
            anchors.margins: previewCard.inset
            anchors.bottomMargin: previewCard.showsFloat ? 40 : previewCard.inset
            sourceComponent: PreviewContent {
                objectName: "linkPreviewFlick"
                document: pdfDocument
                spec: previewCard.spec
                inverted: root.invertPages
                inset: previewCard.inset
                onGoRequested: function(page, top) { root.goToEntry({page: page, top: top}) }
            }
        }
        ListView {
            id: entryList
            objectName: "linkPreviewList"
            visible: previewCard.showsList
            anchors.fill: parent; anchors.margins: 6
            clip: true
            spacing: 2
            model: previewCard.showsList ? previewCard.spec.entries : []
            ScrollBar.vertical: ScrollBar {}
            delegate: Rectangle {
                id: entryRow
                required property var modelData
                required property int index
                objectName: "linkPreviewEntry-" + index
                width: ListView.view.width
                height: entryText.implicitHeight + 12
                radius: Theme.radiusSmall
                color: entryHover.hovered ? Theme.mix(previewCard.color, previewCard.ink, .08)
                     : modelData.current ? Theme.mix(previewCard.color, previewCard.ink, .14) : "transparent"
                HoverHandler { id: entryHover }
                // Click: go to that entry.
                TapHandler {
                    // Closing the card removes this row, so go there first.
                    onTapped: root.goToEntry(entryRow.modelData)
                }
                Label {
                    id: entryText
                    x: 8; y: 6
                    width: parent.width - 16 - findEntry.width
                    text: "<b>" + entryRow.modelData.label + qsTr("</b> ") + entryRow.modelData.text.replace(/^\s*(\[\d+\]|\d{1,3}\.)\s*/, "").replace(/&/g, "&amp;").replace(/</g, "&lt;")
                    textFormat: Text.StyledText
                    wrapMode: Text.Wrap; maximumLineCount: 3; elide: Text.ElideRight
                    font.pixelSize: Theme.fontSmall; color: previewCard.ink
                }
                IconButton {
                    id: findEntry
                    tint: previewCard.ink
                    objectName: "findPaperEntry-" + entryRow.index
                    anchors.right: parent.right; anchors.rightMargin: 4; anchors.verticalCenter: parent.verticalCenter
                    icon.name: "search"
                    description: qsTr("Find paper")
                    onClicked: root.findPaper(entryRow.modelData.text)
                }
            }
        }
        Rectangle {
            visible: !previewCard.showsList
            anchors.bottom: parent.bottom; anchors.right: parent.right; anchors.margins: 6
            width: goLabel.implicitWidth + 12; height: goLabel.implicitHeight + 6
            radius: Theme.radiusSmall
            color: Theme.raised; border.color: Theme.separator
            Label { id: goLabel; anchors.centerIn: parent; text: (previewCard.spec.label ? previewCard.spec.label + " · " : "") + qsTr("p. ") + (previewCard.spec.page + 1) + qsTr(" · click to go"); font.pixelSize: Theme.fontCaption; color: Theme.textSecondary }
        }
        // Figures and tables: zoom out and in by small steps, and ask AI about the figure with its caption.
        // Figures, tables and equations: Ask AI attaches them (with the caption, named) to the conversation.
        Row {
            objectName: "linkPreviewZoom"
            visible: previewCard.showsFloat || previewCard.spec.kind === "equation"
            anchors.bottom: parent.bottom; anchors.left: parent.left; anchors.margins: 6
            spacing: 2
            IconButton {
                objectName: "linkPreviewZoomOut"; icon.name: "zoomOut"; description: qsTr("Zoom out")
                visible: previewCard.showsFloat
                tint: previewCard.ink; onClicked: previewCard.setZoom(previewCard.zoom / 1.1)
            }
            Label {
                anchors.verticalCenter: parent.verticalCenter
                visible: previewCard.showsFloat
                width: 40; horizontalAlignment: Text.AlignHCenter
                text: Math.round(previewCard.zoom * 100) + "%"
                font.pixelSize: Theme.fontCaption; color: previewCard.ink
            }
            IconButton {
                objectName: "linkPreviewZoomIn"; icon.name: "zoomIn"; description: qsTr("Zoom in")
                visible: previewCard.showsFloat
                tint: previewCard.ink; onClicked: previewCard.setZoom(previewCard.zoom * 1.1)
            }
            IconButton {
                objectName: "linkPreviewPin"; icon.name: "pin"; description: qsTr("Pin over the pages")
                tint: previewCard.ink
                onClicked: { const s = previewCard.spec; root.closeLinkPreview(); root.pin(s) }
            }
            Button {
                objectName: "linkPreviewAskAi"
                visible: !!previewCard.spec.float
                anchors.verticalCenter: parent.verticalCenter
                text: qsTr("Ask AI"); icon.name: "ai"
                onClicked: {
                    const s = previewCard.spec, a = s.float, size = pdfDocument.pagePointSize(s.page)
                    root.closeLinkPreview()
                    root.figureAiRequested(s.page, Qt.rect(a.x / size.width, a.y / size.height, a.width / size.width, a.height / size.height),
                                           a.label || s.label || "")
                }
            }
        }
        // A cited paper: look it up (its DOI or arXiv page, or a search for the entry), in a web tab.
        Button {
            objectName: "findPaperButton"
            visible: !previewCard.showsList && (previewCard.spec.kind === "citation" || previewCard.spec.kind === "author") && !!previewCard.spec.text
            anchors.bottom: parent.bottom; anchors.left: parent.left; anchors.margins: 6
            text: qsTr("Find Paper")
            icon.name: "search"
            onClicked: root.findPaper(previewCard.spec.text)
        }
        HoverHandler { id: previewHover; onHoveredChanged: if (!hovered) previewHide.restart() }
        // The outline, over the page view (which would cover a border drawn under it).
        Rectangle {
            objectName: "linkPreviewOutline"
            anchors.fill: parent
            radius: previewCard.radius
            color: "transparent"
            border.color: Theme.border
        }
    }
    Repeater {
        model: root.pinnedCards
        delegate: PinnedCard {
            id: pinned
            required property var modelData
            required property int index
            objectName: "pinnedCard-" + index
            z: 55
            spec: modelData
            document: pdfDocument
            inverted: root.invertPages
            areaWidth: root.width; areaHeight: root.height
            onHoveredChanged: root.pinsHovered += hovered ? 1 : -1
            Component.onDestruction: if (hovered) root.pinsHovered -= 1
            Component.onCompleted: {
                const place = root.pinPlaces[modelData.id]
                const size = place ? Qt.size(place.width, place.height) : root.pinSize(modelData)
                resize(size.width, size.height)
                // New cards line up from the upper right, each a little lower and to the left.
                x = place ? place.x : root.width - width - 16 - index * 24
                y = place ? place.y : 16 + index * 24
                keepInside()
                root.pinPlaces[modelData.id] = {x: x, y: y, width: width, height: height}
            }
            onMoved: root.pinPlaces[modelData.id] = {x: x, y: y, width: width, height: height}
            onResized: {
                root.pinPlaces[modelData.id] = {x: x, y: y, width: width, height: height}
                researchStore.setSetting("reader.pinSize." + modelData.kind, Math.round(width) + "x" + Math.round(height))
            }
            onCloseRequested: root.unpin(modelData.id)
            onGoRequested: function(page, top) { root.goToEntry({page: page, top: top}) }
        }
    }
    // Mouse side buttons turn pages, like ← / →.
    // A handler, not a MouseArea, so text and link cursors underneath are unaffected.
    TapHandler {
        acceptedDevices: PointerDevice.Mouse
        acceptedButtons: Qt.BackButton | Qt.ForwardButton
        onTapped: function(point, button) { if (button === Qt.BackButton) root.previousPage(); else if (button === Qt.ForwardButton) root.nextPage() }
    }
}
