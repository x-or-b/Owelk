import QtQuick
import QtQuick.Shapes
import Owelk.Ui
import "Icons.js" as Icons

// One glyph from the icon font: same stroke everywhere, colored by the theme. Undo is the font's turning arrow and
// redo the same arrow mirrored; the eraser and the zoom magnifiers (Lucide's zoom-in and zoom-out: − and + alone
// look like a window's minimize and maximize), not in the font, are drawn in Lucide's 24-unit box and 2-unit stroke.
Text {
    id: root
    property string name
    property int size: Theme.iconSize
    readonly property var drawn: ({
        erase: "M21 21H8a2 2 0 0 1-1.42-.587l-3.994-3.999a2 2 0 0 1 0-2.828l10-10a2 2 0 0 1 2.829 0l5.999 6a2 2 0 0 1 0 2.828L12.834 21M5.082 11.09l8.828 8.828",
        zoomIn: "M3 11a8 8 0 1 0 16 0a8 8 0 1 0-16 0M21 21l-4.35-4.35M11 8v6M8 11h6",
        zoomOut: "M3 11a8 8 0 1 0 16 0a8 8 0 1 0-16 0M21 21l-4.35-4.35M8 11h6"
    })
    // The inside of a closed glyph (the star), under its outline; transparent leaves it open.
    property color fill: "transparent"
    readonly property var insides: ({
        star: "M11.525 2.295a.53.53 0 0 1 .95 0l2.31 4.679a2.123 2.123 0 0 0 1.595 1.16l5.166.756a.53.53 0 0 1 .294.904l-3.736 3.638a2.123 2.123 0 0 0-.611 1.878l.882 5.14a.53.53 0 0 1-.771.56l-4.618-2.428a2.122 2.122 0 0 0-1.973 0L6.396 21.01a.53.53 0 0 1-.77-.56l.881-5.139a2.122 2.122 0 0 0-.611-1.879L2.16 9.795a.53.53 0 0 1 .294-.906l5.165-.755a2.122 2.122 0 0 0 1.597-1.16z"
    })
    readonly property string path: drawn[name] || ""
    text: path.length ? "" : Icons.glyph(name === "undo" || name === "redo" ? "restore" : name)
    font.family: Theme.iconFont
    font.pixelSize: size
    color: Theme.icon
    horizontalAlignment: Text.AlignHCenter
    verticalAlignment: Text.AlignVCenter
    Accessible.ignored: true
    transform: Scale { origin.x: root.width / 2; xScale: root.name === "redo" ? -1 : 1 }
    Loader {
        z: -1
        anchors.centerIn: parent
        width: root.size; height: root.size
        active: root.fill.a > 0 && !!root.insides[root.name]
        sourceComponent: Shape {
            preferredRendererType: Shape.CurveRenderer
            ShapePath {
                strokeColor: "transparent"
                fillColor: root.fill
                scale: Qt.size(root.size / 24, root.size / 24)
                PathSvg { path: root.insides[root.name] || "M0 0" }
            }
        }
    }
    Shape {
        visible: root.path.length > 0
        anchors.centerIn: parent
        width: root.size; height: root.size
        preferredRendererType: Shape.CurveRenderer
        ShapePath {
            strokeColor: root.color
            strokeWidth: root.size / 12
            fillColor: "transparent"
            capStyle: ShapePath.RoundCap
            joinStyle: ShapePath.RoundJoin
            scale: Qt.size(root.size / 24, root.size / 24)
            PathSvg { path: root.path || "M0 0" }
        }
    }
}
