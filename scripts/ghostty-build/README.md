# Building libghostty without Xcode

`scripts/build-ghosttykit.sh` builds `vendor/GhosttyKit.xcframework` with only zig and the
Command Line Tools. It does this by building Ghostty from a temporary clone with a small patch and
a precompiled shader library. Everything for this lives in this directory and in one marked block of
`build-ghosttykit.sh` (#42).

## Why

Ghostty's stock xcframework build has three steps that need full Xcode, even with
`-Dxcframework-target=native`:

1. It configures the iOS and iOS-simulator libraries regardless of the target, and those call
   zig's `findNative`, which needs the iPhoneOS SDK (`DarwinSdkNotFound` under the Command Line Tools).
2. It compiles `src/renderer/shaders/shaders.metal` with `xcrun metal`. `metal` ships only in Xcode's
   separately downloaded Metal Toolchain, never in the Command Line Tools.
3. It wraps the library with `xcodebuild -create-xcframework`, which is Xcode only.

So a contributor without Xcode couldn't produce `vendor/` at all (#42). Steps 1 and 3 are
packaging details. Step 2 produces a 52 KB file that only changes when the shader source changes,
and that source didn't change in the 1,642 upstream commits after our pin.

**Decision:** carry a patch to Ghostty's build that skips the unneeded iOS graphs, adds a
`-Dmetallib=<path>` option to embed a precompiled `Ghostty.metallib`, and writes the
single-library xcframework without `xcodebuild`. Commit the metallib per pin, with its provenance
and a hash of the shader source that the build script checks. Everyone builds `vendor/` from source
locally. Only regenerating the metallib needs Xcode, and only when the shaders change.

## Alternatives considered

- **A. CI on a macOS runner, publishing the framework as a release asset.** This is a new piece of
  infrastructure. GitHub's macOS images usually include the Metal Toolchain but have dropped it at
  times (actions/runner-images #13014, #14013). macOS minutes count 10× on a private repo, and
  downloads from a private repo need `gh` auth. Each user downloads 33 MB (arm64) or about 66 MB
  (universal) per pin.
- **B. A maintainer uploads a release asset by hand.** Same downloads and auth as A, and its
  provenance is one person's machine.
- **C. Commit the framework to a binary branch.** That adds 33–66 MB to every clone per pin,
  permanently, close to GitHub's 100 MB file limit.
- **D (chosen).** Nothing to host or download. The only binary is 52 KB, and its source hash is
  checked. The cost is rebasing a ~45-line patch at pin bumps.

## What's here

| File | What it is |
|---|---|
| `<pin12>.patch` | The patch to Ghostty's `src/build/`, applied to a temporary clone (never your checkout). Its header explains each hunk. |
| `<pin12>.metallib` | `Ghostty.metallib` compiled from the pin's `shaders.metal`, byte-identical to the stock build's. Passed as `-Dmetallib`. |
| `<pin12>.metallib.txt` | Provenance: pin, `shaders_sha256` (checked before every build), `metallib_sha256` (checked), the Xcode/metal versions, and the regenerate command. |
| `<pin12>.runtime.patch` | Dealer's runtime patch (#89, #113, below), applied to the same temporary clone. Its header explains each file's changes. |
| `runtime.version` | The marker stamped on a library built with the runtime patch (`dealer.2`). |

`build-ghosttykit.sh` options: `--no-patch` skips the #42 build patch and uses Ghostty's stock
build steps (needs Xcode), to compare against or fall back to. It still applies the runtime patch,
in a temporary clone too. `--compile-metallib` regenerates the metallib and provenance (needs Xcode).

## Runtime patch (#89, #113)

Unlike the build patch, `<pin12>.runtime.patch` changes what libghostty does. It has two parts,
both applied by `build-ghosttykit.sh` to the temporary clone (never your checkout) and stamped
with one marker (`dealer.2`).

### 1. OSC 7501 program status (#89)

Ghostty parses and validates OSC 7501 (Program Status Protocol) since v1.4.0, but only
libghostty-vt passes it on; the app runtime that Dealer embeds drops it. The patch passes each
report's validated body to the embedder as `GHOSTTY_ACTION_PROGRAM_STATUS`, sends `state=clear` on
a full reset, and answers the support query (`OSC 7501 ; ?`) on the read thread, where the reply is
queued before the reply to a following `CSI c`. Dealer couldn't answer it in time from the app side.

### 2. Remote surfaces (#113, from the #108, #109 and #111 spikes)

For persistent panes (#107): a pane's program runs in `dealer-daemon`, which owns its pty and a
headless libghostty-vt terminal, and the app's surface only parses and renders what it's fed.

- **Remote termio backend** (`termio/Remote.zig`, #108). A surface created with
  `io_mode = GHOSTTY_SURFACE_IO_REMOTE` has no pty, no child and no read thread. Everything it would
  write to a pty (keys, text, IME, mouse, paste, focus/visibility/color-scheme reports, the 2048
  size report, ⌘K's form feed, clipboard replies) goes to `io_write_cb`; pty resizes go to
  `io_resize_cb`. Both run on the surface's termio thread, in order, and must never block.
  Program output comes in through `ghostty_surface_io_feed`, which is exactly Exec's read-thread
  path (`processOutput` in ≤64 KiB slices, then `yieldToDemand`): never on the main thread, one
  feeder at a time, stopped before `ghostty_surface_free`.
- **No replies from the app side.** The daemon's terminal answers the program's queries (DA, DSR,
  CPR, XTVERSION, DECRQM, color and size queries, mode-set reports, …), in order with its output.
  In remote mode `StreamHandler.messageWriter` drops every reply with an **exhaustive** switch over
  `termio.Message` (no `else`), so an upstream tag added at a pin bump fails to compile until it's
  sorted into "reply" or "this side's state". CSI 21 t, which bypasses it, is cut at the source.
  Kept, because only the app has them: OSC 52 read replies and kitty OSC 5522 (both after the #55
  question), tmux control-mode commands, and the reports the app originates (focus, 2031, 2033,
  2048, ⌘K's FF).
- **Ignored in remote mode:** `command`, `env_vars`, `working_directory` and `initial_input` (and
  any configured `input`: the daemon types the plan's input once, never again on a reattach).
  `wait_after_command` still decides whether the surface stays after the exit.
- **Exit and process info.** `ghostty_surface_io_exited(surface, status, runtime_ms)` takes the
  path of a local child's exit (`process_exited`, "any key closes", the abnormal-exit stay, the
  close), but `Surface.childExited` writes and shows nothing: the daemon draws the exit message as
  VT into its own terminal and forwards it. `ghostty_surface_io_set_process_info(surface, pid,
  tty)` (main thread) sets what `ghostty_surface_foreground_pid`/`tty_name` return, so every
  existing caller works unchanged; the daemon sends them as metadata (no pty fd is passed). Lost in
  remote mode: Ghostty's password-input detection (Exec's termios timer).
- **Initial snapshot** (#109). `initial_snapshot`/`initial_snapshot_len` (GHOSTSNP bytes from
  libghostty-vt, borrowed during `ghostty_surface_new`) are decoded in `Termio.init` in place of
  `Terminal.init`, before any thread starts: READY and all history at once (no incremental entry
  point: a width change after READY drops the remaining history). The surface's own config defaults
  (colors, palette, default modes, cursor, scrollback limits and compression, kitty limits) are
  re-applied over the encoder's, the OSC 7 pwd is normalized from a `file://` URL to a path, the
  continuation (a sequence cut in half) is replayed once, and the restored title and pwd are
  reported to the apprt. The snapshot's grid is kept: Surface.init's resize and the app's first
  `set_size` are coalesced on the io thread, so a snapshot taken at the pane's grid needs no reflow
  (the self-test checks this; `remote surface:`).
- **Launch plan** (#111). `ghostty_surface_launch_plan(app, &config)` returns what
  `ghostty_surface_new` would exec for that config (argv, envp, cwd, raw input,
  `wait_after_command`, `abnormal_exit_ms`, the RLIMIT_NOFILE to restore), computed by Exec's own
  `Subprocess.init` without a pty or a fork, from the same environment snapshot a surface reads.
  Free it with `ghostty_launch_plan_free`. Main thread. Its env is the user's whole environment:
  never log it or write it to disk. What the spawner still owes (openpty with IUTF8, the cwd access
  check, the child's signal reset, `setsid` + `TIOCSCTTY`, the rlimit restore) is listed on #111;
  diff `Exec.Subprocess.start`, `Command.startPosix` and `pty.zig`'s `childPreExec` at each pin bump.

### ABI

- `ghostty_action_tag_e` gets one tag, last, and `ghostty_action_u` keeps its size (#89).
- **`ghostty_surface_config_s` grows**: `io_mode`, `io_write_cb`, `io_resize_cb`, `io_userdata`,
  `initial_snapshot`, `initial_snapshot_len` are appended after `context`, so older fields keep
  their offsets and `ghostty_surface_config_new()`/`ghostty_surface_inherited_config()` default
  them to an exec surface with no snapshot. The struct is passed by value from
  `ghostty_surface_config_new`, so Swift and the library must agree on its size: **the header is
  vendored with the library** (`Headers/ghostty.h` inside `GhosttyKit.xcframework`), and Dealer
  always compiles against the header of the library it links. Never mix a framework from one
  marker with Swift written for another; the marker check (below) catches a stale `vendor/`.
- New functions: `ghostty_surface_io_feed`, `ghostty_surface_io_exited`,
  `ghostty_surface_io_set_process_info`, `ghostty_surface_launch_plan`, `ghostty_launch_plan_free`,
  and the `ghostty_launch_plan_s` struct. Nothing existing changed signature.
- libghostty-vt gets no new API; it only shares the patched tree and the marker (#112).

### Marker

`build-ghosttykit.sh` always passes `-Dversion-string=X.Y.Z-<marker>+<pin12>`
(`1.4.0-dealer.2+83fb95624b04`), and `-Dlib-version-string=0.1.0-<marker>+<pin12>` to the
libghostty-vt build in the same tree (#112). `check-ghostty.sh`, the self-test and the app
(`GhosttyVersion.runtimeMarker`, banner; GhosttyKit only) require it, so a stock library at the
pinned commit, or one with an older patch level, fails the check instead of quietly lacking the
patch. The pre-release part only makes Ghostty's `release_channel` `tip`, which seeds nothing but
`auto-update-channel` (Sparkle, unused). Never put the marker after the hash:
`GhosttyVersion.commit(of:)` would then see no commit, and the banner would stay silent.

### Changing it

Edit the patch in a `git clone --shared` at the pin (apply `<pin12>.patch`, commit, apply the
runtime patch, commit, change, then `git diff <build-patch commit> HEAD` under the existing header),
bump the number in `runtime.version` and `GhosttyVersion.runtimeMarker` together (the self-test
compares them), and rebuild `vendor/`. A new marker breaks every branch still on the old one until
it rebases, so on a shared `vendor/` build into a staging directory first (`--out …/vendor-next`)
and swap it in with the merge.

### Removing it

- **Part 1 (OSC 7501):** once upstream's app runtime passes OSC 7501 on, drop its hunks
  (`action.zig`, `apprt/surface.zig`, gtk `application.zig`, the `program_status` parts of
  `stream_handler.zig`, `Surface.zig` and `ghostty.h`) and switch Dealer's Swift to upstream's action.
- **Part 2 (remote surfaces):** only together with persistent panes (#107). Delete
  `termio/Remote.zig` and its `.remote` arms, the `remote` flag and `alwaysMessageWriter` in
  `stream_handler.zig`, the snapshot decode in `Termio.zig` and `Options.zig`, the remote branch
  and the snapshot report in `Surface.init`, the `childExited` skip, `Exec.launchPlan`, the
  `execConfig`/`surfaceConfig`/`termioEnv` extractions (move the code back inline or keep them;
  they're behavior-neutral), the new `ghostty.h` fields and functions, and in Dealer
  `RemoteSurfaceIO.swift`, `LaunchPlan.swift`, `SelfTestRemoteSurface.swift` and the `remote:`
  parameters of `SurfaceView`/`Pane`/`makePane`. If upstream grows its own remote termio backend,
  port `RemoteSurfaceIO` to it instead.
- **Both gone:** bump the pin, delete `<pin12>.runtime.patch` and `runtime.version`, the marker
  block in `build-ghosttykit.sh` (use Ghostty's own version string again, with the `X.Y.Z+<hash>`
  fix-up at release tags, #85), and the marker checks in `check-ghostty.sh` and `GhosttyVersion`.

## Pin bumps

1. Bump `scripts/ghostty.version` as usual, and check out the new pin in a `git clone --shared`.
2. Rebase both patches: apply each old one in the clone (`git apply --3way`), fix the conflicts, and
   save `git diff` as `<newpin12>.patch` / `<newpin12>.runtime.patch` under the old header (keep one
   line per hunk, or per file for the runtime patch). Delete the old pin's files. Check whether
   upstream now passes OSC 7501 to the apprt itself; if so, drop part 1 (above). For part 2, see
   the pin-bump notes on #108, #109 and #111: new `termio.Message` tags (the exhaustive switch fails
   to compile), new replies that bypass `messageWriter`, `changeConfig` fields the snapshot restore
   must re-apply too, and new child-side steps in `Exec`'s `start()` the daemon must copy. A pin bump
   moves the app and the daemon together (the snapshot format has no compatibility promise).
3. Run `build-ghosttykit.sh`. If it reports a shaders.metal mismatch, regenerate on a Mac with Xcode
   (`--compile-metallib`) and commit the new `.metallib` and `.metallib.txt`. If it doesn't, copy the
   old metallib and provenance to the new names and update `pin=`.

## Verify

```sh
DEVELOPER_DIR=/Library/Developer/CommandLineTools scripts/build-ghosttykit.sh --out /tmp/gk
scripts/check-ghostty.sh /tmp/gk/GhosttyKit.xcframework /tmp/gk/GhosttyVt.xcframework
```

The same run builds libghostty-vt (`GhosttyVt.xcframework`, for dealer-daemon, #112) in the same
patched tree; it needs no metallib and no Xcode either.

Then build Dealer against it and run the self-test (see CLAUDE.md). To compare with the stock
build steps, run `--no-patch --out /tmp/gk-stock` with Xcode selected. The metallib embedded in both is
the same, and so are the xcframework layout and `Info.plist` keys.

## Removing this

Once it's gone, building `vendor/` needs full Xcode plus its Metal Toolchain
(`xcodebuild -downloadComponent MetalToolchain`).

1. Delete `scripts/ghostty-build/`.
2. In `scripts/build-ghosttykit.sh`, delete:
   - the block between the `Building without Xcode (#42)` and `end of the #42 block` banners;
   - the `--no-patch` and `--compile-metallib` lines in the usage comment, the option parser and the
     `NOPATCH=0`/`COMPILE_METALLIB=0` defaults;
   - the paragraph about the Command Line Tools in the header.
   Then make the `metal`/`xcodebuild` preflight unconditional, and set `EXTRA=` where the block was.
   Keep `clone_tree` above it: the runtime patch (#89) still builds in a temporary clone.
3. Remove the pointers to this README from `CLAUDE.md` and `README.md` (Building), and from
   the orchestrator's hand-off notes (`.git/coord/HANDOFF.md`, untracked).

## When it becomes unnecessary

- The iOS hunks went at the zig 0.16 pin bump (b1d9492cf, #43): upstream 7a171895d stopped building
  iOS libraries.
- At v1.4.0 (#85) the XCFrameworkStep hunk was rebased onto upstream's restructured step
  (`out_path` union, headers as directory args); the sh writer itself is unchanged.
- The rest goes if upstream adds a way to use a precompiled metallib and a path that doesn't need
  `xcodebuild`. Both would be reasonable to propose upstream. Until then, the patch is the only
  thing that can drift.
