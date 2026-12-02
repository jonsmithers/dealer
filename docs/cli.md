# `dealer`: scripting a running Dealer

`dealer` drives a running Dealer over a control socket: create panes, tabs, decks and
workspaces, type into them, focus, resize, rename, color, list, and notify.

## Setup

- Inside Dealer, `dealer` is already on `PATH`. Every shell gets `DEALER_SOCKET` (the socket),
  `DEALER_PANE_ID` (its own pane), and `PATH` with the bundle's `Contents/Resources/bin` appended.
- Outside Dealer (another terminal, nvim, launchd jobs), link it somewhere on your `PATH`:

  ```sh
  ln -s /Applications/Dealer.app/Contents/Resources/bin/dealer ~/.local/bin/dealer
  ```

  With no `DEALER_SOCKET` it uses `~/Library/Application Support/Dealer/dealer.sock`, and with no
  `DEALER_PANE_ID` commands act on the focused pane.
- Claude Code in a Dealer pane already knows this CLI: Dealer's bundled plugin gives it a
  `dealer` skill (`Contents/Resources/claude-plugin/dealer/skills/dealer/SKILL.md`). See the
  README's "Claude Code hooks" section.
- `dealer` is the app binary itself (`Dealer list` works too); it runs as a client and never
  launches the app.

## Model

- **Targets** (`-t/--target`, or the argument of `focus`): `pane:N` (or just `N`), `tab:N`, `deck:N`,
  `workspace:N`, `window:N`, `focused`, or `left`/`right`/`up`/`down`: the pane beside the default
  target (your own pane) in that direction, picked as ⌘⌥-arrow would pick it, also across decks and
  in a workspace that isn't showing. `dealer send-text -t right --enter nvim` types into the pane to
  your right; it's an error when there's no pane that way.
  - With no target, a command acts on the pane it runs in (`$DEALER_PANE_ID`), else the focused pane.
  - A pane command given a tab/deck/workspace/window uses the pane that would get focus there.
- **IDs** are stable for an object's lifetime. They survive promote, fold, move to tab, and moves
  between workspaces. They aren't persisted across restarts.
- **Synchronous:** every command replies after the change is applied, so `dealer focus 3; dealer
  identify` already sees pane 3 focused. No polling.
- **Errors:** exit 1 with a message on stderr (unknown ID, bad option value). Exit 2 means a usage
  error, including an option the command doesn't take (`notify --cwd` is an error, not ignored),
  and exit 3 means the socket is unreachable.

## Commands

| command | what it does |
| --- | --- |
| `identify [--caller \| --focused] [--json]` | Prints the caller's and the focused pane (with tab/deck/workspace/window IDs). `--caller`/`--focused` print just that pane ID. |
| `list [--json]` | Prints the tree window → workspace → deck → tab → pane, with IDs, focus, titles and cwd. Each pane also shows its tty, size, foreground process, and every process on its tty with PID, PPID, PGID and full argv. A workspace in a group (#80) shows `[group "NAME"]`; `--json` gives each workspace a `group` object (`id`, `name`, `collapsed`) or `null`. `--json` also gives each pane `agent_state` and a `progress` object (`reporting`, `percent`, `from_claude`, `foreground_pgid`), for working out why a pane's spinner is or isn't showing. A pane with program status records (OSC 7501, see `status`) lists each on a `status` line; `--json` gives each pane a `program_status` array of `{id, state, kind, progress, app, title, msg}` (root record first, `id` `""`; `app` inherited from the nearest ancestor). |
| `find [--process RE] [--title RE] [--cwd DIR] [--after ID \| --next]` | Prints the IDs of matching panes in tree order, one per line. `--process` matches any process's full command line on the pane's tty. `--next` rotates the list to start after the focused pane. |
| `create [pane\|tab\|deck\|workspace]` | Creates the object and prints the new pane's ID (`--json` for all IDs). Options: `--side left\|right\|up\|down`, `--size 12\|30%\|0.3` (rows/columns, a percent, or a fraction), `--cwd` (default: the target pane's cwd), `--command` (runs instead of the shell, as `$SHELL -l -c 'exec CMD'`; the pane closes when it exits), `--title`, `--name` (workspace), `--no-focus`. The login shell reads your profile (`.zprofile`, where `brew shellenv` goes) but not `.zshrc`, so a program whose directory only `.zshrc` puts on `PATH` isn't found when Dealer was opened from the Finder or Dock. For your full interactive environment, create a plain pane and `send-text` the command into its shell. |
| `send-text [--key K]... [--enter] [--paste] [--stdin] [--if-idle] [--] [TEXT...]` | Types text as if typed, in argument order with keys interleaved. Keys: `enter`, `tab`, `esc`, `backspace`, `delete`, `up`/`down`/`left`/`right`, `home`, `end`, `pageup`, `pagedown`, `f1`–`f12`, `space`, and any letter/digit/punctuation with `ctrl+`, `alt+`, `shift+`, `cmd+` (for example `ctrl+c`). `--paste` sends the text as a (bracketed) paste instead. `--if-idle` sends nothing and fails unless the pane's own login shell is in the foreground (at its prompt, not running a program; a `--command` pane never is), so a script can type into a pane it didn't create without reading it first. |
| `read [TARGET] [--scrollback] [--lines N] [--wait RE] [--timeout S]` | Prints a pane's text: the active screen (what the program shows now, also a full-screen one like nvim, wherever you have scrolled), or with `--scrollback` its history as well. Trailing spaces and blank lines are dropped; `--lines N` keeps the last N. `--wait RE` asks again every 0.2 s until the regular expression matches somewhere in the text (`^`/`$` match at lines), then prints it; after `--timeout` seconds (default 10) it prints what's there and exits 1. `send-text` replies once the keys are typed, not when output arrives, so wait for text only the output has: the typed line is on the screen too. `--json` gives `pane`, `text` and `lines`. |
| `focus [TARGET]` | Focuses the target and brings its window, workspace and tab forward, all in one call. |
| `resize [--axis width\|height] (--to 0.3\|30% \| --by +5\|-3\|+10%)` | Moves the divider of the nearest enclosing split (of that axis) of a pane, or of a deck (`-t deck:N`). `--to` sets the target's share. `--by` changes it by cells or percent. |
| `move --edge left\|right\|up\|down` | Makes the pane a full-length strip along that edge of its tab, as Layout › Move to Tab Edge does (#125, kitty's `move_to_screen_edge`). The tab's other panes keep their arrangement beside it, and the strip takes half the tab. A pane already there stays put; the only pane of its tab is an error. To put a pane at a window edge as a deck of its own, use Promote instead. |
| `rename [--tab \| --workspace] [TITLE]` | Names a pane (or its tab or workspace, or `-t tab:N`). An empty title goes back to following the terminal. |
| `color [--tab \| --workspace] COLOR\|none` | Colors a tab or workspace (#9). COLOR is a swatch name (`red`, `orange`, `yellow`, `green`, `teal`, `blue`, `purple`, `pink`, or numbers 1… with a `[colors] palette`), a swatch number, or `#rrggbb`; `none` clears it. A workspace/window target colors the workspace; a pane/tab target colors its tab. `list --json` shows `color` on workspaces and `tab_color` on tabs. |
| `notify [--state unread\|done\|waiting\|failed\|none] [--hold] [--title T] [--body B]` | Marks the pane for attention. The macOS notification shows `--title` (default: the state, e.g. "Finished"), then the pane's title (left out if it's the same), then `--body`. A mark is skipped while you're looking at the pane; `--hold` sets it anyway, as Window › Mark for Later (⌥⌘U) does, and on the focused pane keeps it until you leave the pane and come back. See the README's Attention section. |
| `status STATE [--id ID] [--kind permission\|question\|auth] [--progress N] [--app NAME] [--title T] [--msg M]` | Sets a program status record on the pane, exactly as a program's `OSC 7501` report would (#89; [the spec](https://www.superlogical.com/rex/docs/build/program-status)). STATE is `idle`, `working`, `done`, `blocked`, `error` or `clear` (removes the record `--id` and its children, or every record). Each call replaces its record whole. `--id` is a slash path (`build/test` is a child of `build`; none means the pane's root record), `--kind` is read for `blocked`, `--progress` (0–100) for `working` and `blocked`. `--title`/`--msg` are plain text. `working` spins the pane's tab, `blocked` marks it *waiting*, `done` and `error` mark it *done* and *failed*; `idle` and `clear` lower what records set. `working`/`blocked` records go at the next prompt or when the reporting process exits. A report the spec would discard (too long, bad id) is an error. |
| `close` | Closes a pane or tab without asking. |
| `run [--here] [--split \| --tab] [--size 12\|30%] [--keep] [--quiet] [--focus] [--title T] [--cwd DIR] [--] CMD...` | Runs CMD as a background job next to the caller (see below) and prints the job's pane ID. Routes to the workspace that best fits `$PWD`. One argument is a shell string; several are an argv, each word shell-quoted. |
| `events [--no-snapshot]` | Streams changes as one JSON object per line until Dealer quits or you disconnect (see [Events](#events)). Exits 3 when Dealer ends the stream, so a client knows to reconnect. |
| `diagnose [--leaks]` | Writes a memory diagnostics report to `~/Library/Logs/Dealer/` and prints its path (Help › Capture Memory Diagnostics… does the same). It holds counts and sizes only, no titles, cwds or terminal contents. `--leaks` also runs `leaks`, which is slow, pauses Dealer, and can quote leaked memory. It also says on stderr whether the notification log is on, where it is and how big. See [diagnostics.md](diagnostics.md). |
| `daemon status\|list [--json]` | Asks dealer-daemon, the process that keeps [persistent panes](#persistent-panes-dealer-daemon) running, directly (not the app), so it works while Dealer is closed. `status` prints whether it runs (exit 1 when it doesn't), its pid, socket, protocol and libghostty-vt version, and its pane counts. `list` prints one line per daemon pane: id, the child's pid, grid, attached/detached/exited, the foreground program, cwd and title. |
| `daemon stop [--yes]` | Stops dealer-daemon, which **kills every persistent pane's program** (Dealer's windows lose those panes). While panes run it asks first on a terminal, and without one it refuses unless you pass `--yes`. Does nothing when no daemon runs. |
| `job-done STATUS` | Internal: the tail `run` types into the job's shell. Reports STATUS and exits with it. |
| `agent-session [AGENT ID [--transcript PATH] \| --end AGENT ID]` | The coding-agent session a pane is running, which Dealer resumes when it restores the session at launch (#93, `[agent] restore_sessions`). The bundled Claude Code plugin calls it: `SessionStart` records `claude ID` with its transcript (replacing any earlier one: startup, `/resume`, `/clear` and compaction all report), `SessionEnd` calls `--end claude ID`, which forgets it only while it is still that ID. AGENT is `claude`; ID is the session's id (letters, digits, `-`, `_`, `.`). With no arguments it prints the pane's session (`claude ID`), or nothing. `list --json` shows it as each pane's `agent_session` (`{agent, id, transcript}` or `null`). |

## Recipes

### Background jobs: `dealer run` (replaces `b` / `b_str`)

```zsh
b() { dealer run -- "$@"; }               # b make test: notify and close on success
b_str() { dealer run --quiet -- "$@"; }   # same, without the "done" mark on success
```

**Quoting rule.** Use `"$@"`, not `"$*"`.
- **Several arguments are an argv.** Each word is shell-quoted, so what your shell already parsed
  arrives intact: `b open ~/Desktop/Screenshot\ 2024-12-10\ at\ 3.52.12\ PM.png`, or
  `b grep -r '$HOME' '*.md'`.
- **One argument is a shell string,** used as is, so pipelines, `&&` and redirections work:
  `b 'make && make test'`, `b 'git log | head'`.
- **The catch:** a single word that should stay one word despite containing spaces (`b "my script.sh"`)
  is treated as a shell string and splits. Give it a second argument, or quote it inside the string:
  `b "'my script.sh'"`.

`dealer run` does the whole job in one synchronous call:

- **Where (route by cwd):** in the workspace that best fits `$PWD`. That's the one with a pane
  whose current directory is the deepest one containing `$PWD`.
  - On ties it prefers your own workspace, then your own pane.
  - The job goes beside that best-fit pane, even in a background workspace.
  - If no pane's directory contains `$PWD`, Dealer creates a workspace named after the directory,
    with the job as its only pane. On success it closes, workspace and all.
  - Which of the three happened is logged on stderr, for example
    `dealer run: re-using workspace 3 "api", whose pane in ~/git/api owns ~/git/api/src more deeply than this one`.
  - `--here` (or `-t TARGET`) skips routing and runs next to your own pane (or the target).
  - The match uses each pane's directory as its shell reports it (OSC 7, which needs shell
    integration), falling back to the foreground process's cwd. Workspaces have no root directory
    of their own.
- **Placement:** by default a split below the chosen pane, 12 rows tall. With
  `[jobs] placement = "tab"` (or `--tab`) it's a background tab right after that pane's tab. The
  split height comes from `[jobs] size` or `--size`. Focus never moves, unless you pass `--focus`.
- **Title:** the job *pane* is titled `RUN <cmd>`, which changes to `FAILED (status) <cmd>` (or
  `DONE <cmd>` with `--keep`). Tabs are never retitled; a `--tab` job's tab button just shows its
  only pane's title.
- **Running:** the command is typed into a normal interactive shell, so aliases, functions and
  your rc environment work, followed by a tail that reports the exit status:

  ```
   make test; "$DEALER_CLI" job-done $?
  ```

  The leading space keeps the line out of history if you `setopt HIST_IGNORE_SPACE` (zsh) or
  set `HISTCONTROL=ignorespace` (bash).
  `job-done` exits with the job's own status, so a kept success isn't marked failed by
  `[attention] failed_commands`.
- **Success:** the job pane is retitled `DONE <cmd>` and gets the *done* mark (a blue outline by
  default, like *waiting*; `[attention] done = "dot"` makes it a muted dot), plus a macOS
  notification when Dealer isn't in front. It lingers for `[jobs] linger` seconds (default 5; `0`
  closes it at once), then Dealer closes it itself (the shell never exits on its own; ghostty would
  keep a shell that exits within 250 ms of starting open as "abnormal"). Focusing or typing in it
  doesn't keep it; with `[jobs] close_on_success = false` or `--keep` it stays. The pane you ran
  `dealer run` from is never marked, on success or failure. A mark is skipped on a pane you're
  looking at. `--quiet` skips the mark and notification.
- **The notification** has two lines: `✓ <cmd>` (or `✗ <cmd>` on failure), then the job's
  workspace name. The exit status shows in the pane's title.
- **Failure:** the pane stays open at a prompt, so you can inspect and rerun. It's marked
  *failed* (a red ring and outline, #29), so ⌘⇧U (Jump to Next Unread) goes straight to it, ahead
  of anything merely waiting.
- If Dealer can't be reached when the job ends (it was restarted, say), the pane just stays open.
  A job in a pane that keeps running while Dealer is closed (`[sessions] keep_panes_running`) is
  the exception: its outcome is kept and shown when Dealer reopens (see "While Dealer is closed").

Shells: zsh, bash and other POSIX shells. fish doesn't have `$?`; use
`dealer create --no-focus` + `send-text` with your own tail there.

### `focus-nvim`: cycle through every pane running nvim

```sh
focus-nvim() {
  local id
  id=$(dealer find --process '(^|/)n?vim( |$)' --next | head -n1)
  [ -n "$id" ] && dealer focus "$id"
}
```

`find` searches all windows, workspaces, decks and tabs, in tree order. `--next` starts the list
just after the focused pane, so repeated calls cycle through the matches. `focus` switches
workspace and tab and raises the window in the same call.

### Route by cwd

`dealer run` routes by cwd on its own (see Background jobs above). To place something other than
a job the same way, use `dealer list --json`: every pane has a `cwd`.

## Events

`dealer events` follows Dealer instead of polling `list --json`. It prints newline-delimited JSON on
stdout until you disconnect, or until Dealer quits or restarts: then it exits 3 (as for an
unreachable socket), the signal to reconnect and start from a new snapshot. Every line has an
`event` and a `seq` that counts up by one per event for the life of Dealer.

By default the first line is a `snapshot`: exactly `list --json`'s result plus `event` and `seq`.
Events with a higher `seq` come after it and nothing happened in between, because Dealer registers
the subscriber and takes the snapshot in one step on its main thread. `--no-snapshot` skips it.
Over the raw socket, send `{"cmd":"events","args":{"snapshot":false}}`; the reply
`{"ok":true,"result":{"stream":"events"}}` is followed by the stream (`dealer events` consumes it).

| event | fields |
| --- | --- |
| `snapshot` | `windows`, `focused`: as `list --json` |
| `pane-created` | `pane`, `location`, `describe` |
| `pane-changed` | `pane`, `location`, `changed` (field names), `describe` |
| `pane-moved` | `pane`, `from`, `to`: `location` objects, when its tab, deck, workspace or window changed |
| `pane-closed` | `pane`, `location` (where it was) |
| `workspace-created`, `workspace-renamed` | `workspace`, `window`, `name`, `custom_name` |
| `workspace-closed` | `workspace`, `window` |
| `workspace-activated` | `window`, `workspace` |
| `focus-changed` | `pane` (or `null`), `previous` |
| `attention` | `pane`, `state` (unread, done, waiting, failed), `source` (`bell`, `notify`, `claude:stop`, ...), `title`, `body` |

`location` is `{pane, tab, deck, workspace, window}`. `describe` is the pane's object from
`list --json`, in full, taken when the event is sent, so there is no need to list again.
`pane-changed` fires when any of these change: `title`, `custom_title`, `focused`,
`workspace_focus`, `visible`, `agent_state`, `agent_session`, `progress`, `program_status` (sub-agent
records with an `id` included), `foreground` and `processes`, `cwd`, `columns`, `rows`.

Dealer compares its state every 0.1 s while anyone is subscribed (the process table every
second), so a burst of changes inside one interval, such as spinner title frames, is one event
carrying the last state, and never loses the final one. A pane that appears and changes within an
interval is just `pane-created`. `attention` events are sent when the mark is raised (not when
skipped because you're looking at the pane), and don't wait for a scan. Dealer never blocks on a
slow reader: it buffers up to 8 MB per subscriber, then closes that connection (reconnect and
re-list). A subscriber that disconnects is dropped at the next scan.

```
{"event":"snapshot","seq":0,"focused":3,"windows":[...]}
{"event":"pane-created","seq":1,"pane":7,"location":{"pane":7,"tab":5,"deck":4,"workspace":2,"window":1},"describe":{...}}
{"event":"pane-changed","seq":2,"pane":7,"changed":["title"],"location":{...},"describe":{...}}
{"event":"attention","seq":3,"pane":7,"state":"done","source":"notify","title":"Finished","body":"ok"}
```

## While Dealer is closed

With `[sessions] keep_panes_running` (#115), a pane's programs keep running in dealer-daemon
after you quit, and Claude Code's hooks and `dealer run` jobs still call `dealer`. When Dealer's
socket isn't answering, three commands from such a pane go to the pane's daemon instead, which
keeps them in memory (never on disk) until Dealer reattaches the pane (#116):

| Command | Shown on reopening as |
| --- | --- |
| `notify` (no `-t`) | the mark, as if sent then (the hooks' *waiting*, *done*, *failed*) |
| `agent-session AGENT ID …` / `--end` | the pane's session, for the next restore's resume |
| `job-done STATUS` | a success closes the job pane at once (it's past `[jobs] linger`); a failure stays, marked *failed* and titled `FAILED (status)` |

They exit 0 (`job-done`: with the job's status), as if Dealer had answered. Everything else, and
these from a pane that doesn't keep running (no `DEALER_DAEMON_SOCKET` in its environment) or
with `-t`, fails as before with exit 3. The CLI never starts a daemon, and it sends the daemon
nothing else: no input, no new panes.

The daemon also notes what the pane's program did meanwhile: bells (*unread*), OSC 9/777
notifications (*unread*, with their text in the notification log), and the last OSC 9;4 progress
and OSC 7501 status, which show as the usual working marks.

**No macOS notifications while Dealer is closed**: the daemon has no bundle identity, and on
reopening, old events only set marks (a burst of banners at launch would be noise). With
`[notifications] log = true` the log records each one, as `away:` events.
## Persistent panes (dealer-daemon)

With `[sessions] keep_panes_running = true`, each new pane's program runs in `dealer-daemon`,
which Dealer starts on demand and which outlives the app (see the README). `dealer daemon`
talks to it directly over its socket in `~/Library/Application Support/Dealer/daemon/`
(`DEALER_DAEMON_DIR` replaces the directory, for tests), never through the app. Since #118 each
generation (protocol, Ghostty commit, runtime patch) has its own daemon there, so after an update
an older build's may still serve its panes: `status` and `list` show every one, and `stop` stops
them all. A socket left by a daemon that died (nothing listens, its lock is free and its pid gone)
is removed as `status`, `list` or `stop` passes it, with a note on stderr.

```sh
$ dealer daemon status
dealer-daemon: running
  pid: 4242
  socket: ~/Library/Application Support/Dealer/daemon/daemon-1a2b3c4d5e.sock
  generation: p1-83fb95624b04-dealer.2 (this build's)
  protocol: 1
  libghostty-vt: 0.1.0-dealer.2+83fb95624b04
  panes: 3 (3 running, 0 exited; 2 attached)
  …
$ dealer daemon stop          # asks, since panes run
$ dealer daemon stop --yes    # for scripts
```

- **Hidden panes are placeholders until shown (#117).** After a relaunch, a daemon pane in a
  workspace or tab that isn't on screen isn't attached yet: it shows the daemon's title, cwd and
  marks, and its close question works from the daemon's state. It attaches (snapshot, then live
  output) the first time it's shown. In `list --json` such a pane has `"placeholder": true`, and
  its `columns`, `rows`, `tty` and processes come from the daemon. `send-text`, `read` and `run`
  on a placeholder attach it first, so they work as on any pane. A placeholder with something
  waiting from while Dealer was closed (see above) attaches at launch, still hidden, so its marks show.

## Protocol

The socket is `~/Library/Application Support/Dealer/dealer.sock`, mode 0600, and only
same-user peers are accepted. The protocol is one JSON object per line in each direction:

```
→ {"cmd":"create","caller":12,"args":{"type":"pane","side":"down","size":"12","focus":false}}
← {"ok":true,"result":{"pane":13,"tab":4,"deck":2,"workspace":1,"window":1}}
← {"ok":false,"error":"no pane 99"}
```

`args` mirror the CLI flags (`target`, `side`, `size`, `cwd`, `command`, `title`, `focus`, `items`
for send-text, `to`/`by`/`axis` for resize, and so on). See `Sources/Dealer/ControlHandler.swift`.

## Gaps

- Process info comes from `ghostty_surface_foreground_pid` and `ghostty_surface_tty_name`. The
  process list is everything on the pane's tty, read via sysctl. ghostty doesn't expose the
  shell's own PID, so it isn't reported separately; it's one of the listed processes.
- `cwd` is the shell-reported directory (OSC 7, which needs shell integration). Without it,
  `cwd` falls back to the foreground process's cwd.
- There is no `create window` yet.
- `events` finds changes by scanning, not by hooks: a change shorter than 0.1 s that reverts is not reported, and `pane-moved` needs a scan between the old and new place (a pane closed and a new one opened in the same interval is a close and a create).
- `status` records set from the CLI are tied to the process that's in the pane's foreground at the
  time, like a program's own: if that's the shell, `working`/`blocked` last until the next prompt.
