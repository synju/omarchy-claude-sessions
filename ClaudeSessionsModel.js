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
      busy: (e.busy === true),
      turn_busy: (e.turn_busy === true),
      agent_busy: (e.agent_busy === true),
      fg_agent_busy: (e.fg_agent_busy === true),
      cmd_busy: (e.cmd_busy === true),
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
    var rms = parseIso(l.resets_at)
    var bar = {
      kind: l.kind,
      label: barLabel(l),
      pct: pct,
      resetsAtMs: rms,
      resetText: resetText(rms, nowMs),
      urgent: pct >= 80
    }
    if (l.kind === "weekly_all") all.push(bar)
    else scoped.push(bar)
  }
  return all.concat(scoped)
}
