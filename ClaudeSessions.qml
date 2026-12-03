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

  // Interaction mode. "mru" is the Windows-style alt-tab switcher (Super + .):
  // most-recently-focused order, selection starts on the previous conversation,
  // each further Super + . steps the selection, releasing Super switches. In it,
  // pendingInitial holds "next"/"prev" until the first list arrives (the initial
  // index needs rows.length), pendingSteps accumulates taps that arrive before
  // then, and pendingRelease records a Super release seen before the list loaded
  // (a quick tap). "search" is the sticky type-to-filter overlay (Super + Alt+.).
  property string mode: "mru"
  property string pendingInitial: ""
  property int pendingSteps: 0
  property bool pendingRelease: false

  // De-dupes a single physical Super + . between the two paths that can serve
  // it: the Hyprland bind (delivered over IPC as "next"/"prev") and the overlay's
  // own key handler (should the key reach the layer). One press must move once.
  property double lastStepMs: 0
  property string lastStepSrc: ""

  // Raw script output text, kept so a refresh with identical output does not
  // rebuild the list; the busy state changes only when the script's output does.
  property string lastListJson: ""
  property var allRows: []
  property var rows: []

  // False from open() and close() until the first fresh list has been filtered
  // into root.rows (applyFilter sets it true). The list and the empty-state text
  // both gate on it, so the previous open's rows never flash before the fresh
  // order has been computed and frozen.
  property bool listReady: false

  // The row order, pinned while the modal is open so busy conversations do not
  // leapfrog each other every tick. An array of ids: empty means "not yet
  // frozen" (the next list computes and stores it). Cleared on open and close,
  // and recomputed once when switching into search mode. See orderedBase and
  // Model.applyOrder.
  property var order: []

  // The full non-archived set (every age), fetched once per open from the
  // script's --all mode the first time a search is typed. Until it arrives a
  // search falls back to allRows (the recent 24h set). Rows here carry no live
  // busy/ctx (busy from the per-turn flag only, ctx null): those checks only
  // matter for recent rows, so old rows skip them to keep typing responsive.
  property var allTitlesRows: []
  property string lastAllJson: ""
  property bool allTitlesFetched: false

  // Parsed ~/.cache/claude-usage/api.json, or null when missing/unparseable.
  property var apiData: null
  readonly property var bars: Model.buildBars(root.apiData, root.nowMs)

  // Daily "Today" bars. dailyStored is the parsed state file we own
  // (~/.cache/claude-sessions/daily-usage.json, or null when missing/corrupt);
  // dailyBaselines maps each weekly kind to its baseline percent for today. Both
  // are refreshed by syncDaily() from the current usage and the stored state.
  property var dailyStored: null
  property var dailyBaselines: ({})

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

  // The shell delivers every summon/toggle payload here, whether the overlay is
  // closed or already open. payloadJson is {"cmd": "next"|"prev"|"search"|
  // "release"} (empty / unparseable is treated as "next"). While already open
  // the payload is an in-session command (advance / retreat / switch / cancel),
  // so it must NOT reset the overlay; a fresh open initialises the chosen mode.
  function open(payloadJson) {
    var cmd = ""
    try {
      var p = JSON.parse(String(payloadJson || ""))
      if (p && typeof p === "object" && p.cmd !== undefined) cmd = String(p.cmd)
    } catch (e) {}

    if (root.opened) {
      root.handleCommand(cmd)
      return
    }

    // A "release" that lands after the switcher has already closed (e.g. the
    // Super-release watcher firing once more) must not reopen it.
    if (cmd === "release") return

    // Drop any activation that never ran, so a stale one cannot fire on this
    // open's later close.
    root.pendingActivation = null
    activationFallback.stop()
    root.filterText = ""
    root.nowMs = Date.now()
    root.lastListJson = ""
    root.lastAllJson = ""
    root.allTitlesRows = []
    root.allTitlesFetched = false
    root.pendingSteps = 0
    root.pendingRelease = false
    root.lastStepMs = 0
    root.lastStepSrc = ""
    root.order = []
    root.listReady = false

    if (cmd === "search") {
      root.mode = "search"
      root.pendingInitial = ""
      root.selectedIndex = 0
    } else {
      // "next" (default) or "prev": the alt-tab switcher. The initial selection
      // waits for the first list, since it depends on how many rows there are.
      root.mode = "mru"
      root.pendingInitial = (cmd === "prev") ? "prev" : "next"
      root.selectedIndex = 0
    }

    root.opened = true
    // Load the daily state first so the first usage parse sees the stored
    // baselines instead of taking itself for a first run.
    dailyFile.reload()
    usageFile.reload()
    root.refresh()
    // Keyboard focus is grabbed when the overlay actually maps (see the
    // Connections on panel.shown below), not here: the overlay stays unmapped
    // until the first list is ready, so there is no layer to focus yet.
  }

  // A payload that arrived while the overlay is already open.
  function handleCommand(cmd) {
    if (root.mode === "mru") {
      if (cmd === "prev") {
        root.stepMru(-1, "ipc")
      } else if (cmd === "release") {
        // A quick tap can release Super before the first list has loaded; defer
        // the switch until the selection is known (see applyFilter).
        if (root.pendingInitial !== "" || root.rows.length === 0) root.pendingRelease = true
        else root.activate(root.selectedIndex)
      } else if (cmd === "search") {
        root.enterSearchMode()
      } else {
        // "next" or an empty / unknown command.
        root.stepMru(1, "ipc")
      }
    } else {
      // Search is sticky: next/prev nudge the selection, release is ignored.
      if (cmd === "prev") root.move("up")
      else if (cmd === "next") root.move("down")
    }
  }

  // Advance (dir +1) or retreat (dir -1) the alt-tab selection, wrapping at the
  // ends. src is "ipc" (the Hyprland bind) or "key" (the overlay's key handler);
  // a second source firing for the same press within a short window is dropped.
  function stepMru(dir, src) {
    if (root.pendingInitial !== "") { root.pendingSteps += dir; return }
    if (root.rows.length === 0) return
    var t = Date.now()
    if (src !== root.lastStepSrc && (t - root.lastStepMs) < 90) { root.lastStepMs = t; return }
    root.lastStepMs = t
    root.lastStepSrc = src
    root.selectedIndex = Model.wrapIndex(root.selectedIndex + dir, root.rows.length)
    list.positionViewAtIndex(root.selectedIndex, ListView.Contain)
  }

  // Turn an open alt-tab switcher into the sticky search overlay.
  function enterSearchMode() {
    root.mode = "search"
    root.pendingInitial = ""
    root.pendingSteps = 0
    root.pendingRelease = false
    root.filterText = ""
    // Recompute the order once for the new (search) mode, then freeze again.
    root.order = []
    root.rows = Model.filterRows(root.orderedBase(), root.filterText)
    root.selectedIndex = 0
  }

  function close() {
    root.opened = false
    // Drop the frozen order so the next open computes it fresh.
    root.order = []
    // Clear stale rows so a reopen never renders the previous open's list, and
    // hold the list hidden until the next open's first fresh list lands.
    root.rows = []
    root.allRows = []
    root.listReady = false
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

  // The base list a filter runs against, ordered for the current mode and then
  // pinned to the frozen order so the list does not reshuffle every tick. The
  // alt-tab (mru) mode's natural order is most-recently-focused; search keeps
  // the recent / all-ages set's own newest-first order (see Model.baseRows). On
  // the first list after opening (root.order empty) the natural order is adopted
  // and frozen; later refreshes arrange the fresh rows by root.order, drop ids
  // that vanished, and append genuinely new conversations at the end.
  function orderedBase() {
    var base = Model.baseRows(root.allRows, root.allTitlesRows, root.filterText)
    var natural = root.mode === "mru" ? Model.sortByFocus(base) : base
    var res = Model.applyOrder(natural, root.order)
    root.order = res.order
    return res.rows
  }

  // Re-filter after a refresh, keeping the same conversation selected if it is
  // still present. In alt-tab mode the first list to arrive also fixes the
  // initial selection (previous conversation, plus any taps that beat the list),
  // and runs a release that a quick tap recorded before the list had loaded.
  function applyFilter() {
    var prevId = root.selectedId()
    root.rows = Model.filterRows(root.orderedBase(), root.filterText)
    if (root.mode === "mru" && root.pendingInitial !== "") {
      if (root.rows.length > 0) {
        root.selectedIndex = Model.wrapIndex(
          Model.initialMruIndex(root.pendingInitial, root.rows.length) + root.pendingSteps,
          root.rows.length)
        root.pendingInitial = ""
        root.pendingSteps = 0
        list.positionViewAtIndex(root.selectedIndex, ListView.Contain)
        if (root.pendingRelease) {
          // A quick tap: activate the chosen row straight from this first list.
          // activate() has already closed everything, so skip the listReady flip
          // below - the overlay must not map (and flash) for a tap.
          root.pendingRelease = false
          root.activate(root.selectedIndex)
          return
        }
      } else {
        root.selectedIndex = 0
      }
    } else {
      root.selectByIdOr(prevId, root.selectedIndex)
    }
    // The fresh list has been ordered, frozen and filtered into root.rows; the
    // list and empty-state text may now show.
    root.listReady = true
  }

  function setFilter(text) {
    root.filterText = text
    if (text) root.ensureAllTitles()
    root.rows = Model.filterRows(root.orderedBase(), root.filterText)
    root.selectedIndex = 0
  }

  // Fetch the full non-archived list (all ages) once per open, lazily, the first
  // time a search is typed. The --all run is cheap (no busy/ctx work), and it is
  // launched in the background so typing never blocks on it; until it returns,
  // baseRows filters the recent set so the first keystrokes still match.
  function ensureAllTitles() {
    if (root.allTitlesFetched || allProc.running) return
    root.allTitlesFetched = true
    allProc.running = true
  }

  function applyAllList(txt) {
    var s = String(txt || "")
    if (s === root.lastAllJson) return
    root.lastAllJson = s
    var parsed = []
    try {
      var p = JSON.parse(s)
      if (Array.isArray(p)) parsed = p
    } catch (e) {}
    root.allTitlesRows = Model.decorate(parsed)
    // Now that the full list is in, re-filter if a search is still active.
    if (root.filterText) root.applyFilter()
  }

  function parseUsage(txt) {
    try {
      var d = JSON.parse(String(txt || ""))
      root.apiData = (d && typeof d === "object" && !Array.isArray(d)) ? d : null
    } catch (e) {
      root.apiData = null
    }
    root.syncDaily()
  }

  function parseDaily(txt) {
    try {
      var d = JSON.parse(String(txt || ""))
      root.dailyStored = (d && typeof d === "object" && !Array.isArray(d)) ? d : null
    } catch (e) {
      root.dailyStored = null
    }
    root.syncDaily()
  }

  // Recompute today's baselines from the current usage and the stored state,
  // then persist the state file only when a baseline, day, week or weekly
  // percent actually moved. Safe to call on open, on a usage change and on each
  // tick; a steady tick with unchanged usage writes nothing.
  function syncDaily() {
    if (!root.apiData || !root.apiData.raw || !Array.isArray(root.apiData.raw.limits)) return
    var res = Model.updateDaily(root.dailyStored, root.apiData.raw.limits, root.nowMs)
    root.dailyBaselines = res.baselines
    if (res.changed) {
      root.dailyStored = res.state
      dailyFile.setText(JSON.stringify(res.state))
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
    // An activation is already committed (e.g. both the Super-release poll and
    // the QML release fired); do not queue a second.
    if (root.pendingActivation) return
    var row = root.rows[index]
    if (!row || !Model.validId(row.id)) return
    // When the overlay is actually shown it holds exclusive keyboard focus, so
    // defer the launch until the layer has unmapped (closelayer) and nothing
    // races the focus hand-off. But a quick tap can activate before the first
    // list ever mapped the overlay (listReady still false): there is then no
    // focus to hand off and no closelayer will come, so run the switch at once
    // instead of waiting out the 500 ms fallback. listReady is read before
    // close() clears it.
    var wasShown = root.listReady
    root.pendingActivation = row.id
    root.close()
    if (wasShown) activationFallback.restart()
    else root.runPendingActivation()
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
      // Catches a local-day rollover while the modal stays open; writes nothing
      // unless something actually changed.
      root.syncDaily()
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

  // Cheap all-ages list for title search, fetched once per open via ensureAllTitles.
  Process {
    id: allProc
    running: false
    command: [root.scriptPath, "--all"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyAllList(text)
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

  // The daily-baseline state we own. Not watched (we are the only writer): it is
  // reloaded on open and rewritten by syncDaily when a baseline moves. A missing
  // or corrupt file parses to null, which updateDaily treats as a first run, so
  // it can never break the modal.
  FileView {
    id: dailyFile
    path: Quickshell.env("HOME") + "/.cache/claude-sessions/daily-usage.json"
    blockLoading: true
    watchChanges: false
    atomicWrites: true
    printErrors: false
    onLoaded: root.parseDaily(text())
    onLoadFailed: { root.dailyStored = null; root.syncDaily() }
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

  // Grab keyboard focus the moment the overlay maps. Mapping is now gated on
  // the first list (panel.shown), so this cannot run in open() - there is no
  // layer to focus until listReady flips. A separate Connections (not an
  // onShownChanged on the instance) so it adds to, rather than replaces, the
  // base OverlayWindow's own onShownChanged (which sets targetScreen).
  Connections {
    target: panel
    function onShownChanged() {
      if (panel.shown) Qt.callLater(function() { keyCatcher.forceActiveFocus() })
    }
  }

  OverlayWindow {
    id: panel
    // Keep root.opened as the logical "switcher is active" state (timers,
    // commands, pendingSteps/pendingRelease all run off it), but only map the
    // overlay once the first fresh list has landed (listReady), so the card
    // never appears empty and then fills - it appears complete.
    shown: root.opened && root.listReady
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
            // Cancel: in search clear the text first, otherwise close with no
            // switch. In alt-tab mode Escape always cancels.
            if (root.mode === "search" && root.filterText) root.setFilter("")
            else root.close()
            event.accepted = true
            return
          }

          if (root.mode === "mru") {
            // The Hyprland bind normally consumes "." / Shift+"." before they
            // reach the overlay (keybinds run before the key is forwarded to the
            // focused surface), so these are a fallback; stepMru de-dupes them
            // against the IPC path. Up/Down also step; Enter switches now.
            if (event.key === Qt.Key_Period) root.stepMru(1, "key")
            else if (event.key === Qt.Key_Greater) root.stepMru(-1, "key")
            else if (event.key === Qt.Key_Down) root.stepMru(1, "key")
            else if (event.key === Qt.Key_Up) root.stepMru(-1, "key")
            else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) root.activate(root.selectedIndex)
            else { return }  // ignore everything else (including stray typing)
            event.accepted = true
            return
          }

          // Search mode.
          if (Util.editsFilter(event, root.filterText)) {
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

        // Fallback for the alt-tab switch-on-release: if Qt delivers the Super
        // release to the layer, switch to the selected conversation. The primary
        // path is the Hyprland is_key_down poll (bindings.lua), which sends a
        // "release" payload; activate() is idempotent (guarded by
        // pendingActivation), so whichever fires first wins and the other is a
        // no-op. Only in alt-tab mode; search stays open on release.
        Keys.onReleased: function(event) {
          if (root.mode === "mru"
              && (event.key === Qt.Key_Super_L || event.key === Qt.Key_Super_R || event.key === Qt.Key_Meta)) {
            root.handleCommand("release")
            event.accepted = true
          }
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
            visible: root.listReady && root.rows.length === 0
            text: root.filterText ? "No conversations match your search" : "No Claude conversations in the last 24 hours"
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
            visible: root.listReady && root.rows.length > 0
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
              // Today's usage against one day's safe share, from this kind's
              // baseline for today (or empty until the state has loaded).
              readonly property var today: Model.todayBar(root.dailyBaselines[barItem.modelData.kind], barItem.modelData.pct)
              readonly property color todayFill: barItem.today.urgent ? root.urgent : root.accent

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

              // Today label row (smaller): the fixed safe-share note on the
              // left, the percent of today's share used on the right. The right
              // value can exceed 100% and turns red with the bar when over.
              Item {
                width: parent.width
                implicitHeight: Math.max(todayLabel.implicitHeight, todayValue.implicitHeight)

                PlainText {
                  id: todayLabel
                  text: barItem.today.label
                  color: root.foreground
                  opacity: 0.72
                  font.pixelSize: Style.font.caption
                  anchors.left: parent.left
                  anchors.right: todayValue.left
                  anchors.rightMargin: Style.spacing.sm
                  anchors.verticalCenter: parent.verticalCenter
                }

                PlainText {
                  id: todayValue
                  text: barItem.today.valueText
                  color: barItem.todayFill
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              // Today bar: fill clamped to 0..1, the same orange accent while
              // within the day's share and red once over it.
              UsageBar {
                width: parent.width
                fraction: barItem.today.fill
                fillColor: barItem.todayFill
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
