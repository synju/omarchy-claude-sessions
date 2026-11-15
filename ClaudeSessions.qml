import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "ClaudeSessionsModel.js" as Model

Item {
  id: root

  property bool opened: false
  property string filterText: ""
  property int selectedIndex: 0
  property double nowMs: Date.now()

  // Raw script output text, kept so a refresh with identical output does not
  // rebuild the list; the busy state changes only when the script's output does.
  property string lastListJson: ""
  property var allRows: []
  property var rows: []

  // Parsed ~/.cache/claude-usage/api.json, or null when missing/unparseable.
  property var apiData: null
  readonly property var bars: Model.buildBars(root.apiData, root.nowMs)

  // Activation is deferred until the overlay layer has unmapped; see activate().
  property var pendingActivation: null

  readonly property color background: Commons.Color.menu.background
  readonly property color foreground: Commons.Color.menu.text
  readonly property color selectedBackground: Commons.Color.menu.selectedBackground
  readonly property color selectedText: Commons.Color.menu.selectedText
  readonly property color accent: Commons.Color.accent
  readonly property color urgent: Commons.Color.urgent
  readonly property color idleColor: "#3fb950"
  // The busy spinner's track (ring behind the moving arc); its accent is
  // root.accent, the same orange as the context and usage bars.
  readonly property color spinnerTrack: "#3a3a3a"
  readonly property string fontFamily: Style.font.menuFamily

  readonly property int rowHeight: Math.max(Style.space(34), Style.font.body + Style.spacing.rowPaddingX)
  readonly property int dotSize: Math.round(Style.font.body * 1.25)

  // A row with a context bar is taller by the bar plus the gap above it.
  readonly property int barHeight: Math.max(Style.space(4), Style.space(5))
  readonly property int barBlockHeight: Style.space(4) + root.barHeight

  // Total pixel height of every row (rows with a context bar are taller) plus
  // the inter-row spacing, so the card can size itself to the list.
  readonly property int rowsContentHeight: {
    var h = 0
    for (var i = 0; i < root.rows.length; i++) {
      var r = root.rows[i]
      h += root.rowHeight + (Model.ctxFraction(r.ctx_used, r.ctx_size) !== null ? root.barBlockHeight : 0)
    }
    if (root.rows.length > 1) h += (root.rows.length - 1) * Style.space(2)
    return h
  }

  readonly property string scriptPath: Quickshell.env("HOME") + "/.config/omarchy/plugins/claude-sessions/claude-sessions-list"

  function open(payloadJson) {
    // Drop any activation that never ran, so a stale one cannot fire on this
    // open's later close.
    root.pendingActivation = null
    activationFallback.stop()
    root.filterText = ""
    root.nowMs = Date.now()
    root.lastListJson = ""
    root.selectedIndex = 0
    root.opened = true
    usageFile.reload()
    root.refresh()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function close() {
    root.opened = false
  }

  function refresh() {
    if (listProc.running) return
    listProc.running = true
  }

  function applyList(txt) {
    var s = String(txt || "")
    if (s === root.lastListJson) return
    root.lastListJson = s
    var parsed = []
    try {
      var p = JSON.parse(s)
      if (Array.isArray(p)) parsed = p
    } catch (e) {}
    root.allRows = Model.decorate(parsed)
    root.applyFilter()
  }

  function selectedId() {
    var r = root.rows[root.selectedIndex]
    return r ? r.id : ""
  }

  function selectByIdOr(id, fallbackIndex) {
    var idx = -1
    if (id) {
      for (var i = 0; i < root.rows.length; i++) {
        if (root.rows[i].id === id) { idx = i; break }
      }
    }
    root.selectedIndex = idx >= 0 ? idx : Math.max(0, Math.min(fallbackIndex, root.rows.length - 1))
  }

  // Re-filter after a refresh, keeping the same conversation selected if it is
  // still present.
  function applyFilter() {
    var prevId = root.selectedId()
    root.rows = Model.filterRows(root.allRows, root.filterText)
    root.selectByIdOr(prevId, root.selectedIndex)
  }

  function setFilter(text) {
    root.filterText = text
    root.rows = Model.filterRows(root.allRows, root.filterText)
    root.selectedIndex = 0
  }

  function parseUsage(txt) {
    try {
      var d = JSON.parse(String(txt || ""))
      root.apiData = (d && typeof d === "object" && !Array.isArray(d)) ? d : null
    } catch (e) {
      root.apiData = null
    }
  }

  function move(direction) {
    if (root.rows.length === 0) return
    var step = direction === "up" ? -1 : 1
    var next = root.selectedIndex + step
    if (next < 0 || next >= root.rows.length) return
    root.selectedIndex = next
    list.positionViewAtIndex(next, ListView.Contain)
  }

  function activate(index) {
    var row = root.rows[index]
    if (!row || !Model.validId(row.id)) return
    // The overlay holds exclusive keyboard focus; defer the launch until the
    // layer has unmapped (closelayer) so nothing races the focus hand-off.
    root.pendingActivation = row.id
    root.close()
    activationFallback.restart()
  }

  function runPendingActivation() {
    var id = root.pendingActivation
    if (!id) return
    root.pendingActivation = null
    activationFallback.stop()
    // id was checked at activate() time; re-check before interpolating it.
    if (!Model.validId(id)) return
    Quickshell.execDetached(["claude-desktop", "claude://code/continue?session=" + id])
  }

  // One-second tick while open: advances nowMs (reset countdowns) and asks the
  // helper script for a fresh list, which is what updates the busy dots.
  Timer {
    id: ticker
    interval: 1000
    repeat: true
    running: root.opened
    onTriggered: {
      root.nowMs = Date.now()
      root.refresh()
    }
  }

  Process {
    id: listProc
    running: false
    command: [root.scriptPath]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyList(text)
    }
  }

  FileView {
    id: usageFile
    path: Quickshell.env("HOME") + "/.cache/claude-usage/api.json"
    blockLoading: true
    watchChanges: true
    printErrors: false
    onLoaded: root.parseUsage(text())
    onLoadFailed: root.apiData = null
    onFileChanged: reload()
  }

  // Run the stashed activation once the overlay layer has actually unmapped.
  // closelayer carries the closing layer's namespace in event.data.
  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (root.pendingActivation && event.name === "closelayer" && event.data === "claude-sessions") {
        root.runPendingActivation()
      }
    }
  }

  // Safety net if closelayer never arrives.
  Timer {
    id: activationFallback
    interval: 500
    repeat: false
    onTriggered: root.runPendingActivation()
  }

  component PlainText: Text {
    textFormat: Text.PlainText
    font.family: root.fontFamily
    elide: Text.ElideRight
  }

  // The usage-bar track + fill, shared by the footer limit bars and the per-row
  // context bar so both render identically. fraction is 0..1; the caller sets
  // the fill colour (accent normally, urgent red at/above its threshold).
  component UsageBar: Item {
    id: usageBar
    property real fraction: 0
    property color fillColor: root.accent
    implicitHeight: root.barHeight

    Rectangle {
      id: usageTrack
      anchors.fill: parent
      radius: height / 2
      color: root.selectedBackground
    }

    Rectangle {
      anchors.left: usageTrack.left
      anchors.verticalCenter: usageTrack.verticalCenter
      height: usageTrack.height
      radius: usageTrack.radius
      width: Math.max(height, usageTrack.width * Math.max(0, Math.min(1, usageBar.fraction)))
      color: usageBar.fillColor
    }
  }

  OverlayWindow {
    id: panel
    shown: root.opened
    WlrLayershell.namespace: "claude-sessions"

    Rectangle {
      anchors.fill: parent
      color: Commons.Color.menu.scrim
    }

    MouseArea {
      anchors.fill: parent
      onClicked: root.close()
    }

    BorderSurface {
      id: card
      width: Math.max(Style.space(340), Math.round(panel.width * 0.4))
      height: Math.min(Math.round(panel.height * 0.85),
                       contentColumn.implicitHeight + card.contentTopInset + card.contentBottomInset)
      radius: Style.cornerRadius
      anchors.centerIn: parent
      color: root.background
      borderSpec: Border.surfaceSpec("menu", "border", Commons.Color.menu.border, Math.max(1, Style.space(2)))
      padding: Style.spacing.panelPadding

      MouseArea { anchors.fill: parent; onClicked: {} }

      Item {
        id: keyCatcher
        anchors.fill: parent
        focus: true

        Keys.priority: Keys.BeforeItem
        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Escape) {
            if (root.filterText) root.setFilter("")
            else root.close()
          } else if (Util.editsFilter(event, root.filterText)) {
            root.setFilter(Util.editedFilter(event, root.filterText))
          } else if (event.key === Qt.Key_Up) {
            root.move("up")
          } else if (event.key === Qt.Key_Down) {
            root.move("down")
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            root.activate(root.selectedIndex)
          } else if (event.text && event.text.length === 1 && event.text.charCodeAt(0) >= 32 && event.text.charCodeAt(0) !== 127) {
            root.setFilter(root.filterText + event.text)
          } else {
            return
          }
          event.accepted = true
        }
      }

      Column {
        id: contentColumn
        anchors.fill: parent
        anchors.topMargin: card.contentTopInset
        anchors.rightMargin: card.contentRightInset
        anchors.bottomMargin: card.contentBottomInset
        anchors.leftMargin: card.contentLeftInset
        spacing: Style.spacing.md

        // Header: search prompt / typed text, like window-overview.
        Item {
          id: header
          width: parent.width
          height: Style.space(30)

          PlainText {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: root.filterText || "Search conversations"
            color: root.foreground
            opacity: root.filterText ? 1 : 0.58
            font.pixelSize: Style.font.heading
          }
        }

        // Conversation list, height fitted to content with a cap.
        Item {
          id: body
          width: parent.width
          readonly property int maxBody: Math.round(panel.height * 0.55)
          height: root.rows.length > 0
            ? Math.min(root.rowsContentHeight, maxBody)
            : root.rowHeight * 2

          PlainText {
            anchors.centerIn: parent
            visible: root.rows.length === 0
            text: "No Claude conversations in the last 24 hours"
            color: root.foreground
            opacity: 0.58
            font.pixelSize: Style.font.body
            width: parent.width - Style.spacing.rowPaddingX * 2
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
          }

          ListView {
            id: list
            anchors.fill: parent
            visible: root.rows.length > 0
            clip: true
            spacing: Style.space(2)
            model: root.opened ? root.rows : []
            boundsBehavior: Flickable.StopAtBounds

            delegate: Rectangle {
              id: convRow
              required property var modelData
              required property int index
              readonly property bool selected: index === root.selectedIndex
              // Busy is decided by the helper script (turn / agent / fg-agent /
              // cmd) and refreshed every second; the delegate reads it directly.
              readonly property bool busy: convRow.modelData.busy === true
              // Context-window fraction (0..1) or null when there is no data; a
              // null means no bar is drawn and the row keeps its single-line height.
              readonly property var ctxFraction: Model.ctxFraction(convRow.modelData.ctx_used, convRow.modelData.ctx_size)
              readonly property bool hasCtx: convRow.ctxFraction !== null
              width: list.width
              height: root.rowHeight + (convRow.hasCtx ? root.barBlockHeight : 0)
              radius: Style.cornerRadius
              color: selected ? root.selectedBackground : "transparent"

              // Status indicator, same diameter whether idle or busy, kept
              // vertically centred in the row. Idle: a solid green dot. Busy:
              // spinner #3 (ring on track) in the accent colour.
              Item {
                id: dot
                anchors.left: parent.left
                anchors.leftMargin: Style.spacing.rowPaddingX
                anchors.verticalCenter: parent.verticalCenter
                width: root.dotSize
                height: root.dotSize

                Rectangle {
                  anchors.fill: parent
                  radius: width / 2
                  color: root.idleColor
                  visible: !convRow.busy
                }

                // Spinner #3: a full ring in the track colour with the top
                // quarter in the accent, rotating one turn per ~0.8 s. Painted
                // once; the rotation is a cheap transform. The animator only
                // runs while the spinner is visible (i.e. the row is busy).
                Item {
                  id: spinner
                  anchors.fill: parent
                  visible: convRow.busy
                  readonly property color accentColor: root.accent
                  readonly property color trackColor: root.spinnerTrack
                  readonly property real lineWidth: Math.max(2, Math.round(root.dotSize * 0.15))

                  Canvas {
                    id: ring
                    anchors.fill: parent
                    onPaint: {
                      var ctx = getContext("2d")
                      ctx.reset()
                      ctx.lineWidth = spinner.lineWidth
                      var r = (width - spinner.lineWidth) / 2
                      if (r <= 0) return
                      ctx.strokeStyle = spinner.trackColor
                      ctx.beginPath(); ctx.arc(width / 2, height / 2, r, 0, 2 * Math.PI); ctx.stroke()
                      ctx.strokeStyle = spinner.accentColor
                      ctx.beginPath(); ctx.arc(width / 2, height / 2, r, -Math.PI * 0.75, -Math.PI * 0.25); ctx.stroke()
                    }
                    onVisibleChanged: if (visible) requestPaint()
                    Connections {
                      target: spinner
                      function onAccentColorChanged() { ring.requestPaint() }
                      function onTrackColorChanged() { ring.requestPaint() }
                    }
                    RotationAnimator on rotation {
                      from: 0; to: 360
                      duration: 800
                      loops: Animation.Infinite
                      running: spinner.visible
                    }
                  }
                }
              }

              Column {
                id: rowText
                anchors.left: dot.right
                anchors.leftMargin: Style.spacing.rowPaddingX
                anchors.right: parent.right
                anchors.rightMargin: Style.spacing.rowPaddingX
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(4)

                PlainText {
                  width: parent.width
                  text: convRow.modelData.title
                  color: convRow.selected ? root.selectedText : root.foreground
                  font.pixelSize: Style.font.body
                }

                UsageBar {
                  width: parent.width
                  visible: convRow.hasCtx
                  fraction: convRow.hasCtx ? convRow.ctxFraction : 0
                  fillColor: Model.ctxUrgent(convRow.ctxFraction) ? root.urgent : root.accent
                }
              }

              MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                onClicked: root.selectedIndex = convRow.index
                onDoubleClicked: root.activate(convRow.index)
              }
            }
          }
        }

        // Footer: usage bars. Hidden when api.json is missing/unparseable.
        Column {
          id: footer
          width: parent.width
          spacing: Style.spacing.md
          visible: root.bars.length > 0

          Rectangle {
            width: parent.width
            height: Math.max(1, Style.space(1))
            color: root.foreground
            opacity: 0.18
          }

          Repeater {
            model: footer.visible ? root.bars : []

            delegate: Column {
              id: barItem
              required property var modelData
              width: footer.width
              spacing: Style.space(4)
              readonly property color fillColor: barItem.modelData.urgent ? root.urgent : root.accent

              Item {
                width: parent.width
                implicitHeight: Math.max(barLabel.implicitHeight, barValue.implicitHeight)

                PlainText {
                  id: barLabel
                  text: barItem.modelData.label
                  color: root.foreground
                  font.pixelSize: Style.font.body
                  anchors.left: parent.left
                  anchors.right: barValue.left
                  anchors.rightMargin: Style.spacing.sm
                  anchors.verticalCenter: parent.verticalCenter
                }

                PlainText {
                  id: barValue
                  text: Math.round(barItem.modelData.pct) + "%"
                  color: barItem.fillColor
                  font.pixelSize: Style.font.body
                  font.bold: true
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              UsageBar {
                width: parent.width
                fraction: Math.max(0, Math.min(100, barItem.modelData.pct)) / 100
                fillColor: barItem.fillColor
              }

              PlainText {
                width: parent.width
                text: barItem.modelData.resetText
                color: root.foreground
                opacity: 0.58
                font.pixelSize: Style.font.caption
              }
            }
          }
        }
      }
    }
  }
}
