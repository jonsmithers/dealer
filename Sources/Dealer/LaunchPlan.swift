import AppKit
import GhosttyKit

/// What `ghostty_surface_new` would exec for a pane (#111, #113): argv, environment, cwd and
/// initial input, computed by libghostty's own launch code (`Subprocess.init`: the `login`
/// wrapper, shell integration, TERM/TERMINFO, the config's `env`) without a pty or a fork. The
/// daemon (#114) spawns it; #115 hands it over. Built from the same `SurfaceView.withConfig` as a
/// surface, so a plan can't drift from the pane it stands for.
///
/// **`env` holds the user's whole environment, secrets included.** It goes over the pane's Unix
/// socket only: never log it, print it or write it to disk, in code or tests.
struct LaunchPlan: Equatable {
    struct Nofile: Equatable {
        var cur: UInt64, max: UInt64
    }

    var argv: [String]
    /// "KEY=VALUE", in ghostty's order.
    var env: [String]
    /// Nil: the spawner's own cwd (ghostty dropped a directory it can't open).
    var cwd: String?
    /// Raw bytes to write to the pty once, right after the spawn (never again on a reattach).
    var input: Data
    var waitAfterCommand: Bool
    /// `abnormal-command-exit-runtime`: a shorter run counts as a failed launch.
    var abnormalExitMs: UInt32
    /// The `GHOSTTY_SURFACE_ID` in `env` (the plan's own; a surface created later has another).
    var surfaceID: UInt64
    /// The RLIMIT_NOFILE the child restores (libghostty raised the app's own), or nil.
    var nofile: Nofile?

    /// Same arguments as `SurfaceView.init`. Main thread (it reads the app's config, as
    /// `ghostty_surface_new` does). Nil without a ghostty app or when libghostty can't plan.
    static func make(workingDirectory: String?, env: [String: String], command: String? = nil,
                     input: String? = nil) -> LaunchPlan? {
        guard let app = GhosttyRuntime.shared.app else { return nil }
        return SurfaceView.withConfig(workingDirectory: workingDirectory, env: env, command: command, input: input) { cfg in
            guard let p = ghostty_surface_launch_plan(app, &cfg) else { return nil }
            defer { ghostty_launch_plan_free(p) }
            return LaunchPlan(p.pointee)
        }
    }

    /// The plan for a new pane with this id, as `Pane.init` would create it.
    static func forPane(id: Int, workingDirectory: String?, command: String? = nil,
                        input: String? = nil) -> LaunchPlan? {
        make(workingDirectory: workingDirectory ?? Demo.workingDirectory, env: Pane.childEnvironment(id),
             command: command, input: input)
    }

    init(argv: [String], env: [String], cwd: String?, input: Data, waitAfterCommand: Bool,
         abnormalExitMs: UInt32, surfaceID: UInt64, nofile: Nofile?) {
        self.argv = argv
        self.env = env
        self.cwd = cwd
        self.input = input
        self.waitAfterCommand = waitAfterCommand
        self.abnormalExitMs = abnormalExitMs
        self.surfaceID = surfaceID
        self.nofile = nofile
    }

    init(_ c: ghostty_launch_plan_s) {
        func strings(_ v: UnsafePointer<UnsafePointer<CChar>?>?, _ n: Int) -> [String] {
            guard let v else { return [] }
            return (0..<n).compactMap { v[$0].map { String(cString: $0) } }
        }
        self.init(argv: strings(c.argv, c.argc),
                  env: strings(c.envp, c.envc),
                  cwd: c.cwd.map { String(cString: $0) },
                  input: c.input.map { Data(bytes: $0, count: c.input_len) } ?? Data(),
                  waitAfterCommand: c.wait_after_command,
                  abnormalExitMs: c.abnormal_exit_ms,
                  surfaceID: c.surface_id,
                  nofile: c.nofile_restore ? Nofile(cur: c.nofile_cur, max: c.nofile_max) : nil)
    }

    /// The variable names, in order (safe to show; the values aren't).
    var envNames: [String] {
        env.map { kv in kv.firstIndex(of: "=").map { String(kv[..<$0]) } ?? kv }
    }

    /// One variable's value, or nil.
    func value(of name: String) -> String? {
        let prefix = name + "="
        return env.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }
}

extension LaunchPlan: CustomStringConvertible, CustomDebugStringConvertible {
    /// Never the environment's values: a plan printed by accident must not leak secrets.
    var description: String {
        "LaunchPlan(argv: \(argv), env: \(env.count) variables, cwd: \(cwd ?? "nil"), input: \(input.count) bytes, "
            + "wait: \(waitAfterCommand), abnormal: \(abnormalExitMs) ms, nofile: \(nofile.map { "\($0.cur)/\($0.max)" } ?? "nil"))"
    }
    var debugDescription: String { description }
}
