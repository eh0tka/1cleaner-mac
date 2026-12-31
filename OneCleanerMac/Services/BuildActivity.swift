import AppKit
import Darwin
import os

/// Whether a running process uses a folder, read from the processes' programs and command lines: compilers, dev
/// servers and Python name the folder they work in. Checked right before removal, since a build is short. A program
/// started with a relative path (`node server.js`) isn't recognized: every shell and editor sits in a project folder
/// too, so its working folder proves nothing.
enum BuildActivity {
    /// Why `path` can't be removed now; nil for a path that isn't build output or isn't in use.
    static func problem(_ path: String) async -> String? {
        let gradleHome = NSHomeDirectory() + "/.gradle/"
        guard path.hasPrefix(gradleHome) || path.contains("/DerivedData") || path.hasSuffix("/.npm/_npx")
                || ProjectScanner.buildFolderNames.contains((path as NSString).lastPathComponent) else { return nil }
        guard let processes = await processes() else { return noAnswer }
        // The daemon keeps the shared caches open between builds, without naming them; Gradle versions and Javas
        // in use are named in its command line.
        if path.hasPrefix(gradleHome + "caches") || path.hasPrefix(gradleHome + "daemon"),
           processes.contains(where: { $0.command.contains("GradleDaemon") }) {
            return String(localized: "A Gradle daemon is running. Stop it with `gradle --stop`, then try again.",
                          comment: "Why Gradle's caches can't be removed now; keep the command as is")
        }
        return inUse(path, by: processes)
    }

    /// Why a program's folder (a version of Node, an agent's old version) can't be removed now.
    static func programProblem(_ path: String) async -> String? {
        guard let processes = await processes() else { return noAnswer }
        return inUse(path, by: processes)
    }

    private static func inUse(_ path: String, by processes: [Running]) -> String? {
        guard let user = processes.first(where: { names(path, in: $0.program) || names(path, in: $0.command) }) else { return nil }
        // The app's name, or the program's file name.
        let name = NSRunningApplication(processIdentifier: user.pid)?.localizedName
            // Another user's process tells only its command line.
            ?? ((user.program.isEmpty ? String(user.command.prefix { $0 != " " }) : user.program) as NSString).lastPathComponent
        return String(localized: "In use by \(name). Quit it or wait until it finishes, then try again.",
                      comment: "Why a build folder can't be removed now; %@ is a running program such as node or xcodebuild")
    }

    private static var noAnswer: String {
        String(localized: "The tool didn't answer in time.", comment: "Error when a command-line tool (docker, xcrun) times out")
    }

    /// The path itself or something in it, not a neighbour whose name starts the same (`build` and `build-tools`).
    static func names(_ path: String, in command: String) -> Bool {
        var rest = command[...]
        while let found = rest.range(of: path, options: .literal) {
            guard let next = rest[found.upperBound...].first, next.isLetter || next.isNumber || "-_.".contains(next)
            else { return true }
            rest = rest[found.upperBound...]
        }
        return false
    }

    struct Running: Sendable {
        let pid: pid_t
        /// The program's real path; empty for another user's process.
        let program: String
        let command: String
    }

    /// Kept for half a second: both checks of one item share it, the next item gets a new one.
    private static let recent = OSAllocatedUnfairLock<(at: ContinuousClock.Instant, processes: [Running])?>(initialState: nil)

    /// Every process, nil when they can't be read.
    static func processes() async -> [Running]? {
        if let cached = recent.withLock({ $0 }), cached.at.duration(to: .now) < .milliseconds(500) { return cached.processes }
        // UTF-8, or ps writes every other letter of a path as an escape.
        guard let output = try? await ProcessRunner.run("/bin/ps", ["-axww", "-o", "pid=,command="], timeout: .seconds(10),
                                                        extraEnvironment: ["LC_ALL": "en_US.UTF-8"]),
              output.succeeded else { return nil }
        let processes = output.stdout.split(separator: "\n").compactMap { line -> Running? in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let pid = pid_t(parts[0]) else { return nil }
            return Running(pid: pid, program: program(of: pid), command: String(parts[1]))
        }
        recent.withLock { $0 = (.now, processes) }
        return processes
    }

    /// A command line can't tell where a program's path ends, and a tool started through a link names only the link.
    private static func program(of pid: pid_t) -> String {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
        return length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : ""
    }
}
