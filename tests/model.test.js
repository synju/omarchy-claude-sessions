const fs = require("fs")
const path = require("path")
const assert = require("assert")
const src = fs.readFileSync(path.join(__dirname, "..", "ClaudeSessionsModel.js"), "utf8").replace(".pragma library", "")
const M = new Function(src + "; return { decorate, filterRows, validId, parseIso, formatCountdown, resetText, buildBars, ctxFraction, ctxUrgent }")()

// ---------------------------------------------------------------- decorate
// busy and its four components come straight from the helper script row;
// decorate only carries them through, counting a strict true only.
const decorated = M.decorate([
  { id: "local_a", title: "Alpha", busy: true, turn_busy: true },
  { id: "local_b", title: "Beta", busy: false },
  null,
  { id: "local_c", title: "Gamma", busy: true, agent_busy: true }
])
assert.strictEqual(decorated.length, 3, "null entry skipped")
assert.strictEqual(decorated[0].busy, true, "Alpha busy from script")
assert.strictEqual(decorated[0].turn_busy, true, "Alpha turn_busy carried")
assert.strictEqual(decorated[1].busy, false, "Beta idle")
assert.strictEqual(decorated[2].busy, true, "Gamma busy from script")
assert.strictEqual(decorated[2].agent_busy, true, "Gamma agent_busy carried")

// ------------------------------------------ busy comes from the script, strict
// Any one component true means the script set busy true; decorate never
// recomputes busy, it reads the script's flag and carries each component.
const combo = M.decorate([
  { id: "local_turn",  title: "turn",  busy: true,  turn_busy: true },
  { id: "local_agent", title: "agent", busy: true,  agent_busy: true },
  { id: "local_fg",    title: "fg",    busy: true,  fg_agent_busy: true },
  { id: "local_cmd",   title: "cmd",   busy: true,  cmd_busy: true },
  { id: "local_none",  title: "none",  busy: false }
])
assert.strictEqual(combo[0].busy, true, "turn_busy row -> busy")
assert.strictEqual(combo[0].turn_busy, true, "turn_busy carried")
assert.strictEqual(combo[1].busy, true, "agent_busy row -> busy")
assert.strictEqual(combo[1].agent_busy, true, "agent_busy carried")
assert.strictEqual(combo[2].busy, true, "fg_agent_busy row -> busy")
assert.strictEqual(combo[2].fg_agent_busy, true, "fg_agent_busy carried")
assert.strictEqual(combo[3].busy, true, "cmd_busy row -> busy")
assert.strictEqual(combo[3].cmd_busy, true, "cmd_busy carried")
assert.strictEqual(combo[4].busy, false, "none -> idle")
// Only a strict true counts, so a stray truthy value can never light the spinner.
assert.strictEqual(M.decorate([{ id: "x", title: "t", busy: "true" }])[0].busy, false, "string 'true' busy ignored")
assert.strictEqual(M.decorate([{ id: "x", title: "t", busy: 1 }])[0].busy, false, "truthy-but-not-true busy ignored")
// Components absent from the row default to false.
const defs = M.decorate([{ id: "x", title: "t", busy: false }])[0]
assert.strictEqual(defs.turn_busy, false, "missing turn_busy -> false")
assert.strictEqual(defs.agent_busy, false, "missing agent_busy -> false")
assert.strictEqual(defs.fg_agent_busy, false, "missing fg_agent_busy -> false")
assert.strictEqual(defs.cmd_busy, false, "missing cmd_busy -> false")

// ---------------------------------------------------------------- filtering
const rows = M.decorate([
  { id: "local_a", title: "Alpha project", busy: false },
  { id: "local_b", title: "Neural demo", busy: false },
  { id: "local_c", title: "Beta project", busy: false }
])
assert.strictEqual(M.filterRows(rows, "").length, 3, "empty filter keeps all")
assert.deepStrictEqual(M.filterRows(rows, "NEURAL").map(r => r.id), ["local_b"], "case-insensitive title match")
assert.deepStrictEqual(M.filterRows(rows, "project").map(r => r.id), ["local_a", "local_c"], "substring match on title")
assert.strictEqual(M.filterRows(rows, "zzz").length, 0, "no match")

// ---------------------------------------------------------------- validId
assert.strictEqual(M.validId("local_00000000-0000-4000-8000-000000000000"), true)
assert.strictEqual(M.validId("local_abc"), true)
assert.strictEqual(M.validId("local_a\")}) os.execute(\"x"), false, "reject shell/url injection")
assert.strictEqual(M.validId("other_abc"), false, "reject wrong prefix")
assert.strictEqual(M.validId(""), false)

// ---------------------------------------------------------------- countdown
const now = Date.parse("2026-11-15T12:00:00Z")
assert.strictEqual(M.formatCountdown(now + (5 * 86400 + 2 * 3600 + 3 * 60) * 1000, now), "5d 2h", "days/hours")
assert.strictEqual(M.formatCountdown(now + (2 * 3600 + 30 * 60) * 1000, now), "2h 30m", "under a day: hours/minutes")
assert.strictEqual(M.formatCountdown(now + 45 * 60 * 1000, now), "45m", "under an hour: minutes")
assert.strictEqual(M.formatCountdown(now - 1000, now), "now", "past resets to now")

assert.strictEqual(M.resetText(0, now), "", "no reset ms: empty")
assert.strictEqual(M.resetText(now - 1000, now), "resets soon", "already past")
assert.strictEqual(M.resetText(now + (5 * 86400 + 2 * 3600) * 1000, now).indexOf("resets in 5d 2h (") === 0, true, "full reset text")

// ----------------------------------------------- label derivation + bars
assert.strictEqual(M.parseIso("2026-11-20T14:00:00.134504+00:00"), Date.parse("2026-11-20T14:00:00.134+00:00"), "sub-ms digits trimmed")
assert.strictEqual(M.parseIso(""), 0)
assert.strictEqual(M.parseIso("not a date"), 0)

const api = {
  raw: {
    limits: [
      { kind: "weekly_scoped", percent: 42, resets_at: "2026-11-20T14:00:00.134706+00:00", scope: { model: { display_name: "Fable" } } },
      { kind: "weekly_all", percent: 35, resets_at: "2026-11-20T14:00:00.134504+00:00", scope: null },
      { kind: "five_hour", percent: 10, resets_at: "2026-11-15T17:00:00+00:00", scope: null },
      { kind: "weekly_scoped", percent: 90, resets_at: "2026-11-20T14:00:00+00:00", scope: null }
    ]
  }
}
const bars = M.buildBars(api, now)
assert.strictEqual(bars.length, 3, "only the two weekly kinds kept (3 of them here, five_hour dropped)")
assert.strictEqual(bars[0].kind, "weekly_all", "weekly_all ordered first")
assert.strictEqual(bars[0].label, "Weekly (all models)")
assert.strictEqual(bars[0].pct, 35)
assert.strictEqual(bars[1].label, "Weekly (Fable)", "scoped label from scope.model.display_name")
assert.strictEqual(bars[1].pct, 42)
assert.strictEqual(bars[1].urgent, false, "42% not urgent")
assert.strictEqual(bars[2].label, "Weekly (scoped)", "scoped with missing display_name falls back")
assert.strictEqual(bars[2].urgent, true, "90% is urgent (>= 80)")
assert.strictEqual(bars[0].resetText.indexOf("resets in") === 0, true, "bar carries reset text")

assert.deepStrictEqual(M.buildBars(null, now), [], "missing data: no bars")
assert.deepStrictEqual(M.buildBars({ raw: {} }, now), [], "no limits array: no bars")
assert.deepStrictEqual(M.buildBars({ raw: { limits: [{ kind: "weekly_all", percent: "oops" }] } }, now), [], "non-numeric percent dropped")

// -------------------------------------------------- context fraction / urgent
assert.strictEqual(M.ctxFraction(100000, 200000), 0.5, "normal: half the window used")
assert.strictEqual(M.ctxFraction(180000, 200000) >= 0.9, true, "exactly 90% reaches the threshold")
assert.strictEqual(M.ctxFraction(190000, 200000) > 0.9, true, "above 90%")
assert.strictEqual(M.ctxFraction(135236, 200000), 135236 / 200000, "exact ratio preserved")
assert.strictEqual(M.ctxFraction(null, 200000), null, "missing used -> null")
assert.strictEqual(M.ctxFraction(100000, null), null, "missing size -> null")
assert.strictEqual(M.ctxFraction(undefined, undefined), null, "both missing -> null")
assert.strictEqual(M.ctxFraction(100000, 0), null, "non-positive size -> null")
assert.strictEqual(M.ctxFraction("nope", 200000), null, "non-numeric used -> null")
assert.strictEqual(M.ctxFraction(250000, 200000), 1, "clamp above 100% to 1")
assert.strictEqual(M.ctxFraction(-10, 200000), 0, "clamp below 0 to 0")

assert.strictEqual(M.ctxUrgent(0.9), true, "exactly 0.9 is urgent")
assert.strictEqual(M.ctxUrgent(0.95), true, "above 0.9 is urgent")
assert.strictEqual(M.ctxUrgent(0.8999), false, "just below 0.9 is not urgent")
assert.strictEqual(M.ctxUrgent(1), true, "full is urgent")
assert.strictEqual(M.ctxUrgent(null), false, "null fraction not urgent")
assert.strictEqual(M.ctxUrgent(undefined), false, "undefined fraction not urgent")
assert.strictEqual(M.ctxUrgent(M.ctxFraction(180000, 200000)), true, "composed: 90% is urgent")
assert.strictEqual(M.ctxUrgent(M.ctxFraction(100000, 200000)), false, "composed: 50% not urgent")

console.log("model tests: ok")
