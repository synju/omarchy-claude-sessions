#!/usr/bin/env bash
# Exercises claude-sessions-list against temporary fixture trees. Covers the
# basic filter (archived/old/broken skipped, newest first, valid [] fallbacks),
# the context-usage fields, and each busy component:
#   turn_busy      from the session JSON (postTurnSummaryFor vs lastAssistantUuid)
#   agent_busy     unfinished background subagent with a live CLI process,
#                  past the ghost guard and the kill guard (no time window)
#   fg_agent_busy  a pending foreground Agent tool_use while the turn runs
#   cmd_busy       a held-open output file under the session's tasks dir
# The /proc sweep is replaced by CLAUDE_PROC_FIXTURE ("resume_id start_epoch"
# lines) so agent_busy is testable without real processes.
set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/claude-sessions-list"
fail() { echo "script tests: FAIL - $1" >&2; exit 1; }

command -v jq >/dev/null 2>&1 || fail "jq not installed"
[ -x "$SCRIPT" ] || fail "helper script not executable at $SCRIPT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Keep the transcript lookup, the ctx cache and the bg sweeps hermetic: point
# them all at the temp tree so nothing reads ~/.claude/projects, writes ~/.cache,
# or sweeps the real /tmp tasks dir. CLAUDE_PROC_FIXTURE replaces the live /proc
# sweep; it is only pointed at a real file in the agent_busy section.
export CLAUDE_PROJECTS_ROOT="$TMP/projects"
export CLAUDE_SESSIONS_CACHE_DIR="$TMP/cache"
export CLAUDE_TASKS_ROOT="$TMP/tasks-root"
mkdir -p "$CLAUDE_PROJECTS_ROOT/proj1" "$CLAUDE_SESSIONS_CACHE_DIR"

DIR="$TMP/acct-id/org-id"
mkdir -p "$DIR"

now_ms=$(date +%s%3N)
recent=$(( now_ms - 1000 ))
older=$(( now_ms - 3600000 ))      # 1 hour ago, still within 24h
ancient=$(( now_ms - 90000000 ))   # ~25 hours ago, outside 24h

cat > "$DIR/local_valid1.json" <<EOF
{ "sessionId": "local_valid1", "title": "Newest conversation", "isArchived": false,
  "lastActivityAt": $recent, "lastTurnEdgeAt": $(( recent - 5000 )) }
EOF

cat > "$DIR/local_valid2.json" <<EOF
{ "sessionId": "local_valid2", "title": "Hour-old conversation", "isArchived": false,
  "lastActivityAt": $older, "lastTurnEdgeAt": $older }
EOF

cat > "$DIR/local_archived.json" <<EOF
{ "sessionId": "local_archived", "title": "Archived", "isArchived": true,
  "lastActivityAt": $recent, "lastTurnEdgeAt": $recent }
EOF

cat > "$DIR/local_old.json" <<EOF
{ "sessionId": "local_old", "title": "Too old", "isArchived": false,
  "lastActivityAt": $ancient, "lastTurnEdgeAt": $ancient }
EOF

# Deliberately truncated / invalid JSON: must be skipped, never fatal.
printf '{ "sessionId": "local_broken", "title": "Broke' > "$DIR/local_broken.json"

out="$("$SCRIPT" "$TMP")" || fail "script exited non-zero"
echo "$out" | jq -e . >/dev/null 2>&1 || fail "output is not valid JSON: $out"

count=$(echo "$out" | jq 'length')
[ "$count" = "2" ] || fail "expected 2 rows, got $count ($out)"

ids=$(echo "$out" | jq -r '.[].id' | paste -sd, -)
[ "$ids" = "local_valid1,local_valid2" ] || fail "wrong rows or order: $ids"

title0=$(echo "$out" | jq -r '.[0].title')
[ "$title0" = "Newest conversation" ] || fail "title not carried: $title0"

# la is still emitted (the script sorts on it); te is gone with the old rule.
la1=$(echo "$out" | jq -r '.[1].la')
[ "$la1" = "$older" ] || fail "la not carried: $la1"
[ "$(echo "$out" | jq -r '.[0].te')" = "null" ] || fail "te should no longer be emitted"

# Default busy components for an idle conversation are all false.
for fld in busy turn_busy agent_busy fg_agent_busy cmd_busy; do
  [ "$(echo "$out" | jq -r --arg f "$fld" '.[0][$f]')" = "false" ] \
    || fail "idle conversation .$fld should be false"
done

# Empty root (exists but no files) -> [].
empty_root="$TMP/empty"
mkdir -p "$empty_root"
[ "$("$SCRIPT" "$empty_root")" = "[]" ] || fail "empty root should print []"

# Missing root -> [].
[ "$("$SCRIPT" "$TMP/does-not-exist")" = "[]" ] || fail "missing root should print []"

# Env-var form selects the same root as the positional arg.
env_count=$(CLAUDE_SESSIONS_ROOT="$TMP" "$SCRIPT" | jq 'length')
[ "$env_count" = "2" ] || fail "env-var root gave $env_count rows"

# ---- context-usage fields from the CLI transcript --------------------------
# A separate session root so the counts above are untouched.
CTXROOT="$TMP/ctx-sessions"
CDIR="$CTXROOT/acct/org"
PROJ="$CLAUDE_PROJECTS_ROOT/proj1"
mkdir -p "$CDIR"

# 1) Session with a transcript: an assistant line we want, a LATER sidechain
#    assistant line that must be ignored, and a truncated final line that must
#    be skipped. Unknown model + small usage (100) -> window size 200000.
ctx_tid="11111111-2222-3333-4444-555555555555"
cat > "$CDIR/local_ctx.json" <<EOF
{ "sessionId": "local_ctx", "title": "Has transcript", "isArchived": false,
  "lastActivityAt": $recent, "lastTurnEdgeAt": $recent,
  "lastAssistantCliSessionId": "$ctx_tid" }
EOF
cat > "$PROJ/$ctx_tid.jsonl" <<EOF
{"type":"user","message":{"role":"user"}}
{"type":"assistant","isSidechain":false,"message":{"model":"claude-unknown-9","usage":{"input_tokens":10,"cache_creation_input_tokens":20,"cache_read_input_tokens":70,"output_tokens":999}}}
{"type":"assistant","isSidechain":true,"message":{"model":"claude-unknown-9","usage":{"input_tokens":500000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
{"type":"assistant","isSidechain":false,"message":{"model":"claude-unkno
EOF

# 2) Session whose transcript does not exist -> ctx_used / ctx_size both null.
cat > "$CDIR/local_notx.json" <<EOF
{ "sessionId": "local_notx", "title": "No transcript", "isArchived": false,
  "lastActivityAt": $recent, "lastTurnEdgeAt": $recent,
  "lastAssistantCliSessionId": "99999999-0000-0000-0000-000000000000" }
EOF

# 3) Large usage (250000 > 200000) -> window size 1000000.
big_tid="77777777-8888-9999-aaaa-bbbbbbbbbbbb"
cat > "$CDIR/local_big.json" <<EOF
{ "sessionId": "local_big", "title": "Big usage", "isArchived": false,
  "lastActivityAt": $recent, "lastTurnEdgeAt": $recent,
  "lastAssistantCliSessionId": "$big_tid" }
EOF
cat > "$PROJ/$big_tid.jsonl" <<EOF
{"type":"assistant","isSidechain":false,"message":{"model":"claude-whatever","usage":{"input_tokens":100000,"cache_creation_input_tokens":100000,"cache_read_input_tokens":50000}}}
EOF

# 4) claude-opus-5-5 with tiny usage -> window size 1000000 by the model table.
op_tid="cccccccc-dddd-eeee-ffff-000000000000"
cat > "$CDIR/local_opus.json" <<EOF
{ "sessionId": "local_opus", "title": "Opus window", "isArchived": false,
  "lastActivityAt": $recent, "lastTurnEdgeAt": $recent,
  "lastAssistantCliSessionId": "$op_tid" }
EOF
cat > "$PROJ/$op_tid.jsonl" <<EOF
{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-5-5","usage":{"input_tokens":5,"cache_creation_input_tokens":5,"cache_read_input_tokens":5}}}
EOF

out2="$("$SCRIPT" "$CTXROOT")" || fail "ctx run exited non-zero"
echo "$out2" | jq -e . >/dev/null 2>&1 || fail "ctx output not valid JSON: $out2"
[ "$(echo "$out2" | jq 'length')" = "4" ] || fail "expected 4 ctx rows, got $out2"

get() { echo "$out2" | jq -r --arg id "$1" --arg field "$2" '.[] | select(.id==$id) | .[$field]'; }

[ "$(get local_ctx ctx_used)" = "100" ]      || fail "local_ctx ctx_used (sidechain/partial not skipped?): $(get local_ctx ctx_used)"
[ "$(get local_ctx ctx_size)" = "200000" ]   || fail "local_ctx ctx_size: $(get local_ctx ctx_size)"
[ "$(get local_notx ctx_used)" = "null" ]    || fail "local_notx ctx_used not null: $(get local_notx ctx_used)"
[ "$(get local_notx ctx_size)" = "null" ]    || fail "local_notx ctx_size not null: $(get local_notx ctx_size)"
[ "$(get local_big ctx_used)" = "250000" ]   || fail "local_big ctx_used: $(get local_big ctx_used)"
[ "$(get local_big ctx_size)" = "1000000" ]  || fail "local_big ctx_size: $(get local_big ctx_size)"
[ "$(get local_opus ctx_used)" = "15" ]      || fail "local_opus ctx_used: $(get local_opus ctx_used)"
[ "$(get local_opus ctx_size)" = "1000000" ] || fail "local_opus ctx_size (opus-5-5 table): $(get local_opus ctx_size)"

# ---- turn_busy: from the session JSON only ---------------------------------
# busy is true when postTurnSummaryFor differs from lastAssistantUuid (null
# counts as different) AND interruptedAwaitingPerson is null.
TBROOT="$TMP/turn-sessions"
TBDIR="$TBROOT/acct/org"
mkdir -p "$TBDIR"

# different (null vs a uuid) + not interrupted -> turn_busy true
cat > "$TBDIR/local_tb_diff.json" <<EOF
{ "sessionId": "local_tb_diff", "title": "diff", "isArchived": false,
  "lastActivityAt": $recent, "postTurnSummaryFor": null,
  "lastAssistantUuid": "uuid-a", "interruptedAwaitingPerson": null }
EOF
# equal -> turn_busy false
cat > "$TBDIR/local_tb_eq.json" <<EOF
{ "sessionId": "local_tb_eq", "title": "eq", "isArchived": false,
  "lastActivityAt": $recent, "postTurnSummaryFor": "uuid-a",
  "lastAssistantUuid": "uuid-a", "interruptedAwaitingPerson": null }
EOF
# different but interruptedAwaitingPerson set -> turn_busy false
cat > "$TBDIR/local_tb_int.json" <<EOF
{ "sessionId": "local_tb_int", "title": "int", "isArchived": false,
  "lastActivityAt": $recent, "postTurnSummaryFor": "uuid-x",
  "lastAssistantUuid": "uuid-a", "interruptedAwaitingPerson": { "at": 1 } }
EOF

tbout="$("$SCRIPT" "$TBROOT")" || fail "turn_busy run exited non-zero"
echo "$tbout" | jq -e . >/dev/null 2>&1 || fail "turn_busy output not valid JSON: $tbout"
tb() { echo "$tbout" | jq -r --arg id "local_$1" '.[] | select(.id==$id) | .turn_busy'; }
tbb() { echo "$tbout" | jq -r --arg id "local_$1" '.[] | select(.id==$id) | .busy'; }

[ "$(tb tb_diff)" = "true"  ] || fail "turn_busy diff (null vs uuid) should be true: $(tb tb_diff)"
[ "$(tbb tb_diff)" = "true" ] || fail "turn_busy diff should make busy true"
[ "$(tb tb_eq)"   = "false" ] || fail "turn_busy equal should be false: $(tb tb_eq)"
[ "$(tb tb_int)"  = "false" ] || fail "turn_busy interrupted should be false: $(tb tb_int)"

# ---- agent_busy: live process + unfinished subagent (no time window) --------
# Each session carries a cwd (-> slug) and a cliSessionId (== lastAssistant, so
# both candidate-dir and proc-gate ids are the same). The proc fixture provides
# the "live process" by listing the session's id with a start epoch. A subagent
# under $CLAUDE_PROJECTS_ROOT/<slug>/<id>/subagents decides the rest.
AGROOT="$TMP/ag-sessions"
AGDIR="$AGROOT/acct/org"
mkdir -p "$AGDIR"

now_s=$(date +%s)
PS=$(( now_s - 3600 ))            # a live process that started 1 h ago
ag_recent=$(( now_s * 1000 - 1000 ))

PROC_FIX="$TMP/proc-fixture.txt"
: > "$PROC_FIX"
HOST_FIX="$TMP/host-fixture.txt"
: > "$HOST_FIX"

# Write a session JSON. Args: name cwd id
ag_session() {  # name cwd id
  cat > "$AGDIR/local_$1.json" <<EOF
{ "sessionId": "local_$1", "title": "$1", "isArchived": false,
  "lastActivityAt": $ag_recent, "cwd": "$2",
  "cliSessionId": "$3", "lastAssistantCliSessionId": "$3",
  "postTurnSummaryFor": "u", "lastAssistantUuid": "u", "interruptedAwaitingPerson": null }
EOF
}

# Write a session JSON with an explicit sessionId (the host id). The spare-process
# cases match on the host id, which must be shaped ^local_[A-Za-z0-9-]+$, so it
# cannot be derived from a name with underscores. Args: sessionId title cwd cliId
ag_session_host() {  # sessionId title cwd cliId
  cat > "$AGDIR/$1.json" <<EOF
{ "sessionId": "$1", "title": "$2", "isArchived": false,
  "lastActivityAt": $ag_recent, "cwd": "$3",
  "cliSessionId": "$4", "lastAssistantCliSessionId": "$4",
  "postTurnSummaryFor": "u", "lastAssistantUuid": "u", "interruptedAwaitingPerson": null }
EOF
}

# A subagent meta + jsonl. Args: cwd id taskid metajson jsonl_epoch
ag_subagent() {  # cwd id taskid metajson jsonl_epoch
  local slug="${1//\//-}" sdir
  sdir="$CLAUDE_PROJECTS_ROOT/$slug/$2/subagents"
  mkdir -p "$sdir"
  printf '{}\n' > "$sdir/agent-$3.jsonl"
  printf '%s\n' "$4" > "$sdir/agent-$3.meta.json"
  touch -d "$(date -d "@$5")" "$sdir/agent-$3.jsonl"
}

# A parent-transcript notice line. Args: cwd id taskid summary status notice_epoch
ag_notice() {  # cwd id taskid summary status notice_epoch
  local slug="${1//\//-}" pt iso
  pt="$CLAUDE_PROJECTS_ROOT/$slug/$2.jsonl"
  iso="$(date -u -d "@$6" +%Y-%m-%dT%H:%M:%S.000Z)"
  printf '%s\n' "{\"type\":\"attachment\",\"timestamp\":\"$iso\",\"attachment\":{\"prompt\":\"<task-notification><task-id>$3</task-id><status>$5</status><summary>Agent $3 $4</summary></task-notification>\"}}" >> "$pt"
}

# proc fixture line. Args: resume_id start_epoch
ag_proc() { printf '%s %s\n' "$1" "$2" >> "$PROC_FIX"; }
# host fixture line. Args: host_id start_epoch
ag_host() { printf '%s %s\n' "$1" "$2" >> "$HOST_FIX"; }

# A) unfinished + live process + jsonl newer than start -> true
ag_session a_run   /ag/run   idrun
ag_subagent        /ag/run   idrun   ax '{"requestShape":"background"}' "$now_s"
ag_proc idrun "$PS"
# B) finished meta -> false
ag_session a_fin   /ag/fin   idfin
ag_subagent        /ag/fin   idfin   bx '{"requestShape":"background","finished":true}' "$now_s"
ag_proc idfin "$PS"
# C) unfinished but NO live process -> false
ag_session a_noproc /ag/noproc idnoproc
ag_subagent         /ag/noproc idnoproc cx '{"requestShape":"background"}' "$now_s"
# (no ag_proc line for idnoproc)
# D) ghost: jsonl older than the process start -> false
ag_session a_ghost /ag/ghost idghost
ag_subagent        /ag/ghost idghost dx '{"requestShape":"background"}' "$(( now_s - 7200 ))"
ag_proc idghost "$PS"
# E) latest notice "was stopped by Claude", jsonl not newer than notice+3 -> false
ag_session a_stop  /ag/stop  idstop
ag_subagent        /ag/stop  idstop  ex '{"requestShape":"background"}' "$(( now_s - 60 ))"
ag_notice          /ag/stop  idstop  ex "was stopped by Claude" killed "$(( now_s - 60 ))"
ag_proc idstop "$PS"
# F) stopped then resumed: jsonl newer than notice+3 -> true
ag_session a_resume /ag/resume idresume
ag_subagent         /ag/resume idresume fx '{"requestShape":"background"}' "$now_s"
ag_notice           /ag/resume idresume fx "was stopped by Claude" killed "$(( now_s - 60 ))"
ag_proc idresume "$PS"
# G) latest notice "is waiting on its own background work" (not an end) -> true
ag_session a_wait  /ag/wait  idwait
ag_subagent        /ag/wait  idwait  gx '{"requestShape":"background"}' "$now_s"
ag_notice          /ag/wait  idwait  gx "is waiting on its own background work" running "$(( now_s - 60 ))"
ag_proc idwait "$PS"
# H) 10-minute-stale unfinished agent, live process, newer than start -> true
#    (proves the old 90 s freshness window is gone)
ag_session a_old   /ag/old   idold
ag_subagent        /ag/old   idold   hx '{"requestShape":"background"}' "$(( now_s - 600 ))"
ag_proc idold "$PS"

# ---- spare processes: matched by host session id, not by --resume -------------
# A conversation handed to a pre-started spare process has NO --resume line in the
# proc map; the only match is its host session id (== its sessionId / row id) in
# the host map. Each of I/J/K omits ag_proc and provides ag_host instead, so the
# proc gate must succeed via HOST_START alone.
# I) spare process, unfinished subagent, jsonl newer than the host-mapped start
#    -> true. (No ag_proc line: proves the host map carries the gate.)
ag_session_host local_spare-host-1 spare1 /ag/spare1 idspare1
ag_subagent     /ag/spare1 idspare1 ix '{"requestShape":"background"}' "$now_s"
ag_host local_spare-host-1 "$PS"
# J) spare process but the subagent is finished -> false.
ag_session_host local_spare-host-2 spare2 /ag/spare2 idspare2
ag_subagent     /ag/spare2 idspare2 jx '{"requestShape":"background","finished":true}' "$now_s"
ag_host local_spare-host-2 "$PS"
# K) spare process, ghost: jsonl older than the host-mapped start -> false.
#    (Proves the ghost guard uses the host-mapped process start time.)
ag_session_host local_spare-host-3 spare3 /ag/spare3 idspare3
ag_subagent     /ag/spare3 idspare3 kx '{"requestShape":"background"}' "$(( now_s - 7200 ))"
ag_host local_spare-host-3 "$PS"

agout="$(CLAUDE_PROC_FIXTURE="$PROC_FIX" CLAUDE_HOST_FIXTURE="$HOST_FIX" "$SCRIPT" "$AGROOT")" || fail "agent_busy run exited non-zero"
echo "$agout" | jq -e . >/dev/null 2>&1 || fail "agent_busy output not valid JSON: $agout"
ag() { echo "$agout" | jq -r --arg id "local_$1" '.[] | select(.id==$id) | .agent_busy'; }
agid() { echo "$agout" | jq -r --arg id "$1" '.[] | select(.id==$id) | .agent_busy'; }

[ "$(ag a_run)"    = "true"  ] || fail "A unfinished+live+newer should be busy: $(ag a_run)"
[ "$(ag a_fin)"    = "false" ] || fail "B finished meta should be idle: $(ag a_fin)"
[ "$(ag a_noproc)" = "false" ] || fail "C no live process should be idle: $(ag a_noproc)"
[ "$(ag a_ghost)"  = "false" ] || fail "D ghost (jsonl older than start) should be idle: $(ag a_ghost)"
[ "$(ag a_stop)"   = "false" ] || fail "E stopped+not-resumed should be idle: $(ag a_stop)"
[ "$(ag a_resume)" = "true"  ] || fail "F stopped then resumed should be busy: $(ag a_resume)"
[ "$(ag a_wait)"   = "true"  ] || fail "G waiting-on-own-work should be busy: $(ag a_wait)"
[ "$(ag a_old)"    = "true"  ] || fail "H 10-min-stale (no window) should be busy: $(ag a_old)"
[ "$(agid local_spare-host-1)" = "true"  ] || fail "I spare process (host-matched, unfinished) should be busy: $(agid local_spare-host-1)"
[ "$(agid local_spare-host-2)" = "false" ] || fail "J spare process with finished agents should be idle: $(agid local_spare-host-2)"
[ "$(agid local_spare-host-3)" = "false" ] || fail "K spare process ghost (jsonl older than host start) should be idle: $(agid local_spare-host-3)"

# ---- fg_agent_busy: pending foreground Agent tool_use while the turn runs ----
# turn_busy is forced true (postTurnSummaryFor != lastAssistantUuid); the parent
# transcript carries an Agent tool_use whose tool_result may or may not be there.
FGROOT="$TMP/fg-sessions"
FGDIR="$FGROOT/acct/org"
mkdir -p "$FGDIR"

fg_session() {  # name id
  cat > "$FGDIR/local_$1.json" <<EOF
{ "sessionId": "local_$1", "title": "$1", "isArchived": false,
  "lastActivityAt": $ag_recent, "cwd": "/fg/$1",
  "cliSessionId": "$2", "lastAssistantCliSessionId": "$2",
  "postTurnSummaryFor": null, "lastAssistantUuid": "u", "interruptedAwaitingPerson": null }
EOF
}

# Pending foreground agent: a tool_use with no tool_result -> fg_agent_busy true.
fg_session fg_pending idfgp
mkdir -p "$CLAUDE_PROJECTS_ROOT/-fg-fg_pending"
cat > "$CLAUDE_PROJECTS_ROOT/-fg-fg_pending/idfgp.jsonl" <<'EOF'
{"type":"user","message":{"content":[{"type":"text","text":"go"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Agent","id":"toolu_fgp"}]}}
EOF

# Completed foreground agent: tool_use followed by its tool_result -> false.
fg_session fg_done idfgd
mkdir -p "$CLAUDE_PROJECTS_ROOT/-fg-fg_done"
cat > "$CLAUDE_PROJECTS_ROOT/-fg-fg_done/idfgd.jsonl" <<'EOF'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Agent","id":"toolu_fgd"}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_fgd"}]}}
EOF

fgout="$(CLAUDE_PROC_FIXTURE="$PROC_FIX" "$SCRIPT" "$FGROOT")" || fail "fg run exited non-zero"
echo "$fgout" | jq -e . >/dev/null 2>&1 || fail "fg output not valid JSON: $fgout"
fg() { echo "$fgout" | jq -r --arg id "local_$1" '.[] | select(.id==$id) | .fg_agent_busy'; }

[ "$(fg fg_pending)" = "true"  ] || fail "fg pending Agent tool_use should be busy: $(fg fg_pending)"
[ "$(fg fg_done)"    = "false" ] || fail "fg matched tool_result should be idle: $(fg fg_done)"

# ---- cmd_busy: a long command still holds an output file open ---------------
BGROOT="$TMP/cmd-sessions"
BGDIR="$BGROOT/acct/org"
mkdir -p "$BGDIR" "$CLAUDE_TASKS_ROOT"

bg_session() {  # name cwd id
  cat > "$BGDIR/local_$1.json" <<EOF
{ "sessionId": "local_$1", "title": "$1", "isArchived": false,
  "lastActivityAt": $ag_recent, "cwd": "$2",
  "cliSessionId": "$3", "lastAssistantCliSessionId": "$3",
  "postTurnSummaryFor": "u", "lastAssistantUuid": "u", "interruptedAwaitingPerson": null }
EOF
}
bg_taskfile() {  # cwd id filename -> echoes the file path
  local slug="${1//\//-}" tdir
  tdir="$CLAUDE_TASKS_ROOT/$slug/$2/tasks"
  mkdir -p "$tdir"
  printf '%s' "$tdir/$3"
}

# held: a tasks file held open by a running process -> cmd_busy true
bg_session c_held /bg/heldc eeee5555
HELD_FILE="$(bg_taskfile /bg/heldc eeee5555 held.output)"
sleep 30 > "$HELD_FILE" &
SLEEP_PID=$!
trap 'kill "$SLEEP_PID" 2>/dev/null; rm -rf "$TMP"' EXIT
opened=0
for _ in $(seq 1 200); do
  if [ "$(readlink "/proc/$SLEEP_PID/fd/1" 2>/dev/null)" = "$HELD_FILE" ]; then opened=1; break; fi
done
[ "$opened" = "1" ] || fail "could not establish held-open task fd for cmd_busy"

# closed: a tasks file that exists but nothing holds open -> false
bg_session c_closed /bg/closedc ffff6666
: > "$(bg_taskfile /bg/closedc ffff6666 closed.output)"

bgout="$("$SCRIPT" "$BGROOT")" || fail "cmd_busy run exited non-zero"
echo "$bgout" | jq -e . >/dev/null 2>&1 || fail "cmd_busy output not valid JSON: $bgout"
cb() { echo "$bgout" | jq -r --arg id "local_$1" '.[] | select(.id==$id) | .cmd_busy'; }

[ "$(cb c_held)"   = "true"  ] || fail "cmd_busy held-open file should be busy: $(cb c_held)"
[ "$(cb c_closed)" = "false" ] || fail "cmd_busy closed file should be idle: $(cb c_closed)"

kill "$SLEEP_PID" 2>/dev/null

# ---- non-alphanumeric cwd: paths resolve by id, not a cwd-derived slug --------
# The CLI names a project dir by replacing EVERY non-alphanumeric cwd character
# with "-", not just "/". A cwd with "." or "_" therefore lands in a dir the old
# slug="${cwd//\//-}" never named, so agent_busy / fg_agent_busy / cmd_busy must
# resolve by the conversation's ids instead. Build the project + tasks dirs the
# REAL way (non-alphanumerics -> "-") and assert all three still fire.
NZROOT="$TMP/nz-sessions"
NZDIR="$NZROOT/acct/org"
mkdir -p "$NZDIR"

nz_cwd="/home/u/.config/App_x/ws"
nz_real="${nz_cwd//[^A-Za-z0-9]/-}"     # -> -home-u--config-App-x-ws
nz_id="nzid1234"

# Sanity: the real slug must differ from the old "/"-only slug, or this test
# would not actually exercise the fix.
[ "$nz_real" != "${nz_cwd//\//-}" ] || fail "nz fixture slug does not exercise the bug"

# Turn running (so fg_agent_busy is checked); cwd carries dots and underscores.
cat > "$NZDIR/local_nz.json" <<EOF
{ "sessionId": "local_nz", "title": "nz", "isArchived": false,
  "lastActivityAt": $ag_recent, "cwd": "$nz_cwd",
  "cliSessionId": "$nz_id", "lastAssistantCliSessionId": "$nz_id",
  "postTurnSummaryFor": null, "lastAssistantUuid": "u", "interruptedAwaitingPerson": null }
EOF

# agent_busy: unfinished subagent meta + jsonl newer than the proc start, under
# the REAL-way project dir, with a live process in the proc fixture.
nz_sdir="$CLAUDE_PROJECTS_ROOT/$nz_real/$nz_id/subagents"
mkdir -p "$nz_sdir"
printf '{}\n' > "$nz_sdir/agent-nzx.jsonl"
printf '%s\n' '{"requestShape":"background"}' > "$nz_sdir/agent-nzx.meta.json"
touch -d "$(date -d "@$now_s")" "$nz_sdir/agent-nzx.jsonl"
ag_proc "$nz_id" "$PS"

# fg_agent_busy: a foreground Agent tool_use with no tool_result yet in the
# parent transcript, also under the REAL-way project dir.
cat > "$CLAUDE_PROJECTS_ROOT/$nz_real/$nz_id.jsonl" <<'EOF'
{"type":"user","message":{"content":[{"type":"text","text":"go"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Agent","id":"toolu_nz"}]}}
EOF

# cmd_busy: a held-open output file under the REAL-way tasks dir.
nz_tdir="$CLAUDE_TASKS_ROOT/$nz_real/$nz_id/tasks"
mkdir -p "$nz_tdir"
NZ_HELD="$nz_tdir/held.output"
sleep 30 > "$NZ_HELD" &
NZ_SLEEP_PID=$!
trap 'kill "$SLEEP_PID" "$NZ_SLEEP_PID" 2>/dev/null; rm -rf "$TMP"' EXIT
nz_opened=0
for _ in $(seq 1 200); do
  if [ "$(readlink "/proc/$NZ_SLEEP_PID/fd/1" 2>/dev/null)" = "$NZ_HELD" ]; then nz_opened=1; break; fi
done
[ "$nz_opened" = "1" ] || fail "could not establish held-open task fd for nz cmd_busy"

nzout="$(CLAUDE_PROC_FIXTURE="$PROC_FIX" "$SCRIPT" "$NZROOT")" || fail "nz run exited non-zero"
echo "$nzout" | jq -e . >/dev/null 2>&1 || fail "nz output not valid JSON: $nzout"
nzf() { echo "$nzout" | jq -r --arg f "$1" '.[] | select(.id=="local_nz") | .[$f]'; }

[ "$(nzf agent_busy)"    = "true" ] || fail "nz agent_busy (dotted cwd) should resolve by id: $(nzf agent_busy)"
[ "$(nzf fg_agent_busy)" = "true" ] || fail "nz fg_agent_busy (dotted cwd) should resolve by id: $(nzf fg_agent_busy)"
[ "$(nzf cmd_busy)"      = "true" ] || fail "nz cmd_busy (dotted cwd) should resolve by id: $(nzf cmd_busy)"

kill "$NZ_SLEEP_PID" 2>/dev/null

echo "script tests: ok"
