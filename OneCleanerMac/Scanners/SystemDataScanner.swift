import Foundation

/// System Data: what of it can go from here (Time Machine's local snapshots, wallpaper videos,
/// macOS installers), and what the rest consists of, measured where macOS lets an app read it.
struct SystemDataScanner: Scanner {
    var categories: [CategoryID] { [.systemData] }

    static let tmutil = "/usr/bin/tmutil"

    func scan(_ context: ScanContext) async -> [CategoryID: ScanOutput] {
        var items: [CleanupItem] = []
        let snapshots = await Self.snapshots() ?? []
        if !snapshots.isEmpty {
            items.append(CleanupItem(
                id: "snapshots:local", category: .systemData,
                title: String(localized: "Time Machine snapshots on this Mac (\(snapshots.count))",
                              comment: "System Data row title; %lld is the number of snapshots"),
                detail: String(localized: "Let you restore recent files without the backup disk; macOS also deletes them itself after a day",
                               comment: "System Data row detail for Time Machine's local snapshots"),
                // macOS doesn't tell how much each one holds.
                size: 0, removal: .localSnapshots(snapshots), safetyLevel: .askAI
            ))
        }
        let videos = context.homePath("Library/Application Support/com.apple.wallpaper/aerials/videos")
        let targets = FileInfo.children(videos).filter { $0.hasSuffix(".mov") }.compactMap { FileTarget(path: videos + "/" + $0) }
        if !targets.isEmpty {
            items.append(CleanupItem(
                id: videos, category: .systemData,
                title: String(localized: "Wallpaper and screen saver videos (\(targets.count))",
                              comment: "System Data row title; %lld is the number of downloaded aerial videos"),
                detail: String(localized: "macOS downloads the one you use again", comment: "System Data row detail for aerial videos"),
                size: targets.reduce(0) { $0 + FileSizer.measure($1.path).bytes }, removal: .trash(targets), safetyLevel: .askAI
            ))
        }
        for name in FileInfo.children("/Applications") where name.hasPrefix("Install macOS") && name.hasSuffix(".app") {
            let path = "/Applications/" + name
            guard let target = FileTarget(path: path) else { continue }
            items.append(CleanupItem(
                id: path, category: .systemData, title: (name as NSString).deletingPathExtension,
                detail: String(localized: "macOS installer; Apple offers it for download again", comment: "System Data row detail"),
                size: FileSizer.measure(path, progress: context.progress).bytes, removal: .trash([target]),
                date: FileInfo.modificationDate(path), safetyLevel: .askAI
            ))
        }
        return [.systemData: ScanOutput(items: items.sorted { $0.size > $1.size }, facts: await Self.facts(context))]
    }

    /// Dates of Time Machine's local snapshots of the startup disk; nil when tmutil can't tell. Never the snapshots
    /// macOS makes for its own updates (`com.apple.os.update-…`).
    static func snapshots() async -> [String]? {
        guard let output = try? await ProcessRunner.run(tmutil, ["listlocalsnapshots", "/"], timeout: .seconds(20)),
              output.succeeded else { return nil }
        return output.stdout.split(whereSeparator: \.isNewline).compactMap { line in
            line.firstMatch(of: /^com\.apple\.TimeMachine\.(\d{4}-\d{2}-\d{2}-\d{6})/).map { String($0.1) }
        }
    }

    private static func facts(_ context: ScanContext) async -> [SystemFact] {
        let assets = "/System/Library/AssetsV2"
        let simulators = [assets + "/com_apple_MobileAsset_iOSSimulatorRuntime"]
        let documentation = [assets + "/com_apple_MobileAsset_AppleDeveloperDocumentation"]
        let otherAssets = FileInfo.children(assets).map { assets + "/" + $0 }
            .filter { !simulators.contains($0) && !documentation.contains($0) }
        // Two of these folders hold most of the files, so all at once takes as long as the largest.
        let sizes = await Concurrency.map([
            simulators, documentation, otherAssets, ["/private/var/db/diagnostics", "/private/var/db/uuidtext"],
            ["/private/var/vm", "/System/Volumes/VM"], ["/private/var/folders"], ["/Library"],
        ], limit: 4) { paths in
            paths.reduce(Int64(0)) { $0 + FileSizer.measure($1, progress: context.progress).bytes }
        }
        let facts = [
            SystemFact(id: "runtimes",
                       title: String(localized: "iOS versions for simulators", comment: "Part of System Data"),
                       detail: String(localized: "Remove the ones you don't use in Simulators", comment: "Part of System Data; Simulators is a section"),
                       systemImage: "iphone", bytes: sizes[0], category: .simulators),
            SystemFact(id: "documentation",
                       title: String(localized: "Xcode's documentation", comment: "Part of System Data"),
                       detail: String(localized: "Downloaded and updated by Xcode", comment: "Part of System Data"),
                       systemImage: "book", bytes: sizes[1]),
            SystemFact(id: "assets",
                       title: String(localized: "Siri, Apple Intelligence, dictionaries and fonts", comment: "Part of System Data"),
                       detail: String(localized: "macOS downloads and protects them; no app can remove them", comment: "Part of System Data"),
                       systemImage: "waveform", bytes: sizes[2]),
            SystemFact(id: "logs",
                       title: String(localized: "System log", comment: "Part of System Data"),
                       detail: String(localized: "macOS deletes the oldest entries itself", comment: "Part of System Data"),
                       systemImage: "doc.text", bytes: sizes[3]),
            SystemFact(id: "memory",
                       title: String(localized: "Memory kept on the disk", comment: "Part of System Data: swap and the sleep image"),
                       detail: String(localized: "Grows with open apps; restarting the Mac makes it smaller", comment: "Part of System Data"),
                       systemImage: "memorychip", bytes: sizes[4]),
            SystemFact(id: "temporary",
                       title: String(localized: "Temporary files of macOS and apps", comment: "Part of System Data"),
                       detail: String(localized: "Old ones are in Temporary Files", comment: "Part of System Data; Temporary Files is a section"),
                       systemImage: "hourglass", bytes: sizes[5], category: .temporary),
            SystemFact(id: "shared",
                       title: String(localized: "Files apps keep for all users", comment: "Part of System Data: the /Library folder"),
                       detail: String(localized: "In /Library; an app's own uninstaller removes its part", comment: "Part of System Data"),
                       systemImage: "person.2", bytes: sizes[6]),
        ]
        return facts.filter { ($0.bytes ?? 0) >= 50_000_000 }.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) } + [
            SystemFact(id: "unmeasured",
                       title: String(localized: "Search index, file versions and update files", comment: "Part of System Data"),
                       detail: String(localized: "macOS manages them and doesn't show their size to apps", comment: "Part of System Data"),
                       systemImage: "magnifyingglass"),
        ]
    }
}
