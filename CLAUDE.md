# Dealer

macOS terminal: Swift/AppKit shell around **libghostty** (Ghostty's embedding C API, `ghostty.h`),
implementing the "Panes and Decks" layout. The design spec is `~/Downloads/Panes and Decks.html`;
use its vocabulary (pane, deck, promote, fold, move to tab), not "split with/without tabs".
The GitHub repo is `jonsmithers/dealer`.

## Building

- `vendor/GhosttyKit.xcframework` is git-ignored and required. Produce it with
  `scripts/build-ghosttykit.sh`, which finds the Ghostty checkout via `--ghostty`/`$GHOSTTY_SRC`,
  then a sibling `../ghostty` (of the main checkout too, so it works from worktrees), then a prompt.
  A new git worktree doesn't have the framework; symlink `vendor/GhosttyKit.xcframework` from the
  main checkout instead of rebuilding.
- **On the `server` branch (persistent panes, #107; a temporary note until the user merges
  `server` into `master`):** `vendor/` lives in the integration worktree, `dealer-wt/server/vendor`,
  not the main checkout (which stays on `master` with its own `vendor/`). It holds
  `GhosttyKit.xcframework`, `GhosttyVt.xcframework` and `ghostty-resources`, built there with
  `scripts/build-ghosttykit.sh --out ~/git/dealer-wt/server/vendor` (pass `--ghostty` a
  `git clone --shared` at the pin if your checkout isn't at it). A new worktree off `server`
  symlinks all three from there:
  `mkdir -p vendor && for f in GhosttyKit.xcframework GhosttyVt.xcframework ghostty-resources; do ln -sfn ~/git/dealer-wt/server/vendor/$f vendor/$f; done`.
- The same run writes `vendor/ghostty-resources/{ghostty,terminfo}` (shell integration, themes,
  terminfo; ~2.5 MB, git-ignored) plus a `ghostty-commit` stamp, from a fresh install prefix (#41).
  `bundle.sh` copies them into `Contents/Resources` (it warns and bundles without them if missing),
  with `Resources/THIRD-PARTY-NOTICES.txt` (Ghostty and iTerm2-Color-Schemes, both MIT).
  `check-ghostty.sh` checks the stamp against the pin. Worktrees don't need a link: the self-test
  also looks in the main checkout's `vendor/`. The script's `rm` of a symlinked framework only removes the
  link, but pass `--out <tmp>` when testing it, and use `--dry-run` to avoid a slow zig build.
- **Ghostty is pinned** in `scripts/ghostty.version`, and the script refuses other commits unless
  you pass `--any-version`. `ghostty.h` is Ghostty's internal API and breaks without notice. For
  example, the bump to b1d9492cf (#43) changed the clipboard callbacks and
  `ghostty_surface_complete_clipboard_request` to MIME-based payloads (`GhosttyClipboard.swift`).
  Never move the user's Ghostty checkout yourself;
  for a different commit, use a `git clone --shared` into a temp dir. To bump the pin, rebuild, fix
  the drift, update the hash in **both** `scripts/ghostty.version` and
  `GhosttyVersion.pinnedCommit`, and run the self-test.
- **The pin is enforced on the vendored framework (#35)**, read from the version string Ghostty's
  build embeds (`ghostty_info()` at runtime, `grep -a` in `scripts/check-ghostty.sh`), not a stamp.
  Three layers: `bundle.sh` runs `check-ghostty.sh` and refuses to bundle a mismatch
  (`GHOSTTY_ANY_VERSION=1` overrides); the self-test fails on a mismatch, so merges do too, and it
  checks that `GhosttyVersion.pinnedCommit` equals `scripts/ghostty.version` (reading the file from the
  source tree via `#filePath`); and at launch the app logs the mismatch and shows a dismissible red
  banner (`GhosttyVersionBannerView`) in all build configs. A library built without git metadata
  records no commit and only gets a warning. `build-ghosttykit.sh` always passes
  `-Dversion-string=X.Y.Z-<marker>+<hash12>` (`1.4.0-dealer.2+83fb95624b04`; #85, #89, #113).
- **Dealer carries a runtime patch to Ghostty (#89)**, `scripts/ghostty-build/<pin12>.runtime.patch`:
  OSC 7501 (program status) reaches `ghostty.h` as `GHOSTTY_ACTION_PROGRAM_STATUS` (the last tag,
  so the ABI is unchanged), and libghostty answers its support query. The script applies it in its
  temp clone, even with `--no-patch`, and stamps the marker from `scripts/ghostty-build/runtime.version`.
  All three pin layers require the marker (`GhosttyVersion.runtimeMarker`, which the self-test
  compares with the file), so a stock library at the pinned commit counts as a mismatch. Change the
  patch → bump the marker in both places → rebuild `vendor/`. Details and removal:
  `scripts/ghostty-build/README.md`, "Runtime patch".
  - **Since `dealer.2` (#113) it also carries remote surfaces** for persistent panes: a termio
    backend with no pty (`io_mode`, `io_write_cb`/`io_resize_cb`, `ghostty_surface_io_feed`,
    `_io_exited`, `_io_set_process_info`), `initial_snapshot` (GHOSTSNP), and
    `ghostty_surface_launch_plan`. `ghostty_surface_config_s` grew at its end, so Swift must always
    build against the header vendored with the library it links. Swift side: `RemoteSurfaceIO`,
    `LaunchPlan` (see `Sources/Dealer/CLAUDE.md`); tests: `DEALER_SELFTEST_ONLY='remote surface:'`.
  - To check by hand without touching `vendor/`, run `scripts/check-ghostty.sh <path/to/X.xcframework …>`
    (no argument: both frameworks in `vendor/`).
    The script only greps the `.a`, so a temp dir holding a small fake `*/libghostty*.a` with a
    `1.4.0-dealer.1+<hash>` string (`0.1.0-dealer.1+<hash>` in a `GhosttyVt.xcframework`) is
    enough to fake a mismatch.
- **libghostty-vt (#110, #112)** is `vendor/GhosttyVt.xcframework`, for `dealer-daemon` only.
  `build-ghosttykit.sh` builds it in the same patched temp clone as GhosttyKit, as a second
  `zig build -Demit-lib-vt=true -Demit-xcframework=false` (the `false` must be explicit, or it
  builds through `xcodebuild` when Xcode is installed) under `DEVELOPER_DIR` = the Command Line
  Tools, stamped `-Dlib-version-string=0.1.0-<marker>+<hash12>` (`0.1.0` is `lib_version` in
  Ghostty's `build.zig`), and wraps the `.a` and `include/ghostty` itself. The pin layers cover it:
  `check-ghostty.sh` (so `bundle.sh`) checks both frameworks, and the self-test runs
  `.build/<cfg>/dealer-daemon version` (vt's `ghostty_build_info`) and checks its line. The
  banner is GhosttyKit's only: the app never links vt.
  - **GhosttyKit and vt clash** (duplicate UBSan symbols at link time, redefined `GHOSTTY_KEY_*`
    in C), so no target links both: the app has GhosttyKit, `DealerDaemon` GhosttyVt, and
    `DealerDaemonProtocol` (what both share) neither.
  - **Module maps sit in `Headers/<Module>/module.modulemap`**, which the script writes: SwiftPM
    copies every binary target's `Headers/` into one `include/`, so two top-level maps collide
    ("Multiple commands produce …/include/module.modulemap"). GhosttyKit's says
    `header "../ghostty.h"`, not `umbrella header` (an umbrella claims the shared `include/`).
- **No Xcode needed (#42):** building `vendor/` needs zig 0.17 and the Command Line Tools only; full
  Xcode is needed just to regenerate the shader library when Ghostty's shaders change. How it works,
  pin bumps and removal: `scripts/ghostty-build/README.md`.
- The pin is the **v1.4.0** tag (83fb95624, #85), which needs **zig 0.17** (Homebrew's default `zig`;
  earlier pins needed `brew install zig@0.16`). The script reads
  `minimum_zig_version` from the checkout's `build.zig.zon` and prefers
  `/opt/homebrew/opt/zig@<ver>/bin/zig`, then `zig` on `PATH`.
- **libghostty snapshots the process environment at `ghostty_init`** (zig's `std.process.Environ` since 0.16,
  #43). It builds every child shell's environment, and finds `$XDG_CONFIG_HOME/ghostty`, from that
  snapshot, so a later `setenv` is invisible to it. Worse, the snapshot points into libc's `environ`
  array, which `setenv` may reallocate. So **never `setenv`/`unsetenv` after `ghostty_init`**: do it
  before `GhosttyRuntime.start()` (as `InheritedEnvironment`, `GhosttyResources` and
  `ControlServer.start()` do), pass per-pane variables through `Pane.childEnvironment`, and in the
  self-test use `GhosttyRuntime.configFileOverride` rather than a runtime `XDG_CONFIG_HOME`.
- `swift build` compiles the code (`Dealer` and `dealer-daemon`); `scripts/bundle.sh [debug|release]`
  produces `build/Dealer.app`, with the daemon at `Contents/MacOS/dealer-daemon`.
- **Signing (#112):** `bundle.sh` signs ad-hoc unless `DEALER_CODESIGN_IDENTITY` names a
  code-signing identity in your keychain (a SHA-1 or a substring of its name; it checks before
  building and fails clearly when none matches). Inner code first: the daemon with hardened
  runtime (`--options runtime`, identifier `dev.smithers.dealer.daemon`), then the bundle as
  before. A real identity is what lets #114's peer check pin a certificate. Without a Developer
  ID, make a self-signed one once: Keychain Access › Certificate Assistant › Create a
  Certificate…, a name such as "Dealer Local", Identity Type "Self Signed Root", Certificate
  Type "Code Signing". Then `security find-identity -p codesigning` lists it, and
  `DEALER_CODESIGN_IDENTITY="Dealer Local" scripts/bundle.sh` uses it (the first signing may ask
  for keychain access; "Always Allow"). Check with `codesign -dv --verbose=2 build/Dealer.app`.
- **Scripts report their progress with OSC 7501 (#89)** through `scripts/lib/program-status.sh`
  (sourced; POSIX sh and zsh): `build-ghosttykit.sh` (app `dealer-build`), `bundle.sh`
  (`dealer-bundle`) and `record-demo.sh` (`dealer-demo`) show `working` per phase on the pane's
  tab and end in `done`, or `error` from their EXIT trap on any failure or ⌃C. Reports go to
  `/dev/tty` only (never stdout), and nothing is written without a terminal, under `CI`, or with
  `DEALER_PROGRAM_STATUS=0`. Quick scripts (`check-ghostty.sh`, icons) don't report: a nested one
  would replace its caller's record. Keep each script's own `id`, and in the helper write
  `${var}:key`, never `$var:key` (zsh reads `:a`/`:t` as modifiers).

## Running

- `scripts/bundle.sh && open build/Dealer.app` is the real app. Only the bundle has
  `dealer` on `PATH` in its panes (`Contents/Resources/bin`, appended by `Pane.childEnvironment`)
  and macOS notifications (`UNUserNotificationCenter` needs a bundle identifier).
- `.build/debug/Dealer` runs unbundled: no notifications, no `dealer` on `PATH` (use
  `.build/debug/Dealer <subcommand>` as the CLI instead).
- Any normal launch, bundled or not, restores and overwrites the user's session (see below).
  To poke at the UI safely, run `DEALER_SELFTEST=1 .build/debug/Dealer`.

## Persistent panes (dealer-daemon)

Opt-in, `[sessions] keep_panes_running` (#107; on by default is #119, the user's call). Quitting
(⌘Q) detaches: the programs keep running. Closing a pane, tab, workspace or window kills them,
with the usual close questions. A reboot ends them; their panes come back as fresh shells.
Invariants: `Sources/Dealer/CLAUDE.md`, "Persistent panes"; the wire format:
`docs/daemon-protocol.md`.

- **Architecture.** `dealer-daemon` (Sources/DealerDaemon, links libghostty-vt) owns each pane's
  pty and child, and a headless Ghostty terminal it feeds as output arrives, attached or not; it
  answers the program's terminal queries itself. The app's surface for such a pane is a *remote*
  surface (runtime patch `dealer.2`, `RemoteSurfaceIO`): no pty, raw output in, input and resizes
  out. Attaching = a GHOSTSNP snapshot (the surface is created from it, #109), then raw output and
  events, on one Unix-socket connection per pane, plus one control connection
  (`DealerDaemonProtocol`, shared by both binaries). The app spawns the daemon on demand in its
  own session (not a LaunchAgent) and reaps it if it exits first. No network port, ever.
- **Generations (#118):** one daemon per (protocol version, Ghostty commit, runtime marker), token
  `p1-83fb95624b04-dealer.2` (`dealer-daemon generation` prints it), all in one directory:
  `daemon-<10 hex of sha256(token)>.sock/.lock` (the lock holds token + pid), one shared
  `pane-ids` counter under `pane-ids.lock`. They talk at the highest shared protocol (else REJECT
  `protocol`); snapshots only between the same commit + marker (`readsSnapshots`), else `attach`
  with `format: "vt"` (libghostty-vt's VT formatter). New panes only go to the app's own
  generation; an old daemon exits after its last pane. **Frozen** ("Stability" in the protocol
  doc): HELLO/WELCOME/REJECT, skipping unknown frame kinds and EVENT types, `unknown_op`, the file
  naming, protocol 1's VT attach. Additive changes never bump the version; opt-in features go in
  WELCOME `capabilities`. **Never add a second pin to test it:** pose as another build with the
  daemon's `--test-version-string`/`--test-protocol-versions` and the app's
  `PersistentPanes.versions`/`versionString`.
- **While Dealer is closed (#116):** `dealer notify`, `agent-session` and `job-done` from a daemon
  pane (no `-t`) go to the pane's daemon when the app's socket doesn't answer (`CLIFallback`, via
  the pane's `DEALER_DAEMON_SOCKET`), kept in daemon memory (`journal` op), and replayed on attach
  by `AwayReplay` through `ControlHandler.handle`. The daemon also counts bells and keeps OSC
  9/777 texts; the attach reply's `away` carries them with the current 9;4 progress and 7501
  records. The CLI never starts a daemon and never sends input, spawn or attach. No macOS
  notification for replayed events (`AwayReplay.active`); the notification log has them as
  `away:` events. Daemon job panes keep their `dealer run` job in session.json (`PaneSnapshot.job`):
  one that succeeded while closed closes on attach, a failed one stays failed.
- **Lazy attach (#117):** after a relaunch only the panes on screen attach; hidden ones (other
  workspaces, background tabs, Recovered) are placeholders with no ghostty surface until first
  shown, answering title, cwd, marks, busy and process info from the daemon's `list`. A hidden
  pane with journal entries waiting (`DaemonPaneInfo.pending`) attaches at once, still hidden, so
  its marks show. Measured on #117 (20 panes, 10 hidden, 30k lines of scrollback each): the app
  at 182 MB lazy vs 200 MB eager, the daemon at 14 MB (it compresses idle scrollback).
- **Terminal contents and plans' environments never go to disk or a log** (the daemon's log is
  lifecycle lines only; the journal is memory only). `dealer diagnose` reports counts, never titles,
  cwds or env.
- **Debugging recipe, on your own instances only:**
  - A normal launch with the setting on starts or joins the user's real daemon. Use temp
    `DEALER_DAEMON_DIR`, `DEALER_SESSION_FILE` and `XDG_CONFIG_HOME` (with
    `[sessions]\nkeep_panes_running = true` in its `dealer/settings.toml`), and always point the
    CLI at your instance's own socket (`DEALER_SOCKET`, found with `lsof -a -p <pid> -U`).
    `scripts/test-persist-relaunch.sh` does all that for a real ⌘Q-path quit and relaunch (~20 s;
    it removes the default `dealer.sock` it may have taken when no Dealer of the user's was running).
  - The daemon outlives the app by design. Find yours with `lsof -t "$DIR"/daemon-*.lock` (or
    `DEALER_DAEMON_DIR="$DIR" dealer daemon status`) and kill it by that pid; SIGTERM ends it and
    its panes' shells. Check `ps -p` afterwards.
  - **`dealer daemon stop` only with `DEALER_DAEMON_DIR` set to a temp dir**: without it, it stops
    the user's daemon and kills every persistent pane of theirs.
  - `DEALER_DAEMON_SOCKET` is per pane (daemon plans only; the app unsets it at launch), so a
    Dealer started from a daemon pane can't journal into the user's daemon. To test the CLI
    fallback by hand, set it to your temp daemon's socket.
  - For protocol work, run `.build/debug/dealer-daemon serve --dir <tmp>/d --idle-exit 60` yourself.
    Self-test daemons use `DaemonPaths.temporary()` and `--exit-with-client` (closing the
    connection ends the daemon and its shells; reap it, it's your child);
    `DEALER_SELFTEST_DAEMON_DEBUG=1` keeps their logs in `$TMPDIR` and prints query replies.
  - Typing reaches a daemon pane through the surface's termio thread: a `detachAll` right after
    `perform("text:…")` can drop it. Tests wait for the daemon's text first.
  - Sections: `daemon:` (~2 s), `persist:` (~15 s), `away:` (~25 s), `generations:`,
    `lazy attach:` (~15 s), `cli: daemon`. Each starts and stops its own daemon.

## Verifying changes

- Run `swift build && DEALER_SELFTEST=quit .build/debug/Dealer`. It replays the design walkthrough
  through the controller and asserts the deck/tab/pane tree after each step; it exits 0 on pass.
  When you add or change a structural behavior, add a step. Feature steps live in their own
  `SelfTest<Feature>.swift` files (see `Sources/Dealer/CLAUDE.md`).
- **One full run per merge is the gate (#47):** the one inside `merge.sh`. While iterating, run only
  the sections you touch with `DEALER_SELFTEST_ONLY=<title prefix>` (e.g. `jobs:`, `memory:`;
  some sections build on earlier steps, so pick a prefix that covers its setup). Don't do
  repeated full runs "to be sure"; the lead pushes the SHA that merge.sh verified without
  rerunning it. A full run takes about 20 s (it was ~3.5 min with the old 0.6 s pause).
- **New steps wait on conditions, never on fixed delays:** `SelfTest.waitUntil` (see
  `Sources/Dealer/CLAUDE.md`). There is no pause between steps (`DEALER_SELFTEST_DELAY`
  defaults to 0; set it only to watch the UI), so a step that needs time to pass must wait for
  its own condition.
- To look at the UI, run with `DEALER_SELFTEST=1 DEALER_SELFTEST_DELAY=2`, which keeps the window
  open, and capture it with `screencapture -x -o -l<windowID>`. Get the window ID from
  `CGWindowListCopyWindowInfo`, filtering on owner name "Dealer", layer 0, and the PID you launched.
- **Kill only your own Dealer processes, by PID** (start it in the background, keep `$!`,
  `kill $PID`). Never `pkill`/`killall` by name or `-f` pattern: other agents' self-tests and
  merges are live Dealer processes too, and `pkill -f` can kill your own shell.
  **Before you stop, kill every Dealer you started**, including after an interrupted or timed-out
  run (a hung self-test keeps its shells and GPU memory). Keep the PIDs somewhere you can find
  them again, and check `ps -p <pid>` for each.
- **Persistent panes and dealer-daemon:** never start, connect to, stop or kill the user's real
  daemon, and never measure it. Tests and normal launches use temp directories; see
  [Persistent panes](#persistent-panes-dealer-daemon) below for the recipe.
- **Real Claude Code runs:** never against the user's `~/.claude`. Set `CLAUDE_CONFIG_DIR` to a
  scratch directory; auth still works, and transcripts land there instead of
  `~/.claude/projects`. Pre-set `hasCompletedOnboarding` and the project's
  `hasTrustDialogAccepted` in its `.claude.json` to skip first-run dialogs. Drive interactive
  sessions in a self-test-mode Dealer pane with `dealer create pane --no-focus` +
  `dealer send-text`. `dealer list` has no attention field, so to see hook calls, point
  `DEALER_CLI` at a logging shim. A Dealer launched from inside a Claude Code session (as an agent
  does) scrubs Claude's session-identity variables at startup (`ClaudeHooks.inheritedSessionVariables`),
  so `claude` in its panes behaves like a top-level session.
- **Don't clobber the user's session.** A normal launch restores, and on quit overwrites,
  `~/Library/Application Support/Dealer/session.json`. Self-test mode neither reads nor writes it.
  `DEALER_SESSION_FILE=<path>` points a normal launch at another file instead (#80); use it
  rather than backing up the real one when you can.
  If you do a normal launch for testing, back up that file first and restore it afterwards.
- **Don't touch the user's settings file** (`~/.config/dealer/settings.toml`, or under
  `$XDG_CONFIG_HOME`). Self-test mode already uses a temp config home. For a normal launch against
  a test file, set `XDG_CONFIG_HOME` to a temp dir (ghostty reads its config from there too).
- Dealer's own settings belong in settings.toml via `Settings` (see `Sources/Dealer/CLAUDE.md`),
  never new UserDefaults keys or env-var reads scattered through the code.
- To test session restore: write a crafted session.json, launch `.build/debug/Dealer`, screenshot,
  then `kill -TERM` it. SIGTERM skips `applicationShouldTerminate`, so the file isn't rewritten.
  Afterwards restore your backup (or remove the Dealer dir if it didn't exist before).
- To screenshot under a different ghostty theme without touching the user's config, point
  `XDG_CONFIG_HOME` at a temp dir containing `ghostty/config` (e.g. `theme = Catppuccin Latte`).
  Ghostty also reads `~/Library/Application Support/com.mitchellh.ghostty/config`, which XDG
  doesn't redirect and which loads after it; check that it has no color settings.
- **README demo recordings (#26, #28, #98).** Regenerate after any visual change:
  `scripts/record-demo.sh <out-dir>` (it runs `swift build` itself) records every demo (or name some: `tour
  drag`; with no arguments it lists the demos, the `case`s of `Demo.swift`'s script switch). The `tour` (#98, the user's call) shows the niceties in one realistic flow without
  naming them: captions say what the user does ("Put an agent on the flaky test"), never the
  feature ("Layout motion", "stacked marks"). Keep new beats that way. Prerequisites: an unlocked screen, Screen Recording permission for the
  app running the script, ffmpeg, and hands off the machine while it runs (the demo window floats
  on top). The script writes `<demo>.mp4` (5 MB budget, enforced) and contact sheets built from
  it in `<out-dir>/review/`; it keeps the capture as `<demo>-raw.mp4`, and `scripts/record-demo.sh
  <out-dir> --encode-only [demo…]` redoes the MP4s and sheets from those without recording (no
  screen access needed). No GIF (nobody used it), and no WebM: VP9 at the MP4's quality was only
  ~10% smaller and ~20x slower to encode (measured on the #104 take). **Read every sheet before
  publishing** (privacy: only `/tmp/demo` paths, an `api $`/`web $`/`docs $` prompt, nothing but
  the Dealer window). The repo keeps no copy of the videos (the user's call: the orphan `media`
  branch that held them was deleted; don't bring one back). The README embeds the MP4s as videos
  (#79), which GitHub only plays from `github.com/user-attachments/assets/<id>` URLs on a line of
  their own (a `<video>` tag or a link to a file in the repo is stripped or shown as a link). So
  after review, each `<demo>.mp4` is uploaded to a comment on **issue #79, always** (closed; every
  demo upload goes there, the user's call), with `gh issue comment 79 -R jonsmithers/dealer --body
  "Demo videos" --attach <demo>.mp4 …` (the script prints it after recording or encoding; gh ≥
  2.103 attaches, so an agent can run it once the user OKs posting), and the README's URL for that
  demo is replaced. Upload only the demos that changed. Never upload to the feature's own issue.
  - How it works: `DEALER_SELFTEST=1 DEALER_DEMO=<name>` runs a script in `Demo.swift`.
    `DemoMouse` posts real mouse events (`window.postEvent`) along eased paths at 60 Hz, so
    DragController's tracking loop, buttons and rows handle them as they would a person's, and
    draws a pointer sprite (system arrow, open hand over pane bars, closed hand while dragging).
    Hover can't come from posted events (tracking areas follow the window server's cursor), so the
    driver sends `mouseEntered`/`mouseExited`/`mouseMoved` to the views under its pointer itself.
  - Targets are found by identity (the pane titled X, its tab button or bar, the sidebar row for
    workspace Y, a fraction of a view's bounds, the deck area's edge), never pixel coordinates, so
    restyles don't break the scripts. Add new beats the same way.
  - The recorder crops to the demo's own window, found by the number it logs (`DEMO WINDOW <n>
    <w>x<h>`), and records only once that window's on-screen bounds have exactly that size; a black
    backdrop window (`Demo.backdrop`) sits behind it so the rounded corners show no screen. (Picking
    the window by owner and size once recorded the user's screen through an off-screen window.)
  - The recorder (ffmpeg/avfoundation on the window's screen region, without the real pointer) stops
    when the demo prints `DEMO DONE`, *before* the app exits: a frame after the window closes would
    show the user's screen. `screencapture -v -l` isn't used because it records the real pointer
    and macOS swaps the traffic lights for a capture badge.
  - Demos run with `tabs_in_titlebar = true`, `[colors] auto_assign = true` and `[tabs] style =
    "connected"` (one switch each, `Demo.tabsInTitlebar`, `Demo.autoAssignColors` and `Demo.tabStyle`,
    written to the demo's temp settings; #79). Connected tabs, the app's default, are the user's
    call for the README (they were pills before #87). The chrome shade is the default
    `chrome_contrast` (+0.3). Layout motion (#94) and the working marks' animation are on in demos
    (`LayoutAnimation.enabled`, `RunningSpinner.animating`), though both are off in the self-test, so a
    beat that follows a split or close should wait out the 0.18 s glide before the next action.
    The first workspace stays uncolored, as in normal use. Grab tabs with the `grip(…)` helper (lower half = tab drag; the upper
    half drags the window, #27). Captions sit in a band under the decks (`Demo.captionBand`, 0
    outside demos, subtracted in `deckArea`). Each caption logs `DEMO BEAT <tree>`, so a run
    can be checked from its log without recording.
  - Demo shells use `ZDOTDIR=/tmp/demo` (set up by the script) and source Ghostty's shell integration;
    without it every pane counts as busy and closing one asks for confirmation. Each tour workspace
    has its project below it (`Demo.project`: api, web, docs; the drag demo uses api), and the
    shell titles panes with the directory's name, not the full path.
  - Demos prefer the pointer on a visible control (the titlebar's sidebar toggle, a strip's +, a
    pane bar's ×) over its key shortcut: mouse work shows how it's done (the user's call). Keys
    stay only where the shortcut is the point (⇧⌘A Go to Pane) or no control reads well (splits).
  - Keyboard beats go through `menuKey` (Demo.swift), which shows the keys as a keycap at the
    right of the caption band and sends the menu item's action from the focused pane. It doesn't
    post key events: Dealer isn't the active app while recording, and a posted ⇧⌘D reached both the
    menu and ghostty's own `new_split` keybind, splitting twice. Shell typing is `typeIn`, a
    character at a time. Wait out glides with `settle()` and states with `mouse.until { … }`,
    not with guessed delays.
  - Agents are stand-ins (`claude` in `/tmp/demo/.bin`): they report like Claude Code (OSC 9;4;3,
    a `◐` title) and take their next move from the script, `signal(pane, "ask"|"done"|"fail")`, through
    `/tmp/demo/.signal/<pane id>`, so turns line up with captions. `./release.sh`
    (`scripts/demo/release.sh`) reports 0→100 % over ~12 s with OSC 7501 through
    `scripts/lib/program-status.sh`, then `done`.
- **Your own windows can't disturb a run.** The self-test ignores `NSWindow.occlusionState`
  (`WindowVisibility.ignoresOcclusion`): a window covering the test window used to occlude its
  panes, failing `presence:` and `memory:` steps that need a drawn pane. An unattended run's
  windows (`DEALER_SELFTEST=quit`) ignore real mouse events, so a click over them reaches the
  window below instead of ending a drag step's drop. Steps post or send events to the window
  directly, which still works. `DEALER_SELFTEST=1` keeps the mouse, for poking at the UI.
  Nor can activation: a self-test run counts as away (app not active, no key window) unless a step
  sets `Presence.override` (#100); a run that happened to be active skipped marks on its focused
  pane.
- **Titlebar clicks on macOS 27 (#120).** A titled window's frame view has a single-click recognizer
  (`_handleTitledFrameSingleClickGesture:`) that, while the window isn't key, eats every click in the
  titlebar band to make the window key. Self-test windows are never key, so `TitlebarFocusClick`
  (one switch, self-test and demo mode) turns it off, as a key window would; the `titlebar tabs:`
  section fails by name if AppKit renames it. The switch applies to self-test windows only; real
  windows are #121. Mouse tracking loops in an unattended run give up after
  `SelfTest.trackingTimeout` (10 s) without a release and fail the step, rather than hang the run.
  A click helper that queues the release before sending the press must still *create* the press
  first: AppKit replays delayed events in timestamp order.
- **The self-test never shows modals (#38).** Close and quit confirmations go through
  `Confirmation.skip` (one switch, on in self-test and demo mode), which accepts and logs
  `(auto-accepted confirmation: …)`. After every step the runner fails the step that left a sheet or
  app-modal window open (or a close popover), naming it, then cancels it. New confirmations must use
  `TerminalWindowController.confirm` or `Confirmation.skip`, never a bare `NSAlert`.
  `SelfTestConfirmPopover.swift` (`close popover:`) shows the popover for real through
  `Confirmation.asksForTest`.
- **Display asleep:** with the screen locked *and* the display asleep (no active displays,
  `displaysleep` is 10 min here), click/drag/menu-key steps fail: sometimes only ⌘B (88), sometimes a
  block of ~21 (sidebar, switcher, titlebar tabs, edge split) followed by a crash. This explains
  the "intermittent failure block". The runner prints `SELFTEST NOTE: display asleep, screen locked` at start and
  `(environment: …)` on each failure; treat such a run as not verified and rerun on an awake screen.
- **Locked screen:** `ghostty_surface_new` returns nil for every pane and `screencapture -l` fails.
  Self-test checks that need a live shell or cell metrics print `(skipped …)` and still pass; if
  you see those, say that shell-level behavior (send-text, `--command`, process listing, `--size`
  in rows) was not verified. To check custom drawing, read pixels only through
  `PixelProbe.sample` (SelfTestPixels.swift), which renders offscreen and works while locked;
  Metal surfaces come out blank that way.
- **Shell integration in the self-test (#39, #41):** test shells use `vendor/ghostty-resources`
  from the pinned build (see `GhosttyResources` in `Sources/Dealer/CLAUDE.md`), not whatever
  Ghostty.app is installed, and not the `GHOSTTY_RESOURCES_DIR` your own pane exports. Without the
  vendored directory the run logs that and falls back to an installed Ghostty.app. To force a
  directory set `DEALER_GHOSTTY_RESOURCES_DIR=<dir>`; set it empty to run without integration.
  The self-test still loads your real ghostty config (only Dealer's settings use a temp home), so
  a ghostty config problem, such as a theme that can't be resolved, can show up in banner steps.
  Its `background-opacity` and `background-blur` are ignored, though (`Transparency.ignoresConfig`,
  one switch: self-test mode without `configFileOverride`), so a translucent user config can't
  change pixel checks; `SelfTestTransparency.swift` sets its own through `configFileOverride`. To
  look at transparency by eye, use a normal launch with a temp `XDG_CONFIG_HOME` (and back up the
  session). `PixelProbe.matches` compares alpha too.
- To try the CLI against a dev build: run `DEALER_SELFTEST=1 .build/debug/Dealer` (it listens on
  `$TMPDIR/dealer-selftest-<pid>.sock`), then
  `DEALER_SOCKET=$TMPDIR/dealer-selftest-<pid>.sock .build/debug/Dealer list`. Inside a Dealer pane,
  `DEALER_SOCKET`/`DEALER_PANE_ID` are inherited and point at the user's real app, so always
  override `DEALER_SOCKET` when testing. A second normal launch doesn't steal the socket (it falls
  back to `dealer-<pid>.sock`), but it still restores and overwrites session.json.
- The self-test mostly calls controller methods directly. `DragController`'s tracking loop can be
  driven by queuing events with `window.postEvent` before `drag.begin` (see `SelfTestSidebar.swift`),
  drops onto the workspace sidebar, pane centres (`SelfTestDragSettle.swift`) and the window edges
  (`SelfTestEdgeSplit.swift`, which also has a drag-to-a-window-point helper) do that. Real mouse movement, hover-to-switch,
  drag highlights and divider dragging are not covered; neither are macOS notifications (bundle
  only), what a confirmation dialog looks like (self-test mode auto-accepts them), or real key presses. Say so when reporting.

- **Memory (#43):** `DEALER_SELFTEST_ONLY=<title prefix>` runs only matching steps (e.g. `memory:`,
  whose steps need no earlier state). `DEALER_SELFTEST_LIVE=1` prints `LiveObjects` counts after each
  step, next to the panes the windows hold. A full run ends near 600 MB: the runner's name table
  keeps every named pane (about 120) alive for lookups, but frees the terminal (about 50 MB each)
  of one that has been out of every window for two steps (it used to end near 6 GB). Measure leaks only on
  your own self-test instance (`footprint -p`, `vmmap --summary`, `heap`, and
  `leaks --traceTree=<addr>`, which is noisy because it scans conservatively). Never attach them
  to the user's Dealer. `dealer diagnose` writes the user-facing report (docs/diagnostics.md).

- **Worktree hygiene:** to squash a branch, use `git reset --soft $(git merge-base HEAD master)`,
  never `git reset --soft master` (master moves under you, and the squash silently reverts other
  branches' work). `scripts/bundle.sh` registers each bundle with Launch Services (#30), so before
  deleting a worktree that you bundled in, run `lsregister -u <worktree>/build/Dealer.app`. Otherwise
  stale records for `dev.smithers.dealer` pile up and can confuse Notification Center's icon.

## Behavior decisions to preserve

- Menu shortcuts beat ghostty keybinds: `SurfaceView.performKeyEquivalent` asks the main menu
  first. For example, ⌘⇧P is Promote, not Ghostty's command palette, and ⌃1–9 switch workspaces,
  so programs never see ctrl-digit (nor ⌃⇧R, Rename Workspace).
  With Control held, a real key press drops the Shift from `charactersIgnoringModifiers` (⌃⇧R
  arrives as "r"), so `SurfaceView.performMenuKeyEquivalent` retries ⌃⇧ presses with Shift applied.
  Synthetic events carry "R" and hide this; declaring the item "r" + ⌃⇧ would also take plain ⌃R.
- Programs' clipboard access (OSC 52, kitty OSC 5522) follows ghostty's `clipboard-read` /
  `clipboard-write` (#55; defaults read = ask, write = allow). libghostty enforces the policy;
  `GhosttyClipboard` only asks for `ask`, through `TerminalWindowController.confirm`, naming the
  pane, deferred until the pane's window is key; Deny calls `ghostty_surface_deny_clipboard_request`.
  A paste caught by `clipboard-paste-protection` (as libghostty applies it, with
  `clipboard-paste-bracketed-safe`) asks the same way, Paste / Cancel with a short preview, like
  Ghostty.app (#72). A question still waiting when its window closes is denied.
- **Close questions hang from what they close** (ConfirmPopover.swift): closing a busy pane,
  tab or workspace asks in an `NSPopover` pointing at its pane bar (at the × while hovered) or the
  top edge of a barless pane, its tab button (at the ×), or its sidebar row, pill or titlebar
  switcher, saying what still runs ("Claude Code is still working", "“vim” is still running").
  Cancel / red "Close Tab" (return accepts, esc, ⌃[ or a click outside cancels; the keys come
  through a local key monitor for the popover and its window, since the popover doesn't always
  become key and return reached the shell); the question cancels
  itself when its anchor goes away or hides. With no visible anchor (a collapsed group's member)
  and for the window close, `confirm` still uses a sheet; clipboard questions too.
- Ghostty keybind actions (`new_split`, `goto_tab`, …) are mapped onto our own commands in
  `GhosttyRuntime.handle`, so user configs still work.
- Keyboard/IME handling is a trimmed port of Ghostty's own
  `macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift` in ghostty-org/ghostty (read it at the
  pinned commit, `git show <pin>:<path>`, since upstream moves on). Check that file
  before changing key handling.
- `[window] tabs_in_titlebar` (#16, on by default) moves only top-edge decks' strips into the
  titlebar row; lower decks keep theirs. In top-bar workspace mode the pills keep a fixed left
  segment and strips start after it (not disabled). A strip that would be clipped below
  `titlebarStripMinWidth` stays in its deck.
- Workspaces are per-window (a window shows one at a time), not global. Closing the last deck of a
  workspace closes the workspace, and the last workspace closes the window; there is no empty
  workspace state. Moves into another workspace don't follow (the view stays put), except for
  "New Workspace" targets and when the move empties the source workspace.
- Chrome colors come from the user's ghostty config (via `Theme`), not a fixed palette, and light
  vs dark follows the terminal background's luminance, not the macOS appearance. Focus is shown
  Ghostty-style by veiling unfocused panes (`unfocused-split-fill`/`-opacity`); pane rings are
  reserved for attention. Don't reintroduce focus borders.
- The chrome (strip, titlebar, sidebar) is the terminal background shaded by one signed dial (#87),
  `[colors] chrome_contrast` in −1…+1, default +0.3 (the user's call), read live: 0 is the background, + deepens it
  away from the foreground (dark themes darker, light lighter), − raises it toward the foreground.
  The magnitude is a plain mix fraction, so turning it moves the strip steadily one way; it never
  flips direction by itself (the old WCAG-target solve flipped Kanso Mist past 1.38:1, the user's
  complaint). A hovered tab sits halfway between strip and active tab, never past it. The
  self-test (`tab contrast:`) checks both across dark, near-black and light themes.
- Workspace and tab colors (#9) are a chip (sidebar rows and the titlebar switcher), an underline (tabs) and a faint
  tint, never an outline. Top-bar pills show the tint alone (#90 removed chips; the user brought
  them back on the sidebar only).
- The selected workspace's switcher entry (the user's calls; #90 tried an edge bar instead and was
  reversed): a neutral `Theme.text` outline (#52's width and path) and a heavier title, on sidebar
  rows, pills and collapsed group headers. Pills also get the `Theme.workspaceSelection` fill;
  sidebar rows don't. **The sidebar's solid outline always means "selected"**: attention there is
  a *dashed* outline just inside the edge (2a0285f, after #91 had none), a `sidebarDotSize` dot
  (9pt, with the `?`/`!` scaled) and the faint tint, also on a waiting or failed row. Tabs and
  pane rings (#99) draw dashed attention outlines too; pills solid ones, and on a pill the selection outline
  gives way to one.
  **A workspace's color shows only on its switcher entry**: the sidebar row, the titlebar
  switcher (#96), or the pill in top-bar mode (#15, #18; the user's call). Not in the deck area, and it has no effect
  at all on tabs (tint, underline, fill, or deck-color fallback). Tabs get color only from their own `Tab.color`; the
  per-deck underline on the active tab stays, with any number of decks (#86, the user's call; it used
  to need two), and a tab color overrides it on that tab. `[colors] auto_assign`
  defaults to off.
- **Titlebar switcher (#96, TitlebarSwitcher.swift; the lead's calls, reversible):** with the
  sidebar hidden in sidebar mode, a button names the current workspace (not in top-bar mode, not
  for a lone unnamed ungrouped workspace: the pill bar's quiet rule). It sits at the **right end**
  of the titlebar row by default, ending at the cup's reserve (#104, `[workspaces]
  titlebar_switcher = "right" | "left"`, read live; "left" is #96's place right of the toggle).
  It's a switcher entry: the current workspace's chip and tint, and **one** dot for the strongest
  attention of the *other* workspaces (no outline, no stacks). A click opens a dropdown of every
  workspace (groups as headers, collapsed ones' members too; chip, name, one attention dot, ⌃N),
  the current one checked, plus New Workspace; a pick goes through `activate(_:)`. The dropdown is
  an in-window overlay view, **not an NSMenu**, so the README demo can drive it with posted events
  and it shows in the recording (#98). Esc, a click outside, key loss, a second click on the button
  or a workspace switch from elsewhere closes it; it opens under the button, right-aligned to it
  on the right, left-aligned on the left.
  **Go to Workspace… (⌘P, #105;** ⌘P is the user's call, the rest the lead's, reversible): Workspace
  › Go to Workspace… opens the same dropdown, under the button when it shows, else (sidebar shown,
  top-bar mode, a lone unnamed workspace) at the top center of the deck area, where ⌘⇧A's panel
  sits; ⌘P while it's open closes it. A search field at its top has the keys whenever it's open
  (click or ⌘P): it filters with Go to Pane's `PanePickerMatch.score` on the shown name, then group
  + name, rows staying in sidebar order, a group header only with a matching member, New Workspace
  always last; the highlight goes to the best-ranked match (substring first, earliest in the
  list). ↑/↓ and ⌃P/⌃N (the field editor's `moveUp:`/`moveDown:` from the system key bindings,
  as in Go to Pane) move it, return picks, esc or ⌃[ closes and gives the keys back (⌃[ in Go to
  Pane too: the key bindings have nothing for "^[", so both panels catch it in
  `performKeyEquivalent` while their field has the keys, `NSEvent.isControlBracketEscape`; in a
  pane it still goes to the terminal). An empty query
  starts on the window's previously active workspace (`lastActiveWorkspace`), so ⌘P ↩ toggles
  back. Promote is declared "P" + ⌘ (not "p" + ⌘⇧, which AppKit also matched against plain ⌘P).
  No "create a workspace named after the query" yet, and no search on top-bar pills. On the right, strips start after the toggle and end 8pt
  before the button (`titlebarTrailingX`); on the left they start after it. The button is a
  **fixed 200pt** (#102, the user's call; `TitlebarSwitcherButton.width`): long names truncate, the
  chevron stays at the right edge with the dot just left of it, and a switch never moves the strips
  on either side. In a narrow window it stays 200pt and `titlebarStripMinWidth` decides whether
  strips still fit beside it.
- Tabs are "connected" by default (#84, `[tabs] style`, "pill" is the old look): the active tab
  joins its deck's content with no seam, also from the titlebar row, and draws the deck accent
  underline (or its tab color) along its bottom edge, over the overlap row, where it meets the
  terminal (#86; #84 had dropped it). On translucent windows a connected active tab is opaque
  like pills (#87, `TabStyle.translucent = .opaque`; `.tinted` shows the terminal through it
  with a faint tint, `.clearInactive` also drops the inactive pills; the user may revisit).
- **Marks stack (#95, the user's call):** a tab button (strip or titlebar, connected or pill), a
  sidebar row and a collapsed sidebar group header show **one mark per pane**, not only the
  strongest: working marks on the **left** (Claude, then the arc, then the least complete ring,
  strongest in front) and attention dots on the **right** (failed, waiting, done, unread, most
  urgent in front), at most 3 each (`MarkStack.cap`; no `+N`, the user may ask for one),
  overlapping like an avatar stack with a ring knocked out behind each mark (MarkStack.swift). A
  pane is in a stack by its `agentState`, so a waiting pane is a dot, not a spinner (an *unread*
  pane that still works is in both, as before). Outlines and tints stay the roll-up of the highest
  state; only the marks stack, and each dot fades on its own (#34). Several Claude sprites share
  the one clock. Tabs widen for the stacks (titles truncate first); on hover the × replaces the
  whole dot stack. Top-bar pills and their group label pills keep the single strongest mark (the
  user plans to rebuild them).
- Attention clears in the model at once, but its ring/outline/dot fade out (~0.8 s, plus a 0.5 s hold
  after ⌘⇧U or a notification click) so you see which pane called you (#34). Reduce Motion skips
  the fade.
- **What animates:** attention layers and drawings (#34), the drop settle (#28), and since #94 the
  chrome layout on structural changes (pane/deck frames, bars, dividers, strips; 0.18 s
  ease-out, `Theme.Motion.standard`), Toggle Zoom included (#97: the zoomed pane, or its deck for
  a window zoom, grows from its frame and shrinks back, drawn above its siblings; the siblings it
  hides fade out as pictures under it, and the ones it reveals fade in at their final frames),
  and since #103 tab widths (a retitle, focus moving within a tab, a mark stack: the button and the
  tabs after it glide, in deck and titlebar strips, connected and pills; the new title shows at
  once and truncates at the moving width; a new title mid-glide continues from where the tab is;
  `LayoutChange.tabWidth`, top-bar pills excluded). **Terminal surfaces never animate:** each gets its final size
  once, at the start of the motion (the user's call: reflow at the start, not the end), and at
  most its *position* glides. Which changes animate is one list, `LayoutChange.animates`
  (LayoutAnimation.swift); drops don't (the settle is their motion). On by default,
  `[window] animate_layout`; Reduce Motion skips it.
- Coding-agent keys: ⌘⇧U Jump to Next Unread, ⌥⌘U Mark for Later (sets *done*, not *unread*, so it
  gets done's outline; "Mark as Done" would read as dismissing it; the user's call), ⌥⌘A New Agent Pane, ⌥⇧⌘A New Agent Pane in
  Worktree, ⌘⇧A Go to Pane (#66, `PanePicker.swift`: picks focus through `reveal`, like ⌘⇧U; its
  key is an uppercase "A" so plain ⌘A stays Select All). The agent command comes from `DEALER_AGENT_COMMAND`, then `[agent] command` in
  settings.toml, then the legacy `agentCommand` user default, then `claude`. It is *typed* into the new pane's shell (not the
  surface `command`), so the pane returns to a prompt when the agent exits.
- `dealer` is the app binary itself: `main.swift` runs it as a socket client (no app launch) when
  argv[0] is `dealer` or argv[1] is a known subcommand. The symlink lives in
  `Contents/Resources/bin`, not `Contents/MacOS`, because `dealer` and `Dealer` collide on
  case-insensitive volumes. `Pane.childEnvironment` replaces the PATH Ghostty builds, so Ghostty's
  own append of `Contents/MacOS` is dropped on purpose.
- Control-socket commands are synchronous: the reply is sent only after main has applied the
  change. New commands go in `ControlHandler`, call the same controller methods the menus use, get
  a step in `SelfTestCLI.swift`, and are documented in `docs/cli.md`.
- `dealer events` (`ControlEvents.swift`) is the one streaming command: `ControlServer.serve` hands the
  connection to `ControlEvents.serve`, which keeps its thread. Subscribe and snapshot happen in one
  main-thread block (no race); main only enqueues lines, each subscriber's own thread writes, and an
  overflowing one is cut off. A 0.1 s timer (only while subscribed) diffs the tree against what was last
  sent. A new field in `describe` that can change is picked up through `describeModel`, or add it in
  `ControlEvents.scan`. Tests: `SelfTestEvents.swift` (`DEALER_SELFTEST_ONLY=events:`).
- `dealer run` (#21, `ControlJobs.swift`) types the command into a normal interactive shell with
  the tail `; "$DEALER_CLI" job-done $?`, and keeps the outcome policy in Dealer, not in user
  shell functions: on success mark the job pane done, retitle it `DONE`, linger `[jobs] linger`
  seconds (default 5) and close it; on failure keep it, marked failed. **Only the job pane is ever
  marked, never the caller** (#63, the user's call; #50 had marked the caller on a closing success).
  `RUN`/`DONE`/`FAILED` titles go on the job **pane** only, never on a tab (a `--tab` job's tab
  button follows its only pane; a custom tab title would outlive the job). Don't switch it to the
  surface `command` (aliases and the failed-job prompt would be lost), and don't detect the end
  with ghostty's COMMAND_FINISHED (it fires for every command and needs shell integration).
  - On success Dealer removes the pane itself after the linger (a run-loop timer in
    `ControlJobs.closeAfterLinger`, never a shell `sleep`, which would keep the pane busy). The
    close re-locates the pane and is a no-op if it's gone; focus or typing doesn't cancel it. The
    shell never `exit`s. ghostty on macOS keeps a
    shell that exits within `abnormal-command-exit-runtime` (250 ms) open as "abnormal", so a
    quick job's `exit` alone never closes it. Any pane-closing feature that relies on a fast shell
    exit has the same trap.
  - `job-done` exits with the job's own status, never a "keep the shell" code: shell integration
    reports the whole typed line's status, and a non-zero one marks the pane failed
    (`failed_commands`). The old `&& exit` tail turned every `--keep` success red (#50).
  - Quoting (user's call): ONE CLI argument is a raw shell string; SEVERAL are an argv, quoted
    word by word. The documented one-liner is `b() { dealer run -- "$@"; }`, never `"$*"`.
  - Routing is by panes' current cwds (deepest containing `$PWD`, caller's workspace on ties,
    else a new workspace named after the directory). The user rejected workspace root
    directories in the model; don't add them for this.
- Claude sessions survive a relaunch (#93, `AgentSession.swift`): the plugin's `SessionStart` hook
  (`dealer-hook.sh session-start`, `dealer agent-session claude ID`) records each pane's session on
  every source, `SessionEnd` forgets it only while it's still that id, and `PaneSnapshot.agentSession`
  (optional) saves it. Restore **types** `<agent command's first word> --resume 'ID'` through the
  surface's `initial_input` (never the surface `command`), only when `[agent] restore_sessions`
  (default on), that word's basename is `claude`, and the recorded transcript still exists
  (`claude --resume <missing id>` exits 1 at once, which would mark the pane failed). The restored
  pane doesn't carry the record over: the resumed session's own `SessionStart` reports it again, so
  a resume that fails isn't retried every launch. Attention isn't restored. The hook keeps the
  `CLAUDE_CODE_ENTRYPOINT = cli` guard, so a nested `claude -p` never replaces the pane's session.
- New panes inherit the source pane's cwd (#32) through `WorkingDirectory.inherited(from:for:)`,
  which honors ghostty's `split-`/`tab-`/`window-inherit-working-directory` (workspaces map to
  `window`). Any new creation path should go through it; `dealer create` deliberately uses its
  target's cwd instead, and session restore its saved cwd.

See `Sources/Dealer/CLAUDE.md` for code invariants.
