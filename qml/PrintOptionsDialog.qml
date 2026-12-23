import Owelk.Ui
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// Which annotations go on paper, asked before the system's print dialog. The choice is remembered.
Dialog {
    id: root
    objectName: "printOptionsDialog"
    parent: Overlay.overlay
    anchors.centerIn: parent
    width: Math.min(320, parent ? parent.width - 32 : 320)
    title: qsTr("Print")
    modal: true
    // The kinds printing draws; regions are only marked on screen.
    readonly property var kinds: [
        {kind: "highlight", name: qsTr("Highlights")}, {kind: "draw", name: qsTr("Pen")},
        {kind: "comment", name: qsTr("Comments")}, {kind: "text", name: qsTr("Text")}, {kind: "image", name: qsTr("Pictures")}]
    property var shown: [] // The kinds this paper has.
    property var without: [] // The kinds left out, also those this paper does not have.
    readonly property int leftOut: shown.filter(function(k) { return without.indexOf(k.kind) >= 0 }).length
    property bool confirmed: false
    signal printRequested(var without)
    // Asks only when the paper has something to choose; otherwise it prints at once.
    function begin(marks) {
        without = researchStore.setting("print.without").split(",").filter(function(k) { return k.length > 0 })
        shown = kinds.filter(function(k) {
            // A highlight's note prints as a comment marker.
            return marks.some(function(m) { return m.kind === k.kind || (k.kind === "comment" && m.kind === "highlight" && !!m.body) })
        })
        confirmed = false
        if (shown.length) open()
        else printRequested([])
    }
    function include(names, on) {
        without = without.filter(function(k) { return names.indexOf(k) < 0 }).concat(on ? [] : names)
    }
    onAccepted: {
        researchStore.setSetting("print.without", without.join(","))
        confirmed = true
        if (!visible) proceed() // Closed without a fade.
    }
    // After this dialog is gone: the macOS print panel holds everything up while it is open.
    onClosed: proceed()
    function proceed() { if (confirmed) { confirmed = false; Qt.callLater(printRequested, without) } }
    ColumnLayout {
        width: parent.width
        spacing: 2
        CheckBox {
            objectName: "printAnnotations"
            text: qsTr("Annotations")
            checkState: root.leftOut === 0 ? Qt.Checked : root.leftOut === root.shown.length ? Qt.Unchecked : Qt.PartiallyChecked
            // The click only asks; the state always follows the choices below.
            nextCheckState: function() { return checkState }
            onClicked: root.include(root.shown.map(function(k) { return k.kind }), root.leftOut > 0)
        }
        Repeater {
            model: root.shown
            CheckBox {
                required property var modelData
                objectName: "print-" + modelData.kind
                Layout.leftMargin: 20
                text: modelData.name
                checkState: root.without.indexOf(modelData.kind) < 0 ? Qt.Checked : Qt.Unchecked
                nextCheckState: function() { return checkState }
                onClicked: root.include([modelData.kind], root.without.indexOf(modelData.kind) >= 0)
            }
        }
        Label {
            Layout.fillWidth: true
            Layout.topMargin: 6
            visible: root.shown.some(function(k) { return k.kind === "comment" })
            wrapMode: Text.Wrap
            font.pixelSize: Theme.fontSmall
            color: Theme.textTertiary
            text: qsTr("Comments print as markers, without their text.")
        }
    }
    footer: DialogButtonBox {
        Button { text: qsTr("Cancel"); DialogButtonBox.buttonRole: DialogButtonBox.RejectRole }
        Button { objectName: "printContinue"; text: qsTr("Continue…"); DialogButtonBox.buttonRole: DialogButtonBox.AcceptRole }
    }
    Shortcut { sequences: ["Return", "Enter"]; enabled: root.opened; onActivated: root.accept() }
}
