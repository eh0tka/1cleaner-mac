import Darwin
import Foundation
import os

/// Old versions of languages and SDKs that version managers keep side by side. Offered only when
/// nothing found selects them: never the newest of a manager, never one that the shell's default, a project in the
/// scan folders or a virtual environment points to. Ask AI, since a project outside the scan folders may pin one.
enum ToolchainScanner {
    struct Manager: Sendable {
        let name: String
        let folder: String
    }

    struct Family: Sendable {
        let title: String
        /// Names of the tool in `.tool-versions` and `mise.toml`.
        let names: [String]
        let managers: [Manager]
        /// Files in a project (or the home folder) that hold a version of this tool and nothing else.
        let files: [String]
        /// The managers' own default, relative to the home folder; `*` as in `Location`.
        let defaults: [String]
    }

    static let families: [Family] = [
        Family(title: "Node.js", names: ["node", "nodejs"], managers: [
            Manager(name: "nvm", folder: ".nvm/versions/node"), Manager(name: "fnm", folder: ".local/share/fnm/node-versions"),
            Manager(name: "fnm", folder: "Library/Application Support/fnm/node-versions"),
            Manager(name: "mise", folder: ".local/share/mise/installs/node"), Manager(name: "Volta", folder: ".volta/tools/image/node"),
            Manager(name: "asdf", folder: ".asdf/installs/nodejs"), Manager(name: "nodenv", folder: ".nodenv/versions"),
        ], files: [".nvmrc", ".node-version"], defaults: [
            ".nvm/alias/default", ".nodenv/version",
            // Volta runs each global package on the Node it was installed with.
            ".volta/tools/user/platform.json", ".volta/tools/user/packages/*.json",
        ]),
        Family(title: "Python", names: ["python"], managers: [
            Manager(name: "pyenv", folder: ".pyenv/versions"), Manager(name: "uv", folder: ".local/share/uv/python"),
            Manager(name: "mise", folder: ".local/share/mise/installs/python"), Manager(name: "asdf", folder: ".asdf/installs/python"),
        ], files: [".python-version"], defaults: [".pyenv/version", ".config/uv/.python-version"]),
        Family(title: "Ruby", names: ["ruby"], managers: [
            Manager(name: "rbenv", folder: ".rbenv/versions"), Manager(name: "RVM", folder: ".rvm/rubies"),
            Manager(name: "mise", folder: ".local/share/mise/installs/ruby"), Manager(name: "asdf", folder: ".asdf/installs/ruby"),
        ], files: [".ruby-version"], defaults: [".rbenv/version", ".rvm/config/alias"]),
        Family(title: "Java", names: ["java"], managers: [
            Manager(name: "SDKMAN!", folder: ".sdkman/candidates/java"), Manager(name: "mise", folder: ".local/share/mise/installs/java"),
            Manager(name: "asdf", folder: ".asdf/installs/java"),
        ], files: [".java-version", ".sdkmanrc"], defaults: []),
        Family(title: "Rust", names: ["rust"], managers: [Manager(name: "rustup", folder: ".rustup/toolchains")],
               files: ["rust-toolchain", "rust-toolchain.toml"], defaults: [".rustup/settings.toml"]),
        Family(title: "Flutter", names: ["flutter"], managers: [Manager(name: "FVM", folder: "fvm/versions")],
               files: [".fvmrc", "fvm_config.json"], defaults: []),
    ]

    /// Files of asdf and mise in the home folder that name versions of several tools.
    static let sharedDefaults = [
        ".tool-versions", ".config/mise/config.toml", ".config/mise/config.local.toml", ".config/mise/conf.d/*.toml", ".config/mise.toml",
    ]
    private static let ownPins = Set(families.flatMap(\.files))
    /// Volta keeps a project's Node in its package.json; collected only where Volta is.
    static let voltaNode = ".volta/tools/image/node"

    /// The same kind of file in a project: `.tool-versions`, `mise.toml`, `.mise.local.toml`, `mise/config.toml`.
    private static func isShared(_ name: String, _ path: String) -> Bool {
        name == ".tool-versions" || name.hasSuffix(".toml") && (name.hasPrefix("mise.") || name.hasPrefix(".mise.")
            || name == "config.toml" && path.hasSuffix("/mise/config.toml"))
    }

    /// A file the project walk collects, since it selects versions.
    static func isPin(_ name: String, path: @autoclosure () -> String) -> Bool {
        ownPins.contains(name) || (name.hasSuffix(".toml") || name == ".tool-versions") && isShared(name, path())
    }

    /// Virtual environments made by tools outside the projects, one folder each.
    static let environmentFolders = [
        ".local/share/uv/tools/*", ".local/pipx/venvs/*", ".local/share/pipx/venvs/*", ".virtualenvs/*", ".local/share/virtualenvs/*",
        "Library/Caches/pypoetry/virtualenvs/*", ".pyenv/versions/*", ".pyenv/versions/*/envs/*",
    ]
    /// Where a link may start a version's program: fnm's and FVM's default, `uv python install --default`, a link made by hand.
    private static let linkFolders = [".local/share/fnm/aliases/*", "Library/Application Support/fnm/aliases/*", "fvm/default",
                                      ".local/bin/*", "bin/*"]
    private static let systemLinkFolders = ["/usr/local/bin/*", "/opt/homebrew/bin/*"]
    /// Where a version may be written by hand: `nvm use 18`, `JAVA_HOME=…/17.0.9-tem`, a launch agent's `node`.
    private static let shellFiles = [".zshrc", ".zprofile", ".zshenv", ".zlogin", ".bashrc", ".bash_profile", ".profile",
                                     ".config/fish/config.fish", ".config/fish/conf.d/*.fish"]
    private static let agentFiles = ["/Library/LaunchAgents/*.plist", "/Library/LaunchDaemons/*.plist"]

    struct Candidate: Sendable {
        let family: String
        let manager: String
        let path: String
    }

    /// What the last walk of the scan folders found, read again right before a removal.
    private static let found = OSAllocatedUnfairLock(initialState: (pins: [String](), environments: [String]()))

    /// - Parameters:
    ///   - pins: version files the walk of the scan folders found.
    ///   - environments: virtual environments it found.
    static func scan(_ context: ScanContext, pins: [String], environments: [String]) async -> ScanOutput {
        found.withLock { $0 = (pins, environments) }
        let items: [CleanupItem?] = await Concurrency.map(await oldVersions(home: context.home)) { candidate -> CleanupItem? in
            let measurement = FileSizer.measure(candidate.path, progress: context.progress)
            guard measurement.rootReadable, var target = FileTarget(path: candidate.path) else { return nil }
            target.checksProcesses = true
            target.oldVersion = .toolchain
            let name = (candidate.path as NSString).lastPathComponent
            let version = number(name).map { $0.map(String.init).joined(separator: ".") } ?? name
            // Node's own two tools don't count; fnm keeps the version one folder deeper.
            let packages = ["/lib/node_modules", "/installation/lib/node_modules"].flatMap { FileInfo.children(candidate.path + $0) }
                .filter { !["npm", "corepack"].contains($0) }.count
            return CleanupItem(
                id: candidate.path, category: .toolchains, title: candidate.family + " " + version, badge: candidate.manager,
                detail: PathDisplay.abbreviated(candidate.path) + (packages == 0 ? "" : " · "
                    + String(localized: "\(packages) global packages go with it",
                             comment: "Fact in an Old Tool Versions row: npm packages installed globally into this Node.js version")),
                size: measurement.bytes, removal: .trash([target]), date: FileInfo.modificationDate(candidate.path)
            )
        }
        return ScanOutput(items: items.compactMap { $0 }.sorted { $0.size > $1.size })
    }

    /// Nothing selected this version since the scan, and a newer one is still there.
    static func isStillOld(_ path: String) async -> Bool {
        await oldVersions(home: NSHomeDirectory()).contains { $0.path == path }
    }

    /// The versions nothing selects. Whatever can't be told (ps gives no answer, a file says `lts`) keeps them all.
    private static func oldVersions(home: String) async -> [Candidate] {
        guard let running = await BuildActivity.processes() else { return [] }
        func files(_ patterns: [String]) -> [String] { patterns.flatMap { LocationScanner.expand(home + "/" + $0) } }
        let (pins, environments) = found.withLock { $0 }
        let bases = pythonBases(environments + files(environmentFolders))
        let links = Set((files(linkFolders) + systemLinkFolders.flatMap(LocationScanner.expand))
            .filter(FileInfo.isSymbolicLink).compactMap(TemporaryScanner.canonical))
        let shared = (files(sharedDefaults) + pins.filter { isShared(($0 as NSString).lastPathComponent, $0) }).compactMap(text)
        let shell = files(shellFiles).compactMap(text).joined(separator: "\n")
            .split(whereSeparator: \.isNewline).filter { !$0.drop(while: \.isWhitespace).hasPrefix("#") }.map(String.init)
        let written = shell + (files(["Library/LaunchAgents/*.plist"]) + agentFiles.flatMap(LocationScanner.expand)).compactMap(text)

        var result: [Candidate] = []
        for family in families {
            let own = files(family.defaults + family.files)
                + pins.filter { family.files.contains(($0 as NSString).lastPathComponent) }
            var selected = Set(own.compactMap(text).flatMap(versions(in:)))
            for file in shared { selected.formUnion(versions(in: file, of: family.names)) }
            if family.names.contains("node") {
                selected.formUnion(pins.filter { $0.hasSuffix("/package.json") }.compactMap(voltaVersion))
            }
            let commands = family.managers.map { $0.name == "SDKMAN!" ? "sdk" : $0.name.lowercased() }
            for line in shell where commands.contains(where: line.lowercased().contains) {
                selected.formUnion(versions(in: line).filter { number($0) != nil })
            }
            let nvm = family.names.contains("node") ? nvmVersions(selected, home: home) : (versions: selected, isUnclear: false)

            for manager in family.managers {
                let isNvm = manager.name == "nvm"
                // `lts` and the like name a version only the manager knows; nvm keeps the answer in a file.
                if isNvm ? nvm.isUnclear : selected.contains(where: followsReleases) { continue }
                let selected = isNvm ? nvm.versions : selected
                let folder = home + "/" + manager.folder
                // A link (`current`, `3.12`, fnm's alias) is a name for a version, not one of its own.
                let entries = FileInfo.children(folder).map { folder + "/" + $0 }
                let used = bases.union(links).union(entries.filter(FileInfo.isSymbolicLink).compactMap(TemporaryScanner.canonical))
                let installed = entries.filter { path in
                    // A virtual environment next to the versions, or a version that holds some, isn't only a version.
                    !FileInfo.isSymbolicLink(path) && FileInfo.isDirectory(path) && !FileInfo.exists(path + "/pyvenv.cfg")
                        && FileInfo.children(path + "/envs").isEmpty
                }.compactMap { path in number((path as NSString).lastPathComponent).map { (path: path, version: $0) } }
                for (_, versions) in Dictionary(grouping: installed, by: { line(($0.path as NSString).lastPathComponent) }) {
                    guard let newest = versions.map(\.version).max(by: { $0.lexicographicallyPrecedes($1) }) else { continue }
                    for (path, version) in versions where version != newest {
                        let name = (path as NSString).lastPathComponent
                        let isSelected = selected.contains { pin in
                            name == pin || name.hasPrefix(pin + "-") || number(pin).map { version.starts(with: $0) } == true
                        } || written.contains { BuildActivity.names("/" + name, in: $0) }
                        // Links and environments name the real folder, also when the home folder is reached through a link.
                        let places = [path, TemporaryScanner.canonical(path) ?? path]
                        let isUsed = places.contains { place in used.contains { $0 == place || $0.hasPrefix(place + "/") } }
                            || running.contains { BuildActivity.names(path, in: $0.program) || BuildActivity.names(path, in: $0.command) }
                        if !isSelected, !isUsed {
                            result.append(Candidate(family: family.title, manager: manager.name, path: path))
                        }
                    }
                }
            }
        }
        return result
    }

    /// A small file's text. Only a regular file, also behind a link: a pipe would wait for a writer.
    static func text(_ path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size < 1_000_000,
              let data = try? file.read(upToCount: 1_000_000) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `lts/*`, `lts-iron`, mise's `sub-1:latest`: another version after every release.
    private static func followsReleases(_ pin: String) -> Bool { pin.hasPrefix("lts") || pin.hasPrefix("sub-") }

    /// nvm's aliases followed to the end: `default` → `lts/*` → `lts/jod` → `v22.11.0`.
    private static func nvmVersions(_ pins: Set<String>, home: String) -> (versions: Set<String>, isUnclear: Bool) {
        var result = pins
        var open = Array(pins)
        var isUnclear = false
        while let alias = open.popLast() {
            guard !alias.contains(".."), let target = text(home + "/.nvm/alias/" + alias) else {
                if followsReleases(alias) { isUnclear = true }
                continue
            }
            for version in versions(in: target) {
                if result.insert(version).inserted { open.append(version) }
                // The alias may be ahead of what is installed: then the installed one of that line counts.
                if followsReleases(alias), let major = number(version)?.first { result.insert(String(major)) }
            }
        }
        return (result, isUnclear)
    }

    /// `"volta": { "node": "18.20.4" }` in a package.json.
    private static func voltaVersion(_ path: String) -> String? {
        guard let text = text(path), text.contains("\"volta\""),
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        return (json["volta"] as? [String: Any])?["node"] as? String
    }

    /// Versions of one line replace one another; a nightly, a preview or another implementation (`pypy-`, `zulu-`) doesn't
    /// replace a release.
    private static func line(_ name: String) -> String {
        let prefix = name.prefix { !$0.isNumber }
        let isPreview = name.contains(/[-.\d](?:rc|alpha|beta|preview|dev|pre)|\d[ab]\d/)
        return (prefix == "v" ? "" : prefix) + (isPreview ? "preview" : "")
    }

    /// Everything in a one-tool file that can be a version: words and quoted strings, without `v` and range signs.
    static func versions(in text: String) -> [String] {
        text.split { $0.isWhitespace || "\"'=,:;@()[]{}".contains($0) }.compactMap { word in
            let version = word.drop { "v^~<>=".contains($0) }
            return version.isEmpty || word.hasPrefix("#") ? nil
                : String(version.hasPrefix("ruby-") ? version.dropFirst(5) : version)
        }
    }

    /// The versions of one tool in a file for many: `nodejs 18.1.0 16`, `python = ["3.12", "3.11"]` also over several
    /// lines, and everything in a table of its own (`[tools.node]`).
    static func versions(in text: String, of names: [String]) -> [String] {
        var result: [String] = []
        var isOwnTable = false
        var isOpen = false
        for line in text.split(whereSeparator: \.isNewline) {
            let words = versions(in: String(line))
            let isHeader = !isOpen && line.drop(while: \.isWhitespace).hasPrefix("[")
            // The key, also as `core:node`, `node.version` or `[tools."node"]`.
            let isOwn = words.prefix(isHeader ? words.count : 2)
                .contains { !Set($0.split(separator: ".").map(String.init)).isDisjoint(with: names) }
            if isHeader {
                isOwnTable = isOwn
            } else if isOpen || isOwn || isOwnTable {
                result += words
                isOpen = (isOpen || line.contains("[")) && !line.contains("]")
            }
        }
        return result
    }

    /// `v18.20.8` → 18, 20, 8; `cpython-3.12.4-macos-aarch64-none` → 3, 12, 4; nil for `stable-aarch64-apple-darwin`.
    static func number(_ name: String) -> [Int]? {
        guard let match = name.firstMatch(of: /^(?:v|[a-z]+-)?(\d+(?:[.-]\d+)*)/) else { return nil }
        return match.1.split { $0 == "." || $0 == "-" }.compactMap { Int($0) }
    }

    /// By the version in the folder's name, or by date when it has none.
    static func isOlder(_ first: String, _ second: String) -> Bool {
        if let a = number((first as NSString).lastPathComponent), let b = number((second as NSString).lastPathComponent), a != b {
            return a.lexicographicallyPrecedes(b)
        }
        return (FileInfo.modificationDate(first) ?? .distantPast) < (FileInfo.modificationDate(second) ?? .distantPast)
    }

    /// Where the Python of each virtual environment lives (`home = …/3.11.4/bin` in its pyvenv.cfg), also behind links.
    private static func pythonBases(_ environments: [String]) -> Set<String> {
        var result = Set<String>()
        for environment in environments {
            guard let config = text(environment + "/pyvenv.cfg") else { continue }
            for line in config.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, parts[1].hasPrefix("/") else { continue }
                result.insert(parts[1])
                if let real = TemporaryScanner.canonical(parts[1]) { result.insert(real) }
            }
        }
        return result
    }
}
