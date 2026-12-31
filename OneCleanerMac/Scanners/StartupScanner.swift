import Foundation

/// Launch agents: programs macOS starts in the background at login. The person's own
/// (`~/Library/LaunchAgents`) can go to the Trash and are stopped then; those for all users in /Library are shown
/// locked, since only their app's uninstaller or an administrator removes them. Apple's are left out.
struct StartupScanner: Scanner {
    var categories: [CategoryID] { [.startup] }

    /// Login items added in System Settings can't be listed by an app; its own page shows and removes them.
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")

    func scan(_ context: ScanContext) async -> [CategoryID: ScanOutput] {
        var items: [CleanupItem] = []
        for (folder, own) in [(context.homePath("Library/LaunchAgents"), true), ("/Library/LaunchAgents", false),
                              ("/Library/LaunchDaemons", false)] {
            for name in FileInfo.children(folder).sorted()
            where name.hasSuffix(".plist") && !name.hasPrefix(".") && !name.hasPrefix("com.apple.") {
                if let item = Self.item(folder + "/" + name, own: own) { items.append(item) }
            }
        }
        // What the person can act on first, agents of apps that are gone at the top.
        let rank = { (item: CleanupItem) in item.lockedReason != nil ? 2 : item.safetyLevel == .safe ? 0 : 1 }
        return [.startup: ScanOutput(items: items.sorted { (rank($0), $0.title.lowercased()) < (rank($1), $1.title.lowercased()) })]
    }

    private static func item(_ path: String, own: Bool) -> CleanupItem? {
        guard let target = FileTarget(watching: path) else { return nil }
        let plist = NSDictionary(contentsOfFile: path)
        let label = plist?["Label"] as? String ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let program = LeftoversScanner.launchAgentProgram(path)
        // Gone only when its disk is there: a program on a drive that isn't connected may come back.
        let isGone = program.map { $0.hasPrefix("/") && !$0.hasPrefix("/Volumes/") && FileInfo.isMissing($0) } ?? false
        let app = program.flatMap(appName)
        let runsAtLogin = plist?["RunAtLoad"] as? Bool == true || plist?["KeepAlive"].map { $0 as? Bool != false } == true
        let when = runsAtLogin
            ? String(localized: "starts at login", comment: "Fact in a Startup Items row's detail line")
            : String(localized: "starts on a schedule or on demand", comment: "Fact in a Startup Items row's detail line")
        return CleanupItem(
            id: path, category: .startup, title: app ?? label,
            badge: isGone ? String(localized: "App is gone", comment: "Badge of a startup item whose program no longer exists")
                : own ? nil : String(localized: "All users", comment: "Badge of a startup item installed for every user of this Mac"),
            detail: [when, program.map(PathDisplay.abbreviated) ?? PathDisplay.abbreviated(path)].joined(separator: " · "),
            size: FileSizer.measure(path).bytes, removal: .trash([target]),
            lockedReason: own ? nil : String(localized: "For all users: remove it with the app's own uninstaller.",
                                             comment: "Why a startup item in /Library can't be selected"),
            date: FileInfo.modificationDate(path), safetyLevel: isGone ? .safe : .askAI
        )
    }

    /// "Slack" for a program inside `/Applications/Slack.app/Contents/…`.
    private static func appName(_ program: String) -> String? {
        guard let end = program.range(of: ".app/") else { return nil }
        return (String(program[..<end.lowerBound]) as NSString).lastPathComponent
    }

    /// Stops an agent whose file just went to the Trash; until then it would run on to the next login. Two files can carry
    /// the same label, so only when macOS started it from this one.
    static func stop(label: String, startedFrom path: String) async {
        let service = "gui/\(getuid())/\(label)"
        guard let loaded = try? await ProcessRunner.run("/bin/launchctl", ["print", service], timeout: .seconds(15)), loaded.succeeded,
              loaded.stdout.split(whereSeparator: \.isNewline)
                  .contains(where: { $0.trimmingCharacters(in: .whitespaces) == "path = " + path }) else { return }
        _ = try? await ProcessRunner.run("/bin/launchctl", ["bootout", service], timeout: .seconds(15))
    }

    /// The label of an agent of the person's own; nil for any other file.
    static func label(ofAgent path: String) -> String? {
        guard (path as NSString).deletingLastPathComponent == NSHomeDirectory() + "/Library/LaunchAgents", path.hasSuffix(".plist"),
              let label = NSDictionary(contentsOfFile: path)?["Label"] as? String,
              !label.isEmpty, !label.contains("/"), !label.hasPrefix("com.apple.") else { return nil }
        return label
    }
}
