import QtQuick
import QtTest
import Owelk.Ui
import OwelkStyle

Item {
    width: 10; height: 10
    Icon { id: probe }
    TestCase {
        name: "Icons"
        property int found: 0
        when: windowShown
        // Every visible icon button says what it does on hover, and every icon name exists.
        function check(item, problems) {
            if (!item || !item.visible) return
            if (item.description !== undefined && item.icon !== undefined && item.swatch !== undefined) {
                ++found
                // A comment's marker shows a card instead of a tip, and only names itself for screen readers.
                if (!item.description.length && !item.Accessible.name.length) problems.push("no description: " + (item.objectName || item.icon.name))
                probe.name = item.icon.name
                // A glyph from the font, or one drawn (Icon.drawn).
                if (!probe.text.length && !probe.path.length) problems.push("unknown icon: " + item.icon.name)
            }
            for (let i = 0; i < item.children.length; ++i) check(item.children[i], problems)
        }
        function test_iconButtonsDescribeThemselves() {
            const c = Qt.createComponent("../qml/Main.qml")
            verify(c.status === Component.Ready, c.errorString())
            const win = c.createObject(null, {width: 1280, height: 800})
            tryCompare(win, "initialized", true, 10000)
            verify(Theme.iconFont.length > 0, "the icon font is loaded")
            const problems = []
            check(win.contentItem.parent, problems)
            win.documents.openDocument(fixtureSource)
            tryVerify(function() { return win.currentReader && win.currentReader.pdfReady }, 10000)
            // The Document panel, then the AI panel in its place (one panel per dock).
            win.documentSide = "left"; win.togglePanel("document")
            wait(300)
            check(win.contentItem.parent, problems)
            win.aiSide = "left"; win.setPanelShown("ai", true); win.closeOthers("ai")
            wait(300)
            check(win.contentItem.parent, problems)
            compare(problems.join("; "), "")
            verify(found > 15, "checked " + found + " icon buttons")
            win.close(); win.destroy()
        }
    }
}
