# Claude sessions for Omarchy

`Super + .` opens a centered overlay of your recent Claude Code conversations
(from the Claude desktop app), each with a status dot, plus your weekly usage
bars at the bottom. Give this file to Claude Code on an Omarchy system to
install it.

## What it does

- A centered card, about 40% of the screen wide, fitted to its content, in the
  style of the Omarchy menus.
- One row per conversation active in the last 24 hours, newest first: a status
  indicator (an orange ring-on-track spinner while the conversation is busy, a
  solid green dot while idle) and the title. A conversation counts as busy when
  ANY of these holds: its own turn is mid-stream, a background subagent of it is
  still running, a foreground agent it launched in the running turn has not
  returned yet, or one of its long-running commands is still going.
- Under each title, a thin context-usage bar in the same style as the footer
  usage bars, showing how much of that conversation's context window is in use.
  Its fill turns red at 90% or more used (10% or less remaining). A conversation
  with no readable transcript shows no bar.
- Type to filter by title. `Backspace` removes text. `Escape` clears the search,
  then closes the overlay.
- `Up` / `Down` move, `Enter` or a double click opens that conversation in the
  Claude desktop app, a single click selects.
- A footer shows the weekly usage bars read from `~/.cache/claude-usage/api.json`
  (label, percent, a progress bar, and the reset countdown). The footer hides
  itself when that file is missing.

## How it reads the data

- Conversations: one JSON file per conversation under
  `~/.config/Claude/claude-code-sessions/<account>/<org>/local_<uuid>.json`. The
  helper script `claude-sessions-list` (bash + jq) globs both id levels, keeps
  non-archived files whose `lastActivityAt` is within 24 hours, and prints a
  single JSON array, newest first. Unreadable or partial files are skipped.
- Context usage: for each conversation, the helper reads its CLI transcript at
  `~/.claude/projects/*/<transcript-id>.jsonl` (transcript id taken from the
  session's `lastAssistantCliSessionId`, else `cliSessionId`). From the last
  non-sidechain assistant line it sums `input_tokens`, `cache_creation_input_tokens`
  and `cache_read_input_tokens` as `ctx_used`, and derives the window size
  (`ctx_size`) from the model. Results are cached by transcript mtime+size under
  `~/.cache/claude-sessions/` so the per-second refresh stays cheap. Missing
  values are reported as null (no bar). The transcripts root is overridable with
  `CLAUDE_PROJECTS_ROOT`.
- Busy status: the helper emits a `busy` flag per conversation plus its four
  components (for debugging). `busy` is true when ANY component is:
  - `turn_busy`: the conversation's own main turn is mid-stream, decided from the
    session JSON (`postTurnSummaryFor` differs from `lastAssistantUuid`, a null
    counting as different) with `interruptedAwaitingPerson` null.
  - `agent_busy`: a background subagent is still running, with no time window.
    There is a live Claude CLI process serving the conversation, matched first by
    its `CLAUDE_CODE_HOST_SESSION_ID` (from `/proc/<pid>/environ`, equal to the
    conversation's `sessionId`) and otherwise by its `--resume` id (from
    `/proc/<pid>/cmdline`) being one of the conversation's ids. The host-id match
    is needed because the app hands conversations to pre-started spare processes
    launched with `--await-claim` and no `--resume`. Plus an unfinished
    `agent-*.meta.json` under `~/.claude/projects/<slug>/<id>/subagents/` whose
    `agent-*.jsonl` was touched after that process started (ghost guard) and whose
    latest task-notification is not a `was stopped by` it never resumed from (kill
    guard).
  - `fg_agent_busy`: a foreground `Agent` tool_use in the running turn has no
    matching `tool_result` yet (only checked while `turn_busy`).
  - `cmd_busy`: a long-running command still holds an output file open under
    `/tmp/claude-$(id -u)/<slug>/<id>/tasks/` (one `/proc/<pid>/fd` sweep).

  `<slug>` is the session cwd with every `/` replaced by `-`; a conversation's
  ids are its `cliSessionId`, `lastAssistantCliSessionId` and
  `priorCliSessionIds`. Transcript bodies are never read wholesale. The /proc
  sweep is overridable with `CLAUDE_PROC_FIXTURE` (a file of `resume_id
  start_epoch` lines) and `CLAUDE_HOST_FIXTURE` (a file of `host_id start_epoch`
  lines), both test only, and the tasks root with `CLAUDE_TASKS_ROOT`.
- Usage: `~/.cache/claude-usage/api.json`, watched for changes.

## Instructions for Claude

Do the steps in sequence. Do not change files in `/usr/share/omarchy`.

### Step 1: Check the requirements

```
omarchy version
quickshell --version
jq --version
test -f ~/.config/hypr/bindings.lua && echo "bindings.lua present"
```

- Built on Omarchy 4.5.0 with Quickshell 0.3.2 and the Hyprland Lua
  configuration. `jq` is required by the helper script. On an older version, tell
  the user to run `omarchy update` first.

### Step 2: Copy the plugin

Copy this folder (the folder that contains this file) to
`~/.config/omarchy/plugins/claude-sessions/`. The folder must contain
`manifest.json`, `ClaudeSessions.qml`, `ClaudeSessionsModel.js` and the
executable `claude-sessions-list` at its top level.

```
chmod +x ~/.config/omarchy/plugins/claude-sessions/claude-sessions-list
```

### Step 3: Run the tests

```
node ~/.config/omarchy/plugins/claude-sessions/tests/model.test.js
bash ~/.config/omarchy/plugins/claude-sessions/tests/script.test.sh
```

They must print `model tests: ok` and `script tests: ok`. If `node` is not
installed, skip the first and tell the user.

### Step 4: Enable the plugin

```
omarchy-shell shell rescanPlugins
omarchy-shell shell setPluginEnabled local.claude-sessions true
```

The second command must print `ok`. Check that
`jq '.plugins' ~/.config/omarchy/shell.json` contains `local.claude-sessions`.

### Step 5: Add the binding

`Super + .` is unbound by default. Confirm it is free first:

```
omarchy menu keybindings --print | grep -i "SUPER + PERIOD"
```

Back up the file, then add these lines at the end of
`~/.config/hypr/bindings.lua`:

```lua
-- Claude sessions plugin (~/.config/omarchy/plugins/claude-sessions).
o.bind("SUPER + PERIOD", "Claude sessions", { panel = "local.claude-sessions" })
```

Then:

```
hyprctl reload
hyprctl configerrors
```

`hyprctl configerrors` must print nothing.

### Step 6: Restart the shell

```
omarchy restart shell
```

The bar restarts. After a QML change, always restart the shell. The automatic
plugin reload can keep the old version.

### Step 7: Check the result

```
omarchy-shell shell toggle local.claude-sessions '{}'
journalctl --user --since "-30 sec" -o cat | grep -i claude-sessions | grep -v DEBUG
```

- The overlay must show on the screen. Run the toggle command again to close it.
- A benign `qmlscanner` warning about the plugin being "outside of the config
  folder" is acceptable. Any other error is a defect: report it to the user.

Then tell the user to press `Super + .` and test search, the arrow keys, a
double click and `Enter`.

### Remove

1. Delete the two lines from `~/.config/hypr/bindings.lua` and run
   `hyprctl reload`.
2. Run `omarchy-shell shell setPluginEnabled local.claude-sessions false`.
3. Run `rm -r ~/.config/omarchy/plugins/claude-sessions`.
4. Run `omarchy restart shell`.
