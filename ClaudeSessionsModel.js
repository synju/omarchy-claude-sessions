.pragma library

// Pure helpers for the Claude sessions overlay. Everything that can be reasoned
// about without a QML object lives here so it can be unit tested with node:
// the busy rule, title filtering, the usage-bar derivation from api.json, and
// the countdown text formatting.

var DAY_NAMES = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

// A conversation's busy state is decided entirely by the helper script, which
// re-runs every second. The script emits a single busy flag plus its four
// components (turn_busy, agent_busy, fg_agent_busy, cmd_busy) for debugging:
//   turn_busy      its own main turn is mid-stream
//   agent_busy     a background subagent of it is still running
//   fg_agent_busy  a foreground Agent tool_use in the running turn is pending
//   cmd_busy       a long-running command still holds an output file open
// busy = turn_busy || agent_busy || fg_agent_busy || cmd_busy. The old live
// la/te timing rule has been removed as unreliable, so there is nothing left for
// the delegate to recompute: it reads busy straight from the row.

// Normalise the raw array the helper script prints into row objects. The script
// already decides busy, filters to non-archived, within-24h conversations, and
// sorts newest first, so decorate only carries the fields through.
function decorate(list) {
  if (!Array.isArray(list)) return []
  var out = []
  for (var i = 0; i < list.length; i++) {
    var e = list[i]
    if (!e || typeof e !== "object") continue
    // busy and its components come straight from the script; only a strict true
    // counts, so a stray truthy value can never light the spinner.
    out.push({
      id: String(e.id || ""),
      title: String(e.title || ""),
      // lastActivityAt / lastFocusedAt (epoch ms, or null). Carried through for
      // the most-recently-focused (alt-tab) ordering; see sortByFocus.
      la: (e.la === undefined || e.la === null ? null : Number(e.la)),
      lfa: (e.lfa === undefined || e.lfa === null ? null : Number(e.lfa)),
      busy: (e.busy === true),
      turn_busy: (e.turn_busy === true),
      agent_busy: (e.agent_busy === true),
      fg_agent_busy: (e.fg_agent_busy === true),
      cmd_busy: (e.cmd_busy === true),
      // Pinned flag from the helper script (pinned.json). Carried through so the
      // top bar can light a pin icon even before its own pinned.json reader has
      // loaded; the top bar is the writer, so its live set wins once present.
      pinned: (e.pinned === true),
      // Carried straight through from the helper script (int or null); the
      // delegate turns them into a bar via ctxFraction / ctxUrgent.
      ctx_used: (e.ctx_used === undefined ? null : e.ctx_used),
      ctx_size: (e.ctx_size === undefined ? null : e.ctx_size)
    })
  }
  return out
}

// Case-insensitive filter on the title only.
function filterRows(rows, text) {
  var needle = String(text || "").toLowerCase()
  if (!needle) return rows
  return rows.filter(function(row) {
    return String(row.title || "").toLowerCase().indexOf(needle) !== -1
  })
}

// Which decorated list a search should run against. An empty search shows the
// recent (24h) set the default script returns, with its live busy/ctx data. A
// typed search shows the full non-archived set (all ages) from the --all run,
// falling back to the recent set until that list has loaded so the first
// keystrokes still match immediately. Both lists are already newest-first.
function baseRows(recentRows, allRows, text) {
  if (!String(text || "")) return recentRows
  return (Array.isArray(allRows) && allRows.length > 0) ? allRows : recentRows
}

// ------------------------------------------------------ most-recently-focused

// Sort key for the alt-tab (MRU) order: lastFocusedAt when it is a positive
// number, else lastActivityAt. 0 when neither is usable.
function focusKey(r) {
  if (!r) return 0
  var f = Number(r.lfa)
  if (isFinite(f) && f > 0) return f
  var a = Number(r.la)
  return (isFinite(a) && a > 0) ? a : 0
}

// A copy of rows ordered most-recently-focused first (lastFocusedAt desc,
// lastActivityAt as the fallback). The input array is not mutated.
function sortByFocus(rows) {
  if (!Array.isArray(rows)) return []
  return rows.slice().sort(function(a, b) { return focusKey(b) - focusKey(a) })
}

// ---------------------------------------------------------- frozen row order

// Pin the row order while the modal is open so busy conversations, whose
// timestamps change every second, do not leapfrog each other. rows is the fresh
// list already in its natural order for the mode (sortByFocus for alt-tab, the
// script's newest-first order for search); orderIds is the stored order of ids
// (empty / not an array means "not yet frozen"). Returns { rows, order }:
//   - not yet frozen: adopt the natural order verbatim and freeze it.
//   - already frozen: arrange the fresh rows by the stored order, dropping ids
//     that have vanished, then append genuinely new conversations at the end in
//     their natural (incoming) order, adding them to the returned order.
// Row objects themselves are the fresh ones, so busy / ctx / title stay live;
// only their position is pinned. The inputs are not mutated.
function applyOrder(rows, orderIds) {
  if (!Array.isArray(rows)) rows = []
  if (!Array.isArray(orderIds) || orderIds.length === 0) {
    var order0 = []
    for (var i = 0; i < rows.length; i++) order0.push(rows[i].id)
    return { rows: rows.slice(), order: order0 }
  }
  var byId = {}
  for (var j = 0; j < rows.length; j++) byId[rows[j].id] = rows[j]
  var outRows = []
  var outOrder = []
  var seen = {}
  // Existing conversations, kept in the frozen order; ids that vanished drop out.
  for (var k = 0; k < orderIds.length; k++) {
    var id = orderIds[k]
    if (byId.hasOwnProperty(id) && !seen.hasOwnProperty(id)) {
      outRows.push(byId[id])
      outOrder.push(id)
      seen[id] = true
    }
  }
  // Genuinely new conversations, appended at the end in natural order.
  for (var m = 0; m < rows.length; m++) {
    var r = rows[m]
    if (!seen.hasOwnProperty(r.id)) {
      outRows.push(r)
      outOrder.push(r.id)
      seen[r.id] = true
    }
  }
  return { rows: outRows, order: outOrder }
}

// Wrap an index into [0, len) so stepping past either end rolls around.
function wrapIndex(i, len) {
  if (!isFinite(len) || len <= 0) return 0
  return ((i % len) + len) % len
}

// Where the selection lands when the switcher first opens: the previous
// conversation (index 1) for "next", the last one for "prev"; index 0 when
// there is only one conversation.
function initialMruIndex(dir, len) {
  if (!isFinite(len) || len <= 1) return 0
  return dir === "prev" ? (len - 1) : 1
}

// Session ids are interpolated into a claude:// URL, so only accept the exact
// shape the app uses.
function validId(id) {
  return /^local_[A-Za-z0-9-]+$/.test(String(id || ""))
}

// ----------------------------------------------------------- context-usage bar

// Fraction (0..1) of a conversation's context window in use, or null when
// either value is missing / non-numeric or the window size is not positive.
// Clamped so a transient over-count can never overflow the bar.
function ctxFraction(used, size) {
  if (used === null || used === undefined || size === null || size === undefined) return null
  var u = Number(used), s = Number(size)
  if (!isFinite(u) || !isFinite(s) || s <= 0) return null
  var f = u / s
  if (f < 0) return 0
  if (f > 1) return 1
  return f
}

// The bar turns red (urgent) at 90% used or more (10% or less remaining). A
// null fraction (no transcript data) is never urgent.
function ctxUrgent(fraction) {
  if (fraction === null || fraction === undefined) return false
  var f = Number(fraction)
  return isFinite(f) && f >= 0.9
}

// --------------------------------------------------------------- usage bars

function pad2(n) {
  return (n < 10 ? "0" : "") + n
}

// ISO 8601 string to epoch ms. Sub-millisecond digits (the app writes six) are
// trimmed first so Date.parse stays happy; 0 when unparseable.
function parseIso(s) {
  if (!s) return 0
  var text = String(s).replace(/(\.\d{3})\d+/, "$1")
  var ms = Date.parse(text)
  return isFinite(ms) ? ms : 0
}

function formatCountdown(ms, nowMs) {
  var diff = Math.round((ms - nowMs) / 1000)
  if (diff <= 0) return "now"
  var days = Math.floor(diff / 86400)
  var hours = Math.floor((diff % 86400) / 3600)
  var minutes = Math.floor((diff % 3600) / 60)
  if (days > 0) return days + "d " + hours + "h"
  if (hours > 0) return hours + "h " + minutes + "m"
  return Math.max(1, minutes) + "m"
}

function formatClock(ms, nowMs) {
  var date = new Date(ms)
  var now = new Date(nowMs)
  var text = pad2(date.getHours()) + ":" + pad2(date.getMinutes())
  var sameDay = date.getFullYear() === now.getFullYear()
    && date.getMonth() === now.getMonth()
    && date.getDate() === now.getDate()
  return sameDay ? text : DAY_NAMES[date.getDay()] + " " + text
}

function resetText(resetsAtMs, nowMs) {
  if (!resetsAtMs || !isFinite(resetsAtMs)) return ""
  if (resetsAtMs <= nowMs) return "resets soon"
  return "resets in " + formatCountdown(resetsAtMs, nowMs) + " (" + formatClock(resetsAtMs, nowMs) + ")"
}

function barLabel(limit) {
  if (limit.kind === "weekly_all") return "Weekly (all models)"
  if (limit.kind === "weekly_scoped") {
    var dn = limit.scope && limit.scope.model && limit.scope.model.display_name
    return "Weekly (" + (dn ? String(dn) : "scoped") + ")"
  }
  return ""
}

// The percent to use for day-over-day tracking and the Today delta: a limit's
// percent_precise (0..100 with decimals) when it is present and numeric, else
// its integer percent. null when neither is a finite number.
function limitPercent(l) {
  if (!l || typeof l !== "object") return null
  var p = Number(l.percent_precise)
  if (isFinite(p)) return p
  p = Number(l.percent)
  return isFinite(p) ? p : null
}

// Usage bars from a parsed ~/.cache/claude-usage/api.json. Only the two weekly
// limit kinds are shown, weekly_all first then weekly_scoped. Returns [] when
// the data is missing or malformed so the footer can hide itself.
function buildBars(apiData, nowMs) {
  if (!apiData || !apiData.raw || !Array.isArray(apiData.raw.limits)) return []
  var all = [], scoped = []
  var limits = apiData.raw.limits
  for (var i = 0; i < limits.length; i++) {
    var l = limits[i]
    if (!l || typeof l !== "object") continue
    if (l.kind !== "weekly_all" && l.kind !== "weekly_scoped") continue
    var pct = Number(l.percent)
    if (!isFinite(pct)) continue
    pct = Math.max(0, Math.min(100, pct))
    // Precise percent (decimals) for the Today delta; the displayed weekly
    // percent stays the integer pct above.
    var pctP = limitPercent(l)
    if (pctP === null) pctP = pct
    pctP = Math.max(0, Math.min(100, pctP))
    var rms = parseIso(l.resets_at)
    var bar = {
      kind: l.kind,
      label: barLabel(l),
      pct: pct,
      pctPrecise: pctP,
      resetsAtMs: rms,
      resetText: resetText(rms, nowMs),
      urgent: pct >= 80
    }
    if (l.kind === "weekly_all") all.push(bar)
    else scoped.push(bar)
  }
  return all.concat(scoped)
}

// ----------------------------------------------------------- daily "Today" bar

// One day's safe share of the week, in the same percent-of-week units as the
// weekly bars: 100/7 % (about 14.29%). Spending more than this in a single day
// is "over" the day's share.
var DAILY_SHARE = 100 / 7

// The share rounded to one decimal for display, e.g. "14.3%".
function dailyShareText() {
  return (Math.round(DAILY_SHARE * 10) / 10).toFixed(1) + "%"
}

// The fixed caption shown under every weekly bar, e.g. "Today (safe 14.3% of week)".
function todayLabelText() {
  return "Today (safe " + dailyShareText() + " of week)"
}

// Local YYYY-MM-DD for an epoch-ms instant, in the machine's local timezone
// (getFullYear/getMonth/getDate are all local-time).
function localDay(ms) {
  var d = new Date(ms)
  return d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate())
}

// Today-bar fields for one weekly limit, from its stored baseline percent for
// today and its current weekly percent. used_today is (current - baseline),
// floored at 0 (a drop below baseline is a data correction -> 0; a missing
// baseline means the state is not loaded yet -> 0, never a runaway bar).
// fraction is used_today / one-day-share: the bar fill is clamped to 0..1 but
// the reported value can exceed 100%. The fill is urgent (red) only once the
// day's share is exceeded (fraction > 1); exactly 100% is still the accent.
function todayBar(baseline, current) {
  var c = Number(current)
  if (!isFinite(c)) c = 0
  var used
  if (baseline === null || baseline === undefined || !isFinite(Number(baseline))) {
    used = 0
  } else {
    used = c - Number(baseline)
    if (used < 0) used = 0
  }
  var fraction = used / DAILY_SHARE
  // Percent of today's safe share used. Shown with one decimal while under
  // 10% (e.g. "3.5% of today"), as a whole number from 10% up.
  var val = fraction * 100
  var n = Math.round(val)
  var shown = (val < 10) ? (Math.round(val * 10) / 10).toFixed(1) : String(n)
  return {
    used: used,
    fraction: fraction,
    fill: Math.max(0, Math.min(1, fraction)),
    pct: n,
    urgent: fraction > 1,
    label: todayLabelText(),
    valueText: shown + "% of today"
  }
}

// Pure baseline/update step for the daily bars. Given the previously stored
// state (parsed daily-usage.json, or null / anything not a plain object), the
// current weekly limits (each {kind, percent, resets_at}) and now (epoch ms),
// returns { state: <object to persist>, baselines: <kind -> baseline>,
// changed: <bool> }, keyed by limit kind (weekly_all / weekly_scoped). Rules,
// per kind:
//   - no stored entry (first run): baseline = current (today counts from now)
//   - resets_at more than an hour later (new week): baseline = 0 for today
//   - stored day != today (new local day): baseline = stored last_percent
//     (the latest value seen before today, the best estimate at local midnight)
//   - else: keep the stored baseline
// last_percent and last_seen are always refreshed in the returned state, but a
// bare last_seen tick never sets changed, so the caller rewrites the file only
// when a baseline, day, resets_at or last_percent actually moved. A below-
// baseline current (data correction) keeps the baseline; todayBar clamps used.
//
// The usage API jitters the sub-second part of the same weekly reset (e.g. one
// poll reports ...T13:59:59.799481Z and the next ...T14:00:00.214531Z), so a
// week is only "new" when the two reset instants are genuinely far apart.
// Compare by value: a new week means the stored reset is missing, or both times
// parse and differ by more than an hour. If either value is present but cannot
// be parsed, stay on the same week so jitter never zeroes the baseline.
var WEEK_RESET_SLOP_MS = 3600000
function isNewWeek(oldResets, curResets) {
  var oldStr = String(oldResets || "")
  if (!oldStr) return true
  var a = parseIso(oldStr)
  var b = parseIso(curResets)
  if (!a || !b) return false
  return Math.abs(a - b) > WEEK_RESET_SLOP_MS
}

function updateDaily(stored, limits, nowMs) {
  var prev = (stored && typeof stored === "object" && !Array.isArray(stored)) ? stored : {}
  var today = localDay(nowMs)
  var nowS = Math.floor(nowMs / 1000)
  var list = Array.isArray(limits) ? limits : []
  var next = {}
  var baselines = {}
  var changed = false

  for (var i = 0; i < list.length; i++) {
    var l = list[i]
    if (!l || (l.kind !== "weekly_all" && l.kind !== "weekly_scoped")) continue
    var pct = limitPercent(l)
    if (pct === null) continue
    var resets = String(l.resets_at || "")
    var old = (prev[l.kind] && typeof prev[l.kind] === "object") ? prev[l.kind] : null
    var baseline
    if (!old) {
      baseline = pct
    } else if (isNewWeek(old.resets_at, resets)) {
      baseline = 0
    } else if (String(old.day || "") !== today) {
      baseline = Number(old.last_percent)
      if (!isFinite(baseline)) baseline = pct
    } else {
      baseline = Number(old.baseline)
      if (!isFinite(baseline)) baseline = pct
    }
    next[l.kind] = {
      resets_at: resets,
      baseline: baseline,
      day: today,
      last_percent: pct,
      last_seen: nowS
    }
    baselines[l.kind] = baseline
    if (!old
        || Number(old.baseline) !== baseline
        || String(old.day || "") !== today
        || isNewWeek(old.resets_at, resets)
        || Number(old.last_percent) !== pct) {
      changed = true
    }
  }
  return { state: next, baselines: baselines, changed: changed }
}

// Reader-side helper for the modal, which no longer computes or writes the
// daily state (the always-running top bar owns that now). Pull each weekly
// kind's stored baseline out of the parsed daily-usage.json state as a
// { kind -> baseline } map; entries missing or without a finite baseline are
// skipped, so a missing/corrupt file yields {} and the Today bars read 0.
function baselinesFromStored(stored) {
  var out = {}
  if (!stored || typeof stored !== "object" || Array.isArray(stored)) return out
  var kinds = ["weekly_all", "weekly_scoped"]
  for (var i = 0; i < kinds.length; i++) {
    var e = stored[kinds[i]]
    if (e && typeof e === "object") {
      var b = Number(e.baseline)
      if (isFinite(b)) out[kinds[i]] = b
    }
  }
  return out
}
