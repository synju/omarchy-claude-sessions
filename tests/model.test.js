const fs = require("fs")
const path = require("path")
const assert = require("assert")
const src = fs.readFileSync(path.join(__dirname, "..", "ClaudeSessionsModel.js"), "utf8").replace(".pragma library", "")
const M = new Function(src + "; return { decorate, filterRows, validId, parseIso, formatCountdown, resetText, buildBars, ctxFraction, ctxUrgent, localDay, todayLabelText, todayBar, updateDaily }")()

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

// --------------------------------------------- today bar: fraction / colour
// Baselines and percents are in percent-of-week units; one day's safe share is
// 100/7 (~14.29%). today_fraction = (current - baseline) / share.
const SHARE = 100 / 7

// 0% of today: current equals baseline -> nothing used since the baseline.
let tb0 = M.todayBar(20, 20)
assert.strictEqual(tb0.pct, 0, "no usage since baseline -> 0% of today")
assert.strictEqual(tb0.fill, 0, "0% -> empty fill")
assert.strictEqual(tb0.urgent, false, "0% not urgent (orange)")
assert.strictEqual(tb0.valueText, "0% of today", "value text")
assert.strictEqual(tb0.label, "Today (safe 14.3% of week)", "label carries the rounded share")
assert.strictEqual(M.todayLabelText(), "Today (safe 14.3% of week)", "label helper")

// 5% of today: used is 5% of one day's share.
let tb5 = M.todayBar(10, 10 + SHARE * 0.05)
assert.strictEqual(tb5.pct, 5, "5% of today")
assert.strictEqual(tb5.urgent, false, "5% not urgent")
assert.ok(Math.abs(tb5.fill - 0.05) < 1e-9, "fill tracks the 5% fraction")

// exactly 100%: a full day's share used -> fill 1, still the normal accent.
// (baseline 0 so used/share is exactly 1, free of float drift.)
let tb100 = M.todayBar(0, SHARE)
assert.strictEqual(tb100.pct, 100, "a full day's share -> 100% of today")
assert.strictEqual(tb100.fill, 1, "fill clamped at 1")
assert.strictEqual(tb100.urgent, false, "exactly 100% is NOT urgent")
assert.strictEqual(tb100.valueText, "100% of today", "value text at 100%")

// over 100%: two days' share -> fill clamps to 1 but reads 200%, urgent (red).
let tbOver = M.todayBar(0, SHARE * 2)
assert.strictEqual(tbOver.pct, 200, "two days' share -> 200% of today")
assert.strictEqual(tbOver.fill, 1, "fill stays clamped at 1 when over")
assert.strictEqual(tbOver.urgent, true, "over the day's share is urgent (red)")

// current below baseline (data correction) -> used treated as 0.
let tbNeg = M.todayBar(30, 25)
assert.strictEqual(tbNeg.pct, 0, "current below baseline -> 0% of today")
assert.strictEqual(tbNeg.fill, 0, "below baseline -> empty fill")
assert.strictEqual(tbNeg.urgent, false, "below baseline never urgent")

// missing baseline (state not loaded yet) -> nothing counted, never a runaway bar.
let tbNone = M.todayBar(undefined, 68)
assert.strictEqual(tbNone.pct, 0, "no baseline -> 0% of today")
assert.strictEqual(tbNone.fill, 0, "no baseline -> empty bar")

// --------------------------------------------- daily baseline / update rules
// localDay is the machine-local Y-M-D.
{
  const ms = Date.now()
  const d = new Date(ms)
  const mm = (d.getMonth() + 1 < 10 ? "0" : "") + (d.getMonth() + 1)
  const dd = (d.getDate() < 10 ? "0" : "") + d.getDate()
  assert.strictEqual(M.localDay(ms), d.getFullYear() + "-" + mm + "-" + dd, "localDay uses local time")
}

const R1 = "2026-11-20T13:59:59.799481+00:00"
const R2 = "2026-11-27T13:59:59.000000+00:00"   // a later week's reset
const T0 = Date.parse("2026-11-18T10:00:00")     // a local instant
const limitsA = [
  { kind: "weekly_all", percent: 68, resets_at: R1 },
  { kind: "weekly_scoped", percent: 56, resets_at: R1 }
]

// First run (no stored state): baseline = current, today counts from now.
let d1 = M.updateDaily(null, limitsA, T0)
assert.strictEqual(d1.changed, true, "first run writes")
assert.strictEqual(d1.baselines.weekly_all, 68, "first-run baseline = current (all)")
assert.strictEqual(d1.baselines.weekly_scoped, 56, "first-run baseline = current (scoped)")
assert.strictEqual(d1.state.weekly_all.day, M.localDay(T0), "day recorded local")
assert.strictEqual(d1.state.weekly_all.last_percent, 68, "last_percent recorded")
assert.strictEqual(M.todayBar(d1.baselines.weekly_all, 68).pct, 0, "first run shows 0% of today")

// Same day, same week, same percent: nothing meaningful moved -> no write.
let d2 = M.updateDaily(d1.state, limitsA, T0 + 5000)
assert.strictEqual(d2.changed, false, "same day/week/percent: no write")
assert.strictEqual(d2.baselines.weekly_all, 68, "baseline unchanged same day")

// Same day, percent moved up: baseline kept, file rewritten.
const limitsB = [
  { kind: "weekly_all", percent: 70, resets_at: R1 },
  { kind: "weekly_scoped", percent: 56, resets_at: R1 }
]
let d3 = M.updateDaily(d1.state, limitsB, T0 + 6000)
assert.strictEqual(d3.changed, true, "percent moved -> write")
assert.strictEqual(d3.baselines.weekly_all, 68, "baseline still today's baseline")
assert.strictEqual(d3.state.weekly_all.last_percent, 70, "last_percent follows current")

// New local day: baseline becomes the last percent seen before today.
const nextDay = T0 + 86400000
let d4 = M.updateDaily(d3.state, limitsB, nextDay)
assert.strictEqual(d4.changed, true, "new day -> write")
assert.strictEqual(d4.baselines.weekly_all, 70, "new-day baseline = stored last_percent")
assert.strictEqual(d4.state.weekly_all.day, M.localDay(nextDay), "day advanced")

// New week (resets_at changed): baseline resets to 0 for today.
const limitsC = [
  { kind: "weekly_all", percent: 3, resets_at: R2 },
  { kind: "weekly_scoped", percent: 2, resets_at: R2 }
]
let d5 = M.updateDaily(d4.state, limitsC, nextDay + 1000)
assert.strictEqual(d5.changed, true, "new week -> write")
assert.strictEqual(d5.baselines.weekly_all, 0, "new-week baseline = 0")
assert.strictEqual(d5.state.weekly_all.resets_at, R2, "new reset stored")
assert.strictEqual(M.todayBar(d5.baselines.weekly_all, 3).pct, Math.round((3 / (100 / 7)) * 100), "new week: all of this week's use is today's")

// current < baseline on the same day (data correction): baseline kept; todayBar
// is what clamps used to 0.
const storedHigh = { weekly_all: { resets_at: R1, baseline: 40, day: M.localDay(T0), last_percent: 45, last_seen: 1 } }
let d6 = M.updateDaily(storedHigh, [{ kind: "weekly_all", percent: 30, resets_at: R1 }], T0)
assert.strictEqual(d6.baselines.weekly_all, 40, "data correction keeps baseline")
assert.strictEqual(M.todayBar(d6.baselines.weekly_all, 30).pct, 0, "used clamped to 0 when below baseline")

// Corrupt / non-object stored state is treated as a first run, never a throw.
let d7 = M.updateDaily("garbage", limitsA, T0)
assert.strictEqual(d7.baselines.weekly_all, 68, "corrupt state -> first run (baseline = current)")
assert.strictEqual(d7.changed, true, "corrupt state writes fresh")
assert.deepStrictEqual(M.updateDaily(null, [], T0), { state: {}, baselines: {}, changed: false }, "no limits: nothing to do")

// -------------------------------- reset-time jitter vs. a real new week (bugfix)
// The usage API reports the SAME weekly reset with a jittering sub-second value
// each poll. Comparing the strings treated every jitter as a new week, zeroing
// the baseline so the Today bar showed the whole week's usage as today. The
// resets are now compared by value: a new week only when they differ by > 1h.
const JITTER_A = "2026-11-20T13:59:59.799481+00:00"   // one poll
const JITTER_B = "2026-11-20T14:00:00.214531+00:00"   // next poll, same reset

// Same week, sub-second jitter: baseline is kept, not zeroed.
const storedJitter = { weekly_all: { resets_at: JITTER_A, baseline: 40, day: M.localDay(T0), last_percent: 50, last_seen: 1 } }
let dj = M.updateDaily(storedJitter, [{ kind: "weekly_all", percent: 55, resets_at: JITTER_B }], T0)
assert.strictEqual(dj.baselines.weekly_all, 40, "sub-second reset jitter keeps the baseline (not a new week)")
assert.strictEqual(M.todayBar(dj.baselines.weekly_all, 55).pct, Math.round(((55 - 40) / (100 / 7)) * 100), "jitter: today = current - kept baseline, not the whole week")

// Pure jitter with nothing else moving must not force a file rewrite.
const storedJitterSame = { weekly_all: { resets_at: JITTER_A, baseline: 40, day: M.localDay(T0), last_percent: 55, last_seen: 1 } }
let djs = M.updateDaily(storedJitterSame, [{ kind: "weekly_all", percent: 55, resets_at: JITTER_B }], T0 + 5000)
assert.strictEqual(djs.changed, false, "reset jitter alone does not rewrite the file")
assert.strictEqual(djs.baselines.weekly_all, 40, "reset jitter alone keeps the baseline")

// A genuine new week: the reset jumps about seven days -> baseline resets to 0.
const WEEK_LATER = "2026-11-27T14:00:00.000000+00:00"
const storedWeek = { weekly_all: { resets_at: JITTER_A, baseline: 40, day: M.localDay(T0), last_percent: 50, last_seen: 1 } }
let dw = M.updateDaily(storedWeek, [{ kind: "weekly_all", percent: 4, resets_at: WEEK_LATER }], T0)
assert.strictEqual(dw.baselines.weekly_all, 0, "a reset ~7 days later is a new week -> baseline 0")
assert.strictEqual(dw.changed, true, "new week rewrites the file")
assert.strictEqual(dw.state.weekly_all.resets_at, WEEK_LATER, "new week stores the latest resets_at")

// Unparseable reset (stored or current) must not reset the baseline: fall back to
// "same week" so a garbled timestamp never zeroes the baseline.
const storedBad = { weekly_all: { resets_at: "not-a-date", baseline: 40, day: M.localDay(T0), last_percent: 50, last_seen: 1 } }
let db = M.updateDaily(storedBad, [{ kind: "weekly_all", percent: 55, resets_at: JITTER_B }], T0)
assert.strictEqual(db.baselines.weekly_all, 40, "unparseable stored reset keeps the baseline")
let db2 = M.updateDaily(storedJitter, [{ kind: "weekly_all", percent: 55, resets_at: "garbage" }], T0)
assert.strictEqual(db2.baselines.weekly_all, 40, "unparseable current reset keeps the baseline")

console.log("model tests: ok")
