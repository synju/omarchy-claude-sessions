import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "ClaudeSessionsModel.js" as Model

// Always-visible top bar on every screen, one tab per recent Claude conversation
// (busy spinner or idle dot, title, context bar). Click switches the Claude app;
// drag reorders; new conversations appear first. Hidden while a window on that
// screen's workspace is fullscreen (not when only maximized).
Item {
  id: root

  property var rows: []
  property var order: []
  property string lastJson: ""
  // Bar background: 0 solid, 1 see-through, 2 invisible.
  property int bgMode: 0
  // Set on click so the highlight moves at once, before the app's files catch up.
  property string clickedId: ""
  // A drag is in progress on some screen: hold list refreshes so the Repeater
  // does not rebuild the tab under the pointer, and apply the latest once it ends.
  property bool dragging: false
  property string pendingJson: ""

  // Pinned conversation ids (mirror of pinned.json; this service is the writer).
  // Pinned tabs never drop out after 24 h (the helper script keeps them) and
  // show a pin glyph. Validated to the local_ shape on load.
  property var pinnedList: []
  // Hidden conversations (top bar only): id -> epoch ms when hidden. A hidden
  // conversation is not shown until it becomes active again (busy, or its
  // lastActivityAt passes the hidden-at time); see applyHidden. This service is
  // the sole writer of topbar-hidden.json.
  property var hiddenMap: ({})

  // Right-click context menu state. One shared menu overlay (see TabContextMenu
  // below) is driven from here; the right-clicked tab records its on-screen
  // position so the menu can anchor under it on the correct screen.
  property bool menuOpen: false
  property var menuRow: null
  property real menuX: 0
  property real menuY: 0
  property real menuTabWidth: 0
  property var menuScreen: null

  function isPinned(id) {
    return root.pinnedList.indexOf(String(id || "")) !== -1
  }

  // Tab fills follow the bar background: solid in mode 0, semi-transparent
  // (half alpha) in modes 1 and 2. Tabs never go invisible, so their content
  // and borders stay readable even when the bar itself is invisible (mode 2).
  // Applied to fill colours only (never item opacity) so dot, text, pin,
  // context-bar fill and the current/chosen borders keep full opacity.
  function fade(c) {
    var f = root.bgMode === 0 ? 1.0 : 0.5
    return Qt.rgba(c.r, c.g, c.b, c.a * f)
  }

  readonly property string scriptPath: Quickshell.env("HOME") + "/.config/omarchy/plugins/claude-sessions/claude-sessions-list"
  readonly property color accent: Commons.Color.accent
  readonly property color urgent: Commons.Color.urgent
  readonly property color idleColor: "#3fb950"
  readonly property color spinnerTrack: "#3a3a3a"
  readonly property int barHeight: Style.space(38)
  readonly property int tabWidth: Style.space(190)

  // The id the Claude app's primary pane points at, mirrored from its config
  // (see paneStore below). The last good value is kept on any read/parse error.
  property string pointerId: ""

  // The conversation the Claude app shows now. Prefer a just-clicked id, then
  // the app's own primary-pane pointer when it matches a visible row; fall back
  // to the most recently focused row only when neither is available.
  readonly property string currentId: {
    if (clickedId) return clickedId
    if (pointerId) {
      for (var i = 0; i < rows.length; i++) {
        if (rows[i].id === pointerId) return pointerId
      }
    }
    var best = "", bestT = -1
    for (var j = 0; j < rows.length; j++) {
      var t = Number(rows[j].lfa || 0)
      if (t > bestT) { bestT = t; best = rows[j].id }
    }
    return best
  }

  // Saved order: new ids go first, known ids keep their place, gone ids drop.
  function arrange(list) {
    var byId = {}
    for (var i = 0; i < list.length; i++) byId[list[i].id] = list[i]
    var known = {}
    for (var j = 0; j < root.order.length; j++) known[root.order[j]] = true
    var fresh = list.filter(function(r) { return !known[r.id] }).map(function(r) { return r.id })
    var kept = root.order.filter(function(id) { return byId[id] })
    // Pinned tabs sit first, in their own dragged order; new conversations go
    // first among the unpinned ones, just right of the pins.
    var pins = kept.concat(fresh).filter(function(id) { return root.isPinned(id) })
    var rest = fresh.concat(kept).filter(function(id) { return !root.isPinned(id) })
    var next = pins.concat(rest)
    if (JSON.stringify(next) !== JSON.stringify(root.order)) {
      root.order = next
      orderFile.setText(JSON.stringify(next) + "\n")
    }
    return next.map(function(id) { return byId[id] })
  }

  // Reorder by id, not by raw index: root.rows is the shown (non-hidden) subset
  // while root.order lists every id (hidden ones included), so a drag between
  // two visible tabs moves the dragged id relative to its visible neighbour in
  // the full order, leaving any hidden ids where they are.
  function move(fromIndex, toIndex) {
    if (fromIndex === toIndex || fromIndex < 0 || toIndex < 0) return
    var fromRow = root.rows[fromIndex]
    var toRow = root.rows[toIndex]
    if (!fromRow || !toRow) return
    var next = root.order.slice()
    var fi = next.indexOf(fromRow.id)
    if (fi < 0) return
    next.splice(fi, 1)
    var ti = next.indexOf(toRow.id)
    if (ti < 0) return
    next.splice(fromIndex < toIndex ? ti + 1 : ti, 0, fromRow.id)
    root.order = next
    orderFile.setText(JSON.stringify(next) + "\n")
    root.computeRows()
  }

  // Finish a drag reorder: persist the new order and rebuild (move), then release
  // the refresh hold and fold in any list held during the drag (endDrag). Both
  // steps run here, in root's scope, so the tab delegate whose onReleased calls
  // this is referenced only once. move()'s computeRows() reassigns root.rows,
  // which makes the Repeater destroy that very delegate mid-handler; a second
  // `root.` statement back in onReleased would then resolve `root` through the
  // dead delegate and throw "ReferenceError: root is not defined", skipping
  // endDrag() and leaving root.dragging stuck true (every later list is held in
  // pendingJson and the bar freezes). Calling both from one root method avoids
  // that: once control is inside here, root resolves regardless of the delegate.
  function finishMove(fromIndex, toIndex) {
    root.move(fromIndex, toIndex)
    root.endDrag()
  }

  // Index of a row id in the current (ordered) rows, or -1.
  function indexOfId(id) {
    for (var i = 0; i < root.rows.length; i++) if (root.rows[i].id === id) return i
    return -1
  }

  // Parse a list payload and rebuild the tabs from it. Split out of the lister
  // so a drag can hold the payload and apply it only once the drag ends.
  function applyList(txt) {
    if (!txt || txt === root.lastJson) return
    var parsed
    try { parsed = JSON.parse(txt) } catch (e) { return }
    if (!Array.isArray(parsed)) return
    root.lastJson = txt
    root.computeRows()
  }

  // Rebuild root.rows from the last list payload: decorate, apply the saved drag
  // order, then drop hidden (and inactive) conversations. The visible result is
  // what the Repeater, paging and highlights all run on.
  function computeRows() {
    var parsed
    try { parsed = JSON.parse(root.lastJson || "[]") } catch (e) { return }
    if (!Array.isArray(parsed)) return
    var ordered = root.arrange(Model.decorate(parsed))
    root.rows = root.applyHidden(ordered)
  }

  // Filter the ordered rows down to the shown set, and prune the hidden map:
  // a hidden conversation returns (its entry removed) the moment it is active
  // again - busy, or its lastActivityAt is past the time it was hidden. Rows for
  // ids hidden and still inactive are dropped; every other row is kept. An id
  // hidden but absent from this list stays hidden (it may reappear later).
  function applyHidden(rows) {
    var map = root.hiddenMap || {}
    var hasHidden = false
    for (var k0 in map) { hasHidden = true; break }
    if (!hasHidden) return rows
    var out = []
    var nextMap = {}
    for (var k in map) nextMap[k] = map[k]
    var changed = false
    for (var i = 0; i < rows.length; i++) {
      var r = rows[i]
      if (map.hasOwnProperty(r.id)) {
        var at = Number(map[r.id])
        var active = (r.busy === true) || (Number(r.la) > at)
        if (active) {
          delete nextMap[r.id]
          changed = true
          out.push(r)
        }
        // else: still hidden - drop it from the shown rows.
      } else {
        out.push(r)
      }
    }
    if (changed) {
      root.hiddenMap = nextMap
      hiddenFile.setText(JSON.stringify(nextMap) + "\n")
    }
    return out
  }

  // Hide a conversation from the top bar (only). Records the time so it returns
  // once active again. If it is busy right now, applyHidden brings it straight
  // back - approved behaviour. The Super + . switcher ignores hidden state.
  function hideTab(id) {
    if (!id) return
    var m = {}
    for (var k in root.hiddenMap) m[k] = root.hiddenMap[k]
    m[id] = Date.now()
    root.hiddenMap = m
    hiddenFile.setText(JSON.stringify(m) + "\n")
    root.computeRows()
  }

  // Toggle a conversation's pinned state and persist pinned.json (a JSON array).
  // The local list updates at once for instant feedback; the helper script picks
  // the file up on its next run to keep pinned conversations past the 24 h window.
  function togglePin(id) {
    if (!/^local_[A-Za-z0-9-]+$/.test(String(id))) return
    var next = []
    var had = false
    for (var i = 0; i < root.pinnedList.length; i++) {
      if (root.pinnedList[i] === id) had = true
      else next.push(root.pinnedList[i])
    }
    if (!had) next.push(id)
    root.pinnedList = next
    pinnedFile.setText(JSON.stringify(next) + "\n")
    root.refreshNow()
  }

  // ------------------------------------------------- right-click context menu
  // Open the shared menu under a right-clicked tab. The tab's bottom-left is
  // mapped to its window's scene coords; the bar window is anchored at the
  // screen's top-left, so those coords transfer directly to the menu overlay on
  // the same screen. The row data is copied so the menu survives a list refresh.
  function openTabMenu(tab, data, scr) {
    if (!data) return
    var p = tab.mapToItem(null, 0, tab.height)
    root.menuX = p.x
    root.menuY = p.y
    root.menuTabWidth = tab.width
    root.menuRow = { id: String(data.id || ""), title: String(data.title || "") }
    root.menuScreen = scr
    root.menuOpen = true
  }

  function closeTabMenu() {
    root.menuOpen = false
    root.menuRow = null
  }

  // Run a menu entry, then close. Keyed by action so more entries can be added
  // to menuItems later without touching the menu UI.
  function tabMenuAction(key) {
    var id = root.menuRow ? root.menuRow.id : ""
    root.closeTabMenu()
    if (!id) return
    if (key === "hide") root.hideTab(id)
    else if (key === "pin") root.togglePin(id)
  }

  // The entries shown for the current menuRow. Add more {key, label} objects
  // here (and a branch in tabMenuAction) to extend the menu.
  readonly property var menuItems: {
    if (!root.menuRow) return []
    var p = root.isPinned(root.menuRow.id)
    return [
      { key: "hide", label: "Hide" },
      { key: "pin", label: p ? "Unpin" : "Pin" }
    ]
  }

  function parsePinned(txt) {
    try {
      var a = JSON.parse(String(txt || ""))
      if (!Array.isArray(a)) return
      var out = []
      for (var i = 0; i < a.length; i++) {
        var s = String(a[i])
        if (/^local_[A-Za-z0-9-]+$/.test(s) && out.indexOf(s) === -1) out.push(s)
      }
      root.pinnedList = out
    } catch (e) {}
  }

  function parseHidden(txt) {
    var out = {}
    try {
      var o = JSON.parse(String(txt || ""))
      if (o && typeof o === "object" && !Array.isArray(o)) {
        for (var id in o) {
          var at = Number(o[id])
          if (/^local_[A-Za-z0-9-]+$/.test(id) && isFinite(at)) out[id] = at
        }
      }
    } catch (e) {}
    root.hiddenMap = out
    // A load that arrives after the first list must re-filter at once (a later
    // identical list would not, since applyList dedupes on unchanged output).
    root.computeRows()
  }

  // End of a drag (anywhere): drop the hold and fold in any list that arrived
  // while it was held.
  function endDrag() {
    root.dragging = false
    if (root.pendingJson) {
      var txt = root.pendingJson
      root.pendingJson = ""
      root.applyList(txt)
    }
  }

  function activate(id) {
    if (!/^local_[A-Za-z0-9-]+$/.test(String(id))) return
    root.clickedId = id
    Quickshell.execDetached(["claude-desktop", "claude://code/continue?session=" + id])
    quickRefresh.count = 0
    quickRefresh.restart()
  }

  function refreshNow() {
    if (lister.running) root.refreshQueued = true
    else lister.running = true
  }

  property bool refreshQueued: false

  // After a click, refresh the list quickly a few times so the tabs catch the
  // switch. The click override (clickedId) is cleared by the pane pointer, not
  // on a timer, so it is never snapped back before the app actually switches.
  Timer {
    id: quickRefresh
    property int count: 0
    interval: 300
    repeat: true
    onTriggered: {
      root.refreshNow()
      count += 1
      if (count >= 10) stop()
    }
  }

  FileView {
    id: orderFile
    path: Quickshell.env("HOME") + "/.cache/claude-sessions/topbar-order.json"
    blockLoading: true
    atomicWrites: true
    onLoaded: {
      try { var o = JSON.parse(text()); if (Array.isArray(o)) root.order = o } catch (e) {}
    }
  }

  // Pinned ids (JSON array). This service is the only writer, so it is not
  // watched; it loads once and updates in memory on every toggle. A missing or
  // corrupt file parses to no pins.
  FileView {
    id: pinnedFile
    path: Quickshell.env("HOME") + "/.cache/claude-sessions/pinned.json"
    blockLoading: true
    atomicWrites: true
    printErrors: false
    onLoaded: root.parsePinned(text())
    onLoadFailed: root.pinnedList = []
  }

  // Hidden conversations ({id: hiddenAtMs}). Top bar only; the switcher never
  // reads it. Single writer (this service), so not watched; a missing or corrupt
  // file means nothing hidden.
  FileView {
    id: hiddenFile
    path: Quickshell.env("HOME") + "/.cache/claude-sessions/topbar-hidden.json"
    blockLoading: true
    atomicWrites: true
    printErrors: false
    onLoaded: root.parseHidden(text())
    onLoadFailed: { root.hiddenMap = ({}); root.computeRows() }
  }

  // Read the Claude app's primary-pane pointer from its config. The value lives
  // under preferences.epitaxyPrefs["desktop-frame.paneStore.v1"], which may be a
  // JSON object or a JSON string; .state.lastPrimaryCodeSession.id is the id.
  // This file is a debounced mirror and can lag an in-app switch. Keep the last
  // good value on any error, and clear a matching click override once it lands.
  function updatePointer() {
    try {
      var cfg = JSON.parse(paneStore.text())
      var ps = cfg.preferences.epitaxyPrefs["desktop-frame.paneStore.v1"]
      if (typeof ps === "string") ps = JSON.parse(ps)
      var id = ps.state.lastPrimaryCodeSession.id
      if (!/^local_[A-Za-z0-9-]+$/.test(String(id))) return
      root.pointerId = id
      if (root.clickedId && id === root.clickedId) { root.clickedId = ""; quickRefresh.stop() }
    } catch (e) {}
  }

  // The config file is read-only here: never setText it.
  FileView {
    id: paneStore
    path: Quickshell.env("HOME") + "/.config/Claude/claude_desktop_config.json"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.updatePointer()
  }

  Process {
    id: lister
    command: [root.scriptPath]
    onExited: if (root.refreshQueued) { root.refreshQueued = false; lister.running = true }
    stdout: StdioCollector {
      onStreamFinished: {
        var txt = String(text || "").trim()
        // Hold refreshes during a drag so the Repeater keeps the dragged tab.
        if (root.dragging) { root.pendingJson = txt; return }
        root.applyList(txt)
      }
    }
  }

  Timer {
    interval: 2000
    repeat: true
    running: true
    triggeredOnStart: true
    onTriggered: root.refreshNow()
  }

  // ------------------------------------------------- daily "Today" writer
  // This always-running service is the single writer of the daily-baseline
  // state (~/.cache/claude-sessions/daily-usage.json). It watches the usage
  // widget's api.json and also ticks on a slow timer so a local-midnight
  // rollover is caught even when no new usage data arrives. The Super + .
  // modal only reads the file. See ClaudeSessionsModel.updateDaily.
  property var usageData: null
  property var dailyStored: null
  // Gate: never compute/write a baseline until the stored state has loaded
  // once (file or its absence), so a usage parse that races ahead of the
  // daily load can never mistake a real day for a first run and reset it.
  property bool dailyLoaded: false

  function maybeUpdateDaily() {
    if (!root.dailyLoaded) return
    if (!root.usageData || !root.usageData.raw || !Array.isArray(root.usageData.raw.limits)) return
    var res = Model.updateDaily(root.dailyStored, root.usageData.raw.limits, Date.now())
    if (res.changed) {
      root.dailyStored = res.state
      dailyFile.setText(JSON.stringify(res.state))
    }
  }

  function parseUsage(txt) {
    try {
      var d = JSON.parse(String(txt || ""))
      root.usageData = (d && typeof d === "object" && !Array.isArray(d)) ? d : null
    } catch (e) {
      root.usageData = null
    }
    root.maybeUpdateDaily()
  }

  function parseDaily(txt) {
    try {
      var d = JSON.parse(String(txt || ""))
      root.dailyStored = (d && typeof d === "object" && !Array.isArray(d)) ? d : null
    } catch (e) {
      root.dailyStored = null
    }
    root.dailyLoaded = true
    root.maybeUpdateDaily()
  }

  // The daily state we own. Loaded once at startup, then rewritten only when a
  // baseline, day, week or percent moves. Not watched: single writer.
  FileView {
    id: dailyFile
    path: Quickshell.env("HOME") + "/.cache/claude-sessions/daily-usage.json"
    blockLoading: true
    watchChanges: false
    atomicWrites: true
    printErrors: false
    onLoaded: root.parseDaily(text())
    onLoadFailed: { root.dailyStored = null; root.dailyLoaded = true; root.maybeUpdateDaily() }
  }

  // The usage widget's cache. Watched: a fresh fetch updates the baseline at
  // once.
  FileView {
    id: usageFile
    path: Quickshell.env("HOME") + "/.cache/claude-usage/api.json"
    blockLoading: true
    watchChanges: true
    printErrors: false
    onLoaded: root.parseUsage(text())
    onLoadFailed: root.usageData = null
    onFileChanged: reload()
  }

  // Slow tick so a local-day rollover is caught even with no new usage data.
  Timer {
    interval: 60000
    repeat: true
    running: true
    triggeredOnStart: false
    onTriggered: root.maybeUpdateDaily()
  }

  // Load the stored daily state first, then the usage, so the baselines are in
  // hand before the first write. The dailyLoaded gate makes the order safe even
  // if a watch-driven reload races this.
  Component.onCompleted: {
    dailyFile.reload()
    usageFile.reload()
    pinnedFile.reload()
    hiddenFile.reload()
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      if (event && String(event.name) === "fullscreen") {
        Hyprland.refreshWorkspaces()
        Hyprland.refreshToplevels()
      }
    }
  }

  Variants {
    model: Quickshell.screens

    delegate: Component {
      PanelWindow {
        id: bar
        required property var modelData
        screen: modelData

        readonly property var monitor: Hyprland.monitorFor(screen)
        readonly property int workspaceId: monitor && monitor.activeWorkspace ? monitor.activeWorkspace.id : -1
        readonly property bool fullscreen: {
          var tl = Hyprland.toplevels.values
          for (var i = 0; i < tl.length; i++) {
            if (!tl[i].workspace || tl[i].workspace.id !== workspaceId) continue
            var ipc = tl[i].lastIpcObject
            if (ipc && ipc.fullscreen >= 2) return true
          }
          return false
        }

        visible: !fullscreen
        WlrLayershell.namespace: "claude-sessions-topbar"
        WlrLayershell.layer: WlrLayer.Top
        WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
        anchors { top: true; left: true; right: true }
        implicitHeight: root.barHeight
        exclusiveZone: root.barHeight
        color: "transparent"

        // Drag-to-reorder state. dragIndex/dropIndex index the visible window
        // (0 .. visibleCount-1); they are mapped back to root.order on drop.
        property int dragIndex: -1
        property int dropIndex: -1
        property real dragX: 0
        // Off for the frame a drop resets the slots, so the other tabs snap to
        // their new places instead of sliding back from where they stepped aside.
        property bool animateShifts: true

        function settleShifts() {
          animateShifts = false
          Qt.callLater(function() { bar.animateShifts = true })
        }

        // ---- paging + wheel-choose state (per screen) ----
        readonly property int tabSpacing: Style.space(6)
        // How many fixed-width tabs fit on this bar (at least one); only this
        // many are shown, as a contiguous window starting at firstVisible.
        readonly property int visibleCount:
          Math.max(1, Math.floor((tabArea.width + tabSpacing) / (root.tabWidth + tabSpacing)))
        property int firstVisible: 0
        readonly property var visibleRows: root.rows.slice(firstVisible, firstVisible + visibleCount)

        // Wheel-choose: an accent outline marks the chosen row while the wheel
        // turns; after a 2s lull we switch to it. chosenIndex indexes root.rows.
        property bool choosing: false
        property int chosenIndex: -1
        // Leftover wheel delta so one notch (120 units) / ~50 touchpad px = one step.
        property real wheelAngle: 0
        property real wheelPixels: 0

        // Keep firstVisible valid and, when not choosing, keep the current
        // conversation on screen; clamp as the row count or screen width change.
        function reconcile() {
          var n = root.rows.length
          var vc = visibleCount
          var maxFirst = Math.max(0, n - vc)
          if (!choosing && !root.dragging) {
            var ci = root.indexOfId(root.currentId)
            if (ci >= 0) {
              if (ci < firstVisible) firstVisible = ci
              else if (ci >= firstVisible + vc) firstVisible = ci - vc + 1
            }
          } else if (choosing && n > 0) {
            chosenIndex = Math.max(0, Math.min(n - 1, chosenIndex))
          }
          firstVisible = Math.max(0, Math.min(maxFirst, firstVisible))
        }
        onVisibleCountChanged: reconcile()
        Component.onCompleted: reconcile()

        Connections {
          target: root
          function onRowsChanged() { bar.reconcile() }
          function onCurrentIdChanged() { bar.reconcile() }
        }

        // One wheel step: dir +1 moves the chosen tab to the next conversation
        // (right), -1 to the previous (left); both wrap at the ends. The window
        // shifts to keep one tab of look-ahead/behind while rows remain that way.
        function chooseStep(dir) {
          var n = root.rows.length
          if (n === 0) return
          var vc = visibleCount
          if (!choosing) {
            choosing = true
            var ci = root.indexOfId(root.currentId)
            chosenIndex = (ci >= 0) ? ci : firstVisible
          }
          if (dir > 0) {
            chosenIndex += 1
            if (chosenIndex >= n) { chosenIndex = 0; firstVisible = 0 }
            else if (chosenIndex === firstVisible + vc - 1 && firstVisible + vc < n) firstVisible += 1
          } else {
            chosenIndex -= 1
            if (chosenIndex < 0) { chosenIndex = n - 1; firstVisible = Math.max(0, n - vc) }
            else if (chosenIndex === firstVisible && firstVisible > 0) firstVisible -= 1
          }
          switchTimer.restart()
        }

        // A click or drag cancels a pending wheel-switch.
        function cancelChoose() {
          switchTimer.stop()
          choosing = false
          chosenIndex = -1
          wheelAngle = 0
          wheelPixels = 0
        }

        // Immediately after each wheel step, switch to the chosen conversation (same
        // path as a click, which also sets the instant current highlight) and
        // clear the chosen state.
        Timer {
          id: switchTimer
          interval: 0
          repeat: false
          onTriggered: {
            var target = (bar.choosing && bar.chosenIndex >= 0 && bar.chosenIndex < root.rows.length)
              ? root.rows[bar.chosenIndex].id : ""
            bar.choosing = false
            bar.chosenIndex = -1
            bar.wheelAngle = 0
            bar.wheelPixels = 0
            if (target) root.activate(target)
            bar.reconcile()
          }
        }

        // Bar background. Double-click an empty spot to cycle it:
        // solid -> see-through -> invisible -> solid (shared by all screens).
        Rectangle {
          anchors.fill: parent
          color: Commons.Color.menu.background
          opacity: root.bgMode === 0 ? 1 : (root.bgMode === 1 ? 0.5 : 0)
          MouseArea {
            anchors.fill: parent
            onDoubleClicked: root.bgMode = (root.bgMode + 1) % 3
          }
        }

        Item {
          id: tabArea
          anchors.fill: parent
          anchors.leftMargin: Style.spacing.sm
          anchors.rightMargin: Style.spacing.sm
          anchors.bottomMargin: Style.space(4)
          clip: true

          Row {
            id: tabs
            height: tabArea.height
            spacing: bar.tabSpacing

            Repeater {
              model: bar.visibleRows

              delegate: Rectangle {
                id: tab
                required property var modelData
                required property int index
                // Absolute index into root.rows / root.order for this visible tab.
                readonly property int absIndex: bar.firstVisible + index
                readonly property bool current: modelData.id === root.currentId
                readonly property bool chosen: bar.choosing && absIndex === bar.chosenIndex
                readonly property var frac: Model.ctxFraction(modelData.ctx_used, modelData.ctx_size)
                // The live local set wins; the script's flag is a fallback for
                // the moment before pinned.json has loaded here.
                readonly property bool pinned: root.isPinned(modelData.id) || modelData.pinned === true
                width: root.tabWidth
                height: tabs.height - Style.space(6)
                y: Style.space(3)
                radius: Style.cornerRadius
                color: root.fade(current ? Commons.Color.menu.selectedBackground : Qt.lighter(Commons.Color.menu.background, 1.25))
                // Current conversation: filled highlight. Wheel-chosen: a thicker
                // accent outline, distinct from the filled current highlight.
                border.width: chosen ? 2 : (current ? 1 : 0)
                border.color: root.accent
                opacity: bar.dragIndex === index ? 0.6 : 1
                z: bar.dragIndex === index ? 2 : 1
                readonly property real step: root.tabWidth + tabs.spacing
                // The dragged tab follows the pointer; tabs between it and the
                // drop slot step aside by one step to open the gap.
                readonly property real targetShift: {
                  if (bar.dragIndex < 0) return 0
                  if (tab.index === bar.dragIndex) return bar.dragX
                  if (bar.dropIndex < 0) return 0
                  if (bar.dragIndex < bar.dropIndex && tab.index > bar.dragIndex && tab.index <= bar.dropIndex) return -step
                  if (bar.dropIndex < bar.dragIndex && tab.index >= bar.dropIndex && tab.index < bar.dragIndex) return step
                  return 0
                }
                property real displayedShift: targetShift
                Behavior on displayedShift {
                  enabled: bar.animateShifts && bar.dragIndex !== tab.index
                  NumberAnimation { duration: 150; easing.type: Easing.OutCubic }
                }
                transform: Translate { x: tab.displayedShift }

                Item {
                  id: dot
                  anchors.left: parent.left
                  anchors.leftMargin: Style.spacing.sm
                  anchors.verticalCenter: parent.verticalCenter
                  width: Style.space(12)
                  height: width

                  Rectangle {
                    anchors.fill: parent
                    radius: width / 2
                    color: root.idleColor
                    visible: !tab.modelData.busy
                  }

                  Canvas {
                    id: ring
                    anchors.fill: parent
                    visible: !!tab.modelData.busy
                    onVisibleChanged: requestPaint()
                    onPaint: {
                      var ctx = getContext("2d")
                      ctx.reset()
                      var lw = Math.max(2, Math.round(width * 0.15))
                      var r = (width - lw) / 2
                      ctx.lineWidth = lw
                      ctx.strokeStyle = root.spinnerTrack
                      ctx.beginPath(); ctx.arc(width / 2, height / 2, r, 0, 2 * Math.PI); ctx.stroke()
                      ctx.strokeStyle = root.accent
                      ctx.beginPath(); ctx.arc(width / 2, height / 2, r, -Math.PI * 0.75, -Math.PI * 0.25); ctx.stroke()
                    }
                    RotationAnimator on rotation {
                      from: 0; to: 360; duration: 800; loops: Animation.Infinite; running: ring.visible
                    }
                  }
                }

                Column {
                  anchors.left: dot.right
                  anchors.leftMargin: Style.spacing.sm
                  anchors.right: parent.right
                  anchors.rightMargin: Style.spacing.sm
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(3)

                  // Title line: the title, then a small pin glyph at the right
                  // when the conversation is pinned. The title width yields to the
                  // glyph so it stays readable (elides) rather than overlapping.
                  Row {
                    width: parent.width
                    spacing: Style.space(4)

                    Text {
                      id: titleText
                      width: parent.width - (pinGlyph.visible ? pinGlyph.implicitWidth + parent.spacing : 0)
                      text: String(tab.modelData.title || "")
                      textFormat: Text.PlainText
                      elide: Text.ElideRight
                      font.family: Style.font.menuFamily
                      font.pixelSize: Style.font.caption
                      color: tab.current ? Commons.Color.menu.selectedText : Commons.Color.menu.text
                    }

                    Text {
                      id: pinGlyph
                      visible: tab.pinned
                      // Nerd Font Material Design "pin" (U+F0403); the menu font
                      // is a Nerd Font (same family the chevron glyph uses).
                      text: "󰐃"
                      textFormat: Text.PlainText
                      font.family: Style.font.menuFamily
                      font.pixelSize: Style.font.caption
                      color: tab.current ? Commons.Color.menu.selectedText : root.accent
                    }
                  }

                  Rectangle {
                    width: parent.width
                    height: Style.space(3)
                    radius: height / 2
                    color: root.fade(Commons.Color.menu.selectedBackground)
                    visible: tab.frac !== null

                    Rectangle {
                      height: parent.height
                      radius: parent.radius
                      width: parent.width * Math.max(0, Math.min(1, tab.frac || 0))
                      color: Model.ctxUrgent(tab.frac) ? root.urgent : root.accent
                    }
                  }
                }

                MouseArea {
                  anchors.fill: parent
                  // The visible tab is inset from the bar's top edge and the next
                  // tab; stretch the hit area over that gap (and half the spacing
                  // either side) so a click at the very top edge still lands here.
                  anchors.topMargin: -tab.y
                  anchors.bottomMargin: -tab.y
                  anchors.leftMargin: -tabs.spacing / 2
                  anchors.rightMargin: -tabs.spacing / 2
                  preventStealing: true
                  // Left switches / drags (as before); right opens the context
                  // menu and must never start a switch or a drag.
                  acceptedButtons: Qt.LeftButton | Qt.RightButton
                  property real pressX: 0
                  property real startDx: 0
                  property bool moved: false
                  readonly property int threshold: 6
                  // Measure pointer travel in the static `tabs` Row, not this
                  // MouseArea: the MouseArea rides the dragged tab's Translate,
                  // so an event x read here shrinks as the tab moves and the
                  // drag under-reports (the tab lagged the pointer).
                  onPressed: function(m) {
                    if (m.button === Qt.RightButton) { moved = false; return }
                    bar.cancelChoose()
                    pressX = mapToItem(tabs, m.x, m.y).x
                    moved = false
                  }
                  onPositionChanged: function(m) {
                    // Only a held left button drags; a right-button move is ignored.
                    if (!(pressedButtons & Qt.LeftButton)) return
                    var dx = mapToItem(tabs, m.x, m.y).x - pressX
                    if (!moved) {
                      if (Math.abs(dx) < threshold) return
                      moved = true
                      startDx = dx
                      bar.dragIndex = tab.index
                      bar.dropIndex = tab.index
                      root.dragging = true
                    }
                    // Track from the engage point (no threshold jump), kept
                    // inside the visible window of tabs.
                    var raw = dx - startDx
                    var minX = -tab.x
                    var maxX = tabArea.width - root.tabWidth - tab.x
                    bar.dragX = Math.max(minX, Math.min(maxX, raw))
                    bar.dropIndex = Math.max(0, Math.min(bar.visibleRows.length - 1, tab.index + Math.round(bar.dragX / tab.step)))
                  }
                  onReleased: function(m) {
                    if (m.button === Qt.RightButton) {
                      root.openTabMenu(tab, tab.modelData, bar.screen)
                      return
                    }
                    if (moved) {
                      var from = bar.firstVisible + tab.index
                      var to = bar.firstVisible + bar.dropIndex
                      bar.settleShifts()
                      bar.dragIndex = -1
                      bar.dropIndex = -1
                      bar.dragX = 0
                      root.finishMove(from, to)
                    } else {
                      root.activate(tab.modelData.id)
                    }
                  }
                  onCanceled: {
                    bar.settleShifts()
                    bar.dragIndex = -1
                    bar.dropIndex = -1
                    bar.dragX = 0
                    root.endDrag()
                  }
                }
              }
            }
          }
        }

        // Wheel receiver: a transparent, click-through overlay in front of the
        // whole bar (last child -> front-most in hit-testing), so it is the first
        // item to receive the wheel. acceptedButtons: Qt.NoButton means it never
        // grabs a button, so click, drag-reorder and the top-edge hit area still
        // fall through to the tab MouseAreas below; only the wheel is consumed
        // here. Each notch (120 angle units) or ~50 px of touchpad scroll is one
        // step, so a touchpad does not fire dozens of steps at once.
        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.NoButton
          onWheel: function(we) {
            // A mouse-wheel notch delivers BOTH angleDelta (0, +/-120) and a
            // small pixelDelta. Prefer the angle so one notch is exactly one
            // step; use pixelDelta only for a pure touchpad scroll (angle zero).
            // Down (negative delta) = next (right); up (positive) = previous (left).
            var delta = 0
            var pixels = false
            if (we.angleDelta.y !== 0 || we.angleDelta.x !== 0) {
              delta = we.angleDelta.y !== 0 ? we.angleDelta.y : we.angleDelta.x
            } else if (we.pixelDelta.y !== 0 || we.pixelDelta.x !== 0) {
              delta = we.pixelDelta.y !== 0 ? we.pixelDelta.y : we.pixelDelta.x
              pixels = true
            }
            if (we.inverted) delta = -delta
            we.accepted = true
            if (delta === 0) return
            var steps = 0
            if (pixels) {
              // Reset on a reversal so the first scroll the other way responds.
              if ((delta > 0) !== (bar.wheelPixels >= 0)) bar.wheelPixels = 0
              bar.wheelPixels += delta
              while (bar.wheelPixels >= 50) { steps -= 1; bar.wheelPixels -= 50 }
              while (bar.wheelPixels <= -50) { steps += 1; bar.wheelPixels += 50 }
            } else {
              if ((delta > 0) !== (bar.wheelAngle >= 0)) bar.wheelAngle = 0
              bar.wheelAngle += delta
              while (bar.wheelAngle >= 120) { steps -= 1; bar.wheelAngle -= 120 }
              while (bar.wheelAngle <= -120) { steps += 1; bar.wheelAngle += 120 }
            }
            if (steps === 0) return
            var dir = steps > 0 ? 1 : -1
            var n = Math.abs(steps)
            for (var i = 0; i < n; i++) bar.chooseStep(dir)
          }
        }
      }
    }
  }

  // One menu entry. Hover highlight matches the bar's menu palette; a click runs
  // the entry and the menu closes. Kept generic so menuItems can grow.
  component TabContextMenuRow: Rectangle {
    id: mrow
    property string label: ""
    signal triggered()
    implicitWidth: mrowText.implicitWidth + Style.spacing.controlPaddingX * 2
    width: parent ? parent.width : implicitWidth
    height: Style.spacing.popupRowHeight
    radius: Style.cornerRadius
    color: mrowMouse.containsMouse ? Commons.Color.menu.selectedBackground : "transparent"

    Text {
      id: mrowText
      anchors.verticalCenter: parent.verticalCenter
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: Style.spacing.controlPaddingX
      anchors.rightMargin: Style.spacing.controlPaddingX
      textFormat: Text.PlainText
      text: mrow.label
      color: mrowMouse.containsMouse ? Commons.Color.menu.selectedText : Commons.Color.menu.text
      font.family: Style.font.menuFamily
      font.pixelSize: Style.font.body
      elide: Text.ElideRight
    }

    MouseArea {
      id: mrowMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: mrow.triggered()
    }
  }

  // Shared right-click context menu for the tabs. A transparent full-screen
  // layer (OverlayWindow) rather than an xdg-popup: a popup on a
  // keyboardFocus:None bar cannot receive the Escape key, so the overlay takes
  // keyboard focus instead, and closes on an outside click, Escape, or a
  // selection. No scrim, so the screen is not dimmed. The menu card is anchored
  // under the right-clicked tab on that tab's screen.
  OverlayWindow {
    id: tabMenu
    shown: root.menuOpen
    WlrLayershell.namespace: "claude-sessions-topbar-menu"

    // OverlayWindow's own onShownChanged sets targetScreen to the focused
    // screen; override it afterwards (via callLater, so it runs last) with the
    // screen of the tab that was right-clicked, then grab focus for Escape.
    Connections {
      target: tabMenu
      function onShownChanged() {
        if (!tabMenu.shown) return
        Qt.callLater(function() {
          if (!tabMenu.shown) return
          if (root.menuScreen) tabMenu.targetScreen = root.menuScreen
          menuKeys.forceActiveFocus()
        })
      }
    }

    // Outside click dismisses.
    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      onPressed: root.closeTabMenu()
    }

    // Keyboard: Escape closes. A plain focused Item, like the switcher's catcher.
    Item {
      id: menuKeys
      anchors.fill: parent
      focus: true
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape) { root.closeTabMenu(); event.accepted = true }
      }
    }

    BorderSurface {
      id: menuCard
      readonly property int edgeMargin: Style.spacing.sm
      readonly property int dropGap: Style.space(4)
      readonly property int contentW: Math.max(Style.space(150), menuCol.implicitWidth)
      padding: Style.spacing.sm
      width: contentW + contentLeftInset + contentRightInset
      height: menuCol.implicitHeight + contentTopInset + contentBottomInset
      x: Math.round(Math.max(edgeMargin,
           Math.min(root.menuX + root.menuTabWidth / 2 - width / 2,
                    tabMenu.width - width - edgeMargin)))
      y: Math.round(root.menuY + dropGap)
      radius: Style.cornerRadius
      color: Commons.Color.menu.background
      borderSpec: Border.surfaceSpec("menu", "border", Commons.Color.menu.border, Math.max(1, Style.space(1)))

      // Swallow clicks on the menu so they never reach the outside dismiss area.
      MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onPressed: function(e) { e.accepted = true }
      }

      Column {
        id: menuCol
        x: menuCard.contentLeftInset
        y: menuCard.contentTopInset
        width: menuCard.contentW

        Repeater {
          model: root.menuItems

          delegate: TabContextMenuRow {
            required property var modelData
            label: modelData.label
            onTriggered: root.tabMenuAction(modelData.key)
          }
        }
      }
    }
  }
}
