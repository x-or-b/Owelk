import QtQuick
import QtTest
import "../qml" as App

// The question before the print dialog: which annotations go on paper.
Item {
    id: scene
    width: 800; height: 600
    App.PrintOptionsDialog { id: dialog }
    SignalSpy { id: requested; target: dialog; signalName: "printRequested" }
    TestCase {
        name: "PrintOptions"
        when: windowShown
        readonly property var marks: [{kind: "highlight", body: "note"}, {kind: "text", body: "words"}, {kind: "area", body: ""}]
        function box(name) { return findChild(dialog.contentItem, name) }
        function init() { researchStore.setSetting("print.without", ""); requested.clear() }
        function cleanup() { dialog.close(); researchStore.setSetting("print.without", "") }
        function test_choosesAndRemembers() {
            dialog.begin(marks)
            tryCompare(dialog, "opened", true)
            compare(dialog.shown.map(function(k) { return k.kind }), ["highlight", "comment", "text"])
            const all = box("printAnnotations"), text = box("print-text")
            tryVerify(function() { return text.y > all.y + all.height }) // Laid out.
            compare(all.checkState, Qt.Checked)
            mouseClick(text)
            compare(text.checkState, Qt.Unchecked)
            compare(all.checkState, Qt.PartiallyChecked)
            // From a partial choice the first click brings all back, the next leaves all out.
            mouseClick(all)
            compare(all.checkState, Qt.Checked)
            compare(text.checkState, Qt.Checked)
            mouseClick(all)
            compare(all.checkState, Qt.Unchecked)
            compare(text.checkState, Qt.Unchecked)
            mouseClick(box("print-highlight"))
            dialog.accept()
            tryCompare(requested, "count", 1)
            compare(requested.signalArguments[0][0].slice().sort(), ["comment", "text"])
            tryCompare(dialog, "visible", false)
            dialog.begin(marks)
            tryCompare(dialog, "opened", true)
            tryVerify(function() { return box("print-text").y > box("printAnnotations").height })
            compare(box("print-text").checkState, Qt.Unchecked)
            compare(box("print-highlight").checkState, Qt.Checked)
            // Cancelling prints nothing and keeps the earlier choice.
            mouseClick(box("print-text"))
            compare(box("print-text").checkState, Qt.Checked)
            dialog.reject()
            tryCompare(dialog, "visible", false)
            compare(requested.count, 1)
            compare(researchStore.setting("print.without").split(",").sort(), ["comment", "text"])
        }
        function test_nothingToChooseGoesOn() {
            dialog.begin([{kind: "area", body: ""}])
            compare(requested.count, 1)
            compare(dialog.visible, false)
        }
    }
}
