# dealer-daemon and its protocol

`dealer-daemon` keeps persistent panes running while Dealer is closed (#107). It owns each pane's
pty and child process, and a headless libghostty-vt terminal fed every byte of the pane's output.
When the app attaches, the daemon sends a Ghostty snapshot of that terminal (`GHOSTSNP`), then the
raw output as it arrives. The app's surface runs in "remote" mode (#108, #113): it parses the same
bytes, so it renders, selects, searches and scrolls as a normal pane does.

- Daemon: `Sources/DealerDaemon` (Foundation, Security and GhosttyVt; never AppKit, Metal or GhosttyKit).
- Wire format and the Swift client: `Sources/DealerDaemonProtocol` (Foundation only; the app and
  the daemon both link it, so it imports neither Ghostty module).
- Tests: `Sources/Dealer/SelfTestDaemon.swift`, `DEALER_SELFTEST_ONLY=daemon:`.

This page is the reference. Keep it in step with `Wire.swift` and `Messages.swift`.

## Rules

- **No network listener, ever.** One Unix socket, in a 0700 directory.
- **Terminal contents never go to disk or to the log.** Neither does a launch plan's
  environment, which holds the user's secrets: it travels on the socket only, and the daemon doesn't keep
  it past the spawn (its C copy is zeroed). The only file the daemon writes besides its lock is the pane-id counter.
  The journal and the since-detach bells and notifications (#116) live in its memory only, and are never logged.
- **Kill only your own daemon, by pid.** The self-test starts its daemons on temporary paths with
  `--exit-with-client`, so a run can't leave daemons or shells behind. Never connect to, start or
  kill the user's real daemon (`~/Library/Application Support/Dealer/daemon`) from a test.

## Files and lifetime

| Path (under the daemon directory) | What |
| --- | --- |
| `daemon.sock` | The socket, mode 0600 |
| `daemon.lock` | `flock`ed by the running daemon: one daemon per directory |
| `pane-ids` | The last pane id handed out, as a decimal number (nothing else) |

The directory is `~/Library/Application Support/Dealer/daemon` normally
(`DaemonPaths.standard()`), and a fresh `$TMPDIR/dealerd-…` directory for self-test and demo runs
(`DaemonPaths.temporary()`). A socket path has at most 103 bytes.

```
dealer-daemon serve [--dir DIR] [--exit-with-client] [--max-behind BYTES] [--idle-exit SECONDS]
                    [--require-peer-uid UID] [--peer-requirement REQUIREMENT]
dealer-daemon version            # "libghostty-vt <version>"; the self-test checks it against the pin
dealer-daemon decode-snapshot    # GHOSTSNP on stdin → "GHOSTSNP <cols>x<rows>" and plain text (tests)
dealer-daemon encode-snapshot --cols C --rows R   # VT on stdin → GHOSTSNP on stdout (tests, #113)
dealer-daemon pty-exec …         # internal: the trampoline each pane's child runs
```

- **Started on demand** by the app: `DaemonLauncher.spawn` (`posix_spawn` with
  `POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT`, stdio on `/dev/null` or a log file, cwd `/`),
  or `DaemonLauncher.connectOrSpawn`. It outlives the app (#110: ⌘Q and `kill -9` both verified).
  Not a LaunchAgent (#107). A second daemon on the same directory finds the lock taken and exits 0.
- **Exits by itself** when it holds no panes and no client is connected (after a second), and
  `--idle-exit` seconds (default 10) after starting if nobody connects. Exit records don't count
  as panes. SIGTERM and SIGINT kill every pane and exit.
- **`--exit-with-client`** (tests): once its last client disconnects (or if none connects within
  `--idle-exit`), it SIGHUPs every pane, SIGKILLs survivors after 3 s, and exits.
- `--max-behind` (default 4 MiB): see "Flow control".
- `--require-peer-uid` and `--peer-requirement` are test hooks. Both only make the daemon stricter.
- The log (stderr) holds lifecycle lines only: listening, spawned pane N (pid, tty), attached,
  exited, killed, refused peers.

## Access

Three checks, cheapest first, on every connection before its HELLO is read:

1. **Permissions.** The directory is 0700 and must belong to the daemon's uid; the socket is 0600.
2. **uid.** `getpeereid` must give the daemon's own uid. **This stops other users.**
3. **Code signature.** The daemon reads the peer's audit token (`LOCAL_PEERTOKEN`), gets its code
   with `SecCodeCopyGuestWithAttributes` (`kSecGuestAttributeAudit`) and checks it with
   `SecCodeCheckValidity` against a requirement built from **the daemon's own leaf certificate**:
   `certificate leaf = H"<sha1>" and (identifier "dev.smithers.dealer" or identifier
   "dev.smithers.dealer.daemon")`. The first identifier is the app, whose executable is also the
   `dealer` CLI; the second is the daemon. **This stops other programs from speaking the protocol
   directly**: forging a signature needs the certificate's private key.
   - Enforced only when the daemon itself isn't ad-hoc signed. An ad-hoc identity can be claimed by
     any program, so with today's default (`codesign --sign -`, and every `swift build`) the daemon
     logs `peer signature check is off: the daemon is ad-hoc signed` and WELCOME's
     `signatureCheck` says so. Sign with a real identity (`DEALER_CODESIGN_IDENTITY`, #112; a local
     self-signed code-signing certificate works) to turn it on.
   - The daemon is signed with hardened runtime (#112), so other programs can't inject libraries
     into it.

A refused peer gets a REJECT with reason `peer` and is closed.

**What this doesn't stop: malware running as the user.** It can run the signed `dealer` CLI (or
Dealer itself), edit the shell's rc files, or attach a debugger to an unhardened process of the
user's. Persistent panes don't widen that: the same malware can already read the user's files and
type into their terminal. The checks keep out other users and other programs speaking the
protocol, nothing more.

## Framing

Every message is a frame: a 5-byte header, then the payload.

```
byte 0         4      5
     +---------+------+-----------------+
     | length  | kind | payload         |
     | u32 LE  | u8   | `length` bytes  |
     +---------+------+-----------------+
```

`length` counts the payload only, and is at most 4 MiB (`DaemonWire.maxPayload`). Larger data
(snapshots, bulk output) is split across frames. JSON payloads are UTF-8 JSON objects; `Data`
fields are base64. Unknown JSON keys are ignored, so new optional fields are compatible both ways;
anything else bumps the protocol version.

| Kind | Name | From | Payload |
| --- | --- | --- | --- |
| `0x01` | HELLO | client | JSON `DaemonHello` |
| `0x02` | REQUEST | client | JSON `DaemonRequest` |
| `0x03` | INPUT | client | raw bytes for the pane's pty (attached connections only) |
| `0x81` | WELCOME | daemon | JSON `DaemonWelcome` |
| `0x82` | REJECT | daemon | JSON `DaemonReject`; the daemon then closes |
| `0x83` | REPLY | daemon | JSON `DaemonReply` |
| `0x84` | SNAPSHOT | daemon | raw GHOSTSNP bytes, a piece of the attach snapshot |
| `0x85` | OUTPUT | daemon | raw program output (attached connections only) |
| `0x86` | EVENT | daemon | JSON `DaemonEventMessage` |

An unknown kind or an oversized frame is a protocol error: the reader closes the connection.

## Handshake

The client's first frame is a HELLO, within 5 s:

```json
{"magic": "dealer-daemon", "protocolVersion": 1, "client": "Dealer"}
```

The daemon answers with a WELCOME, or a REJECT and a close:

```json
{"protocolVersion": 1, "nonce": 1234567890123, "daemonPID": 4242,
 "vtVersion": "0.1.0-dealer.1+83fb95624b04", "signatureCheck": "off: the daemon is ad-hoc signed"}
```

| REJECT `reason` | Meaning |
| --- | --- |
| `protocol` | The daemon doesn't speak that version; `supportedVersions` lists what it does |
| `magic` | Not a dealer-daemon client |
| `peer` | The uid or signature check failed; `message` says which |

`nonce` is random per connection (from the system CSPRNG, never 0). Every EVENT on the connection
carries it, and the client drops the connection on a mismatch. Events are separate frames, so a
program can't forge one by printing it; the nonce makes a framing desync, which would read
program output as a header, fail loudly instead of passing for a daemon message.

## Requests

A REQUEST is `{"id": N, "op": "...", ...}`. The daemon answers with a REPLY carrying the same `id`,
`error` on failure. `id` 0 asks for no reply (the stream's fire-and-forget calls use it).

| `op` | Fields | Reply | Notes |
| --- | --- | --- | --- |
| `allocate_ids` | `count` (1–1024) | `ids` | Persists the counter before replying |
| `spawn` | `plan`, `terminal`, optional `pane` | `pane` | `pane` must be an allocated, unused id; without it the daemon allocates |
| `list` | | `panes` | Live panes, kept exited panes, and exit records |
| `kill` | `pane` | | SIGHUP to the child's process group, then the pty closes; also forgets an exit record |
| `status` | | `status` | Daemon pid, counts, signature check, last id, and the caller's pid and signing identifier as read from its audit token |
| `text` | `pane` | `text` | The screen and scrollback as plain text, soft wraps joined (tests, the CLI later) |
| `journal` | `pane`, `entry` | | The CLI's fallback while the app isn't answering (#116): keeps one hook or job call for the pane's next attach. See "While the app is away" |
| `attach` | `pane`, `size`, optional `view`, `theme` | `pane`, `snapshotBytes`, `size`, optional `away` | Turns the connection into the pane's stream, below |
| `resize` | `size`, optional `pane` | | On a stream: its pane. Else `pane` |
| `theme` | `theme`, optional `pane` | | Same |
| `view` | `view`, optional `pane` | | Same |
| `detach` | | | Stream only. Closing the socket detaches too |

`error.code`: `bad_request`, `no_such_pane`, `exited` (with `exit`: the pane's child exited and it
kept no screen), `spawn_failed`, `attached` (that op isn't allowed on a stream), `not_attached`,
`internal`.

An attached connection may send `resize`, `theme`, `view`, `detach`, `kill`, `status` and `list`,
and INPUT frames.

## The pane stream

`list`'s `DaemonPaneInfo` also has `pending`: how many journal entries, bells and notifications wait
for the pane's next attach (#116).

`attach` resizes the pane's pty and terminal to the request's `size` first, so the snapshot is at
the pane's grid (#109: no reflow, scroll regions survive, compressed history stays compressed).
Then, in order:

1. REPLY with `snapshotBytes`, the `size` it was taken at, and `away` when there's anything to
   show (below).
2. `snapshotBytes` bytes of SNAPSHOT frames: one GHOSTSNP snapshot (READY, history, FINISH),
   including any unfinished escape sequence (the terminal tracks a continuation of up to 8 MiB
   from its first byte).
3. EVENTs with the current state: `resized`, `title`, `pwd`, `process`, then `progress` and each
   `program_status` record if any, and `exited` if the child is gone. Title and pwd are in the
   snapshot too (#109 restores them); the events serve clients without a surface.
4. OUTPUT and EVENT frames as things happen. An event follows the OUTPUT chunk whose parsing
   raised it, so events stay in order with the bytes.

Input (INPUT frames) and `resize`/`theme`/`view` requests go on the same connection, so they stay
in order with each other. One connection per pane: a new `attach` takes the pane over, and the old
connection gets `replaced` and is closed. A detached pane counts as unfocused and hidden.

| EVENT `type` | Fields | When |
| --- | --- | --- |
| `resized` | `size` | After the snapshot, and when the daemon resized the pane |
| `title` | `title` | OSC 0/2 changed the title |
| `pwd` | `pwd` | OSC 7 (and friends) changed the directory; a path, not the URL |
| `progress` | `progress` (`state`: remove, set, error, indeterminate, pause; `percent`) | OSC 9;4 |
| `program_status` | `programStatus` (state, kind, progress, id, app, title, message) | An OSC 7501 report (#89) |
| `process` | `process` (`foregroundPID`, `foregroundName`, `tty`) | After the snapshot, and when the pty's foreground process group changes (checked every 0.5 s while attached) |
| `exited` | `exit` (`exitCode`, `signal`, `runtimeMs`, `abnormal`) | The child exited; no program output follows |
| `overflow` | | The client fell too far behind; the daemon closes the connection |
| `replaced` | | Another connection attached to the pane; the daemon closes this one |

The remote surface gets foreground pid and tty name from `process` (#113 pushes them into the
surface with `ghostty_surface_io_set_process_info`). The pty's fd never leaves the daemon.

## While the app is away (#116)

Things happen to a pane while no app is attached: Claude Code's hooks call `dealer`, `dealer run`
jobs finish, programs ring the bell or report progress. The daemon keeps them, in memory only, and
hands them over in the next attach's REPLY as `away` (`DaemonAwayReport`):

| Field | What | |
| --- | --- | --- |
| `journal` | `DaemonJournalEntry`s, in order | Handed over once |
| `bells` | BELs while detached | Handed over once |
| `notifications` | OSC 9 / 777 desktop notifications while detached (`title`, `body`, `atMs`), the latest 32 | Handed over once |
| `progress` | The current OSC 9;4 state | Every attach (the snapshot doesn't carry it) |
| `programStatus` | The current OSC 7501 records | Every attach |

`away` is absent when all of it is empty. Bells and notifications count only while no client is
attached: an attached app's surface parses the same bytes. The app replays the report through its
own controller methods (`AwayReplay`) and sends no macOS notification for any of it.

**The journal.** When the app's control socket isn't answering, `dealer` (the app binary, so the
peer check sees the app's identity) sends `journal` to the daemon named by the pane's
`DEALER_DAEMON_SOCKET`. Only three commands are kept (`DaemonJournalEntry.commands`); the daemon
refuses everything else with `bad_request`, and a pane it doesn't have live with `no_such_pane`:

| `command` | Fields |
| --- | --- |
| `notify` | `state` (unread, done, waiting, failed, none), `title`, `body`, `hold`, `source` (the hook's log label) |
| `agent-session` | `agent`, `session`, `transcript`, `end` (recording or ending one; never the print form) |
| `job-done` | `status` |

The daemon stamps `atMs`, keeps at most 256 entries per pane (oldest dropped), and caps string
lengths. `notified` is reserved for a later helper that posts notifications while the app is
closed (#122); nothing sets it yet. The CLI never starts a daemon and sends nothing else on that
path: no input, spawn or attach. An entry for a pane that's attached waits for its next attach.

## Flow control

- **The daemon always drains the pty**, attached or not, so a slow client never stalls the program.
- A client more than `--max-behind` bytes behind (queued in the daemon for that connection, 4 MiB
  by default) is cut off: the daemon drops what it queued (keeping a frame already partly sent,
  so the framing holds), sends `overflow`, and closes. The client reattaches and gets a fresh
  snapshot. Nothing is lost: the snapshot holds everything the terminal does.
- One connection per pane, so one busy pane can't delay another.
- The Swift client stops reading while 16 MiB of output waits for its handler, so a slow handler
  shows up at the daemon (and gets cut off there) instead of growing the app's memory.

## Spawning

`spawn` carries a launch plan, as libghostty computes it for a surface (#111's
`ghostty_surface_launch_plan`; #113 wraps it as the app's `LaunchPlan`, #115 maps that to this):

| `DaemonLaunchPlan` | C plan | |
| --- | --- | --- |
| `argv` | `argv` | argv[0] without a slash is searched in the daemon's PATH, as Ghostty searches its own |
| `env` | `envp` | `KEY=VALUE`, the child's whole environment |
| `cwd` | `cwd` | nil or inaccessible: `HOME` |
| `initialInput` | `input` | Written once, right after the spawn, never on attach |
| `waitAfterCommand` | `wait_after_command` | |
| `abnormalExitMs` | `abnormal_exit_ms` | |
| `nofile` (`cur`, `max`) | `nofile_restore`, `nofile_cur`, `nofile_max` | nil when `nofile_restore` is false |

`surface_id` isn't carried: only `ghostty +new-tab` reads `GHOSTTY_SURFACE_ID`.

The daemon spawns it the way Ghostty's exec backend does (`termio/Exec.zig` `Subprocess.start`,
`pty.zig`, `Command.zig` `startPosix`; diff those when the pin moves): `openpty` at the grid size
with `IUTF8` and close-on-exec on both ends, stdio on the slave, the cwd, the 13 signals Ghostty
resets back to `SIG_DFL`, an empty signal mask, a new session, `TIOCSCTTY`, the `RLIMIT_NOFILE`
restore, then `execve`. `posix_spawn` runs its file actions before `setsid`, which would leave the
child without a controlling tty (#110), so the daemon spawns itself as a trampoline,
`dealer-daemon pty-exec --exec PATH [--nofile CUR:MAX] -- ARGV…`, which takes fd 0 as its
controlling terminal, restores the limit and execs. `POSIX_SPAWN_CLOEXEC_DEFAULT` keeps other
panes' masters and client sockets out of the child.

`terminal` (`DaemonTerminalConfig`) sets up the headless terminal so its parser and its answers
match the app's surface: `size`, `scrollbackBytes`, `modeDefaults` (`mode`, `ansi`, `value`: the
app's default modes, including 2027 for `grapheme-width-method = unicode`), `cursorStyle`,
`cursorBlink`, `theme`, `view`, `xtversion` ("ghostty <version>", as the app's surface reports),
`enquiryResponse`, `titleReport`, `clipboardWriteAllowed` (DA1's 52) and `terminfoName`.

## Queries

The app's remote surface drops every reply its terminal would write (#108), so the daemon's
terminal answers each query exactly once, in order with the output, from the pushed theme and view
state:

- libghostty-vt answers DSR 5n/6n/?6n, DECRQM, kitty keyboard `CSI ? u`, XTGETTCAP (with
  `terminfoName`), DECRQSS, OSC 4/10/11/12 and OSC 21 (from `theme`), kitty graphics queries, and
  the OSC 7501 support query.
- Through the daemon's callbacks: DA1/DA2 (Ghostty's `?62;22;52c` / `>1;10;0c`), XTVERSION,
  ENQ, CSI 14/16/18/19 t and the 2048 enable (from `size`), DSR ?996 (`theme.scheme`), CSI 21 t
  only with `titleReport`.
- From `view`: DSR ?998 and the 2033 enable (libghostty-vt has no visibility input, so the daemon
  rewrites its "visible" report), and the 1004 enable, answered with `CSI I`/`CSI O` (a chunk
  that may enable it is parsed one escape sequence at a time, so the answer stays in order).
- **Never OSC 52 or kitty OSC 5522**: the attached app's surface parses the same request and
  answers it after its own confirmation (#55). The daemon denies them while nothing is attached.
- **Never its own focus, 2031, 2033 or 2048 reports** when state changes: the app's surface sends
  those as input. A daemon-side resize drops the 2048 report libghostty-vt would write.

## Exits

On SIGCHLD the daemon reaps the child, parses what's left in the pty, and draws Ghostty's exit
screen into its own terminal and the stream, so the screen, later snapshots and the app agree
(#113's remote surface skips its own; #111):

- `runtimeMs <= abnormalExitMs`: the failed-to-launch screen (`Surface.childExitedAbnormally`:
  a rule if the screen had text, "Ghostty failed to launch the requested command:", the argv,
  "Runtime: N ms", "Press any key to close the window.", cursor hidden). On macOS `login` hides the
  exit status, so runtime alone decides (#111).
- Otherwise "Process exited. Press any key to close the terminal.", cursor hidden, keyboard
  unlocked (`CSI 2 l`), kitty keyboard off (`CSI = 0 ; 1 u`).

Then the `exited` event. A pane with `waitAfterCommand`, or an abnormal exit, keeps its terminal
until it's killed, so a later attach shows the screen. Any other exited pane keeps its terminal
while attached; once detached (or if nobody was attached), only its exit record stays: `list`
shows it and `attach` fails with `exited`, until `kill` forgets it.

`exitCode` is the status, or 128 + the signal. Program-status records in `working` or `blocked`
end with the program, and with each new prompt (OSC 133).

## Pane ids

The daemon assigns pane ids from a counter it persists in `pane-ids` before handing them out, so a
shell that survives app relaunches keeps its `DEALER_PANE_ID` and a new pane never reuses it
(`StableID` restarts at 1 on every launch). Build the plan with an id from `allocate_ids` (its
`DEALER_PANE_ID`), then `spawn` with that `pane`. Only the counter is stored.

## The Swift client

```swift
let conn = try DaemonLauncher.connectOrSpawn(executable: daemonPath, paths: .standard(), client: "Dealer")
let id = try conn.allocateIDs(1)[0]
try conn.spawn(id: id, plan: plan, terminal: terminalConfig)
let attachment = try conn.attach(pane: id, size: grid, view: view, theme: theme)
// attachment.snapshot: GHOSTSNP bytes at attachment.size (create the surface from them, #109)
let stream = attachment.start(queue: q, handler: DaemonPaneStreamHandler(
    output: { bytes in /* ghostty_surface_io_feed, off the main thread */ },
    event: { e in /* .process, .exited, .overflow (reattach), … */ },
    closed: { reason in }))
stream.send(input: bytes)       // from #108's write_cb; never blocks
stream.resize(grid)             // from resize_cb
stream.setViewState(view); stream.setTheme(theme)
stream.detach()                 // or stream.kill()
```

- `DaemonConnection`: one socket after the handshake (`welcome`, `nonce`). Its control calls
  (`allocateIDs`, `spawn`, `list`, `kill`, `resize(_:to:)`, `status`, `text`, `journal`) are synchronous with
  a timeout; don't call them concurrently, and keep them off the main thread if a stall matters.
  `attach` spends the connection (one connection per pane).
- `DaemonAttachment`: the snapshot, `away` (#116), and `start(queue:handler:)`. Output that
  arrives meanwhile waits in the socket.
- `DaemonPaneStream`: every method is non-blocking and thread-safe; writes go out in call order.
  Callbacks run on the given queue (a private serial queue by default), in stream order.
  `pauseReading`/`resumeReading` are for flow control and tests. A queued write keeps the
  stream alive until it's out, so `kill()`/`detach()` (or input) right before the last reference
  goes still reaches the daemon (#116; it used to close the socket unsent, #115).
- `DaemonPaths`, `DaemonLauncher.spawn`, `DaemonLauncher.connectOrSpawn`: where the daemon lives
  and how to start it.

## Not here yet

Left to later issues, with hooks in place: the app side of persistent panes (#115: lifecycle,
session.json, mapping `LaunchPlan` → `DaemonLaunchPlan`, generations), lazy attach and the CLI (#117), and daemon upgrades across builds (#118: the snapshot format has
no compatibility guarantee, so the app and the daemon must come from the same Ghostty pin).
