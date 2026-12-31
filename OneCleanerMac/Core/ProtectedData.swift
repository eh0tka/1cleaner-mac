import Darwin
import Foundation

/// Data that looks like a cache or build output but isn't: sign-ins, files waiting to be uploaded, keys. Known from
/// what other open-source cleaners learned the hard way.
enum ProtectedData {
    /// A folder in `~/Library/Caches`, or an app's container or group (by its identifier), that is never offered.
    /// They are small, so a name matched too widely costs little space.
    static func isProtectedCache(_ name: String) -> Bool {
        let name = name.lowercased()
        return protectedNames.contains(name) || protectedParts.contains(where: name.contains)
            || systemInterface.contains(where: name.hasPrefix) || isSecurityAgent(name)
    }

    private static let protectedNames: Set<String> = [
        // Files a mounted remote disk hasn't uploaded yet.
        "rclone",
        // Browser profiles of AI agents, with their sign-ins.
        "ms-playwright-mcp",
        // Documents recovered after a crash.
        "adobe indesign", "adobe incopy", "temporaryitems", "cleanup at startup",
        // Terminal sessions and sockets of running services.
        "org.zellij-contributors.zellij", "cua-driver", "docker-secrets-engine",
        // Family Sharing, Apple ID, Home and app containers.
        "familycircle", "com.apple.akd", "com.apple.homed", "com.apple.homekit", "com.apple.containermanagerd",
        "com.apple.nsurlsessiond", "com.apple.passd",
    ]

    /// Accounts, passwords, payments and learned words: without them macOS asks for the keychain password again and
    /// again, and a wallet or an authenticator may keep its only copy here.
    private static let protectedParts = [
        "account", "icloud", "itunescloud", "appleid", "authkit", "authentication", "authorization", "identityservice", "keychain",
        "passkit", "screentime", "1password", "agilebits", "bitwarden", "lastpass", "dashlane", "keepass", "authy",
        "yubico", "wallet", "inputmethod",
    ]

    /// Parts of macOS that are always running; their windows can stay blank until the next login.
    private static let systemInterface = [
        "com.apple.finder", "com.apple.dock", "com.apple.controlcenter", "com.apple.systempreferences",
        "com.apple.systemsettings", "com.apple.settings",
    ]

    /// Company security and management agents report a removed file as an attack.
    static func isSecurityAgent(_ name: String) -> Bool {
        let name = name.lowercased()
        return ["com.crowdstrike.", "com.sentinelone.", "com.sentinel-labs.", "com.eset.", "com.jamf.", "com.jamfsoftware.",
                "com.paloaltonetworks.", "com.cisco.anyconnect", "com.cisco.secureclient"].contains(where: name.hasPrefix)
    }

    /// Caches that may hold more than a cache (installed browsers, a Java the shell uses, R packages, music saved for
    /// offline, Adobe's recovery files): Ask AI instead of Safe.
    static func isMoreThanCache(_ name: String) -> Bool {
        let name = name.lowercased()
        return ["cypress", "camoufox", "ms-playwright-go", "coursier", "org.r-project.r", "com.spotify.client"].contains(name)
            || name.hasPrefix("adobe") || name.hasPrefix("com.adobe.")
    }

    /// Keys and state files that may exist nowhere else, found inside a build folder: a Solana program's key in
    /// `target/deploy`, a signing keystore, Terraform's record of what it created.
    static func isKeyFile(_ name: String) -> Bool {
        let name = name.lowercased()
        return ["-keypair.json", ".jks", ".keystore", ".p12", ".p8", ".kdbx", ".tfstate", ".tfstate.backup"]
            .contains(where: name.hasSuffix)
    }

    static func holdsKeyFile(_ folder: String) -> Bool {
        var found = false
        FileSizer.walk(folder) { entry in
            guard Int32(entry.pointee.fts_info) == FTS_F, isKeyFile(entry.name) else { return .continue }
            found = true
            return .stop
        }
        return found
    }

    /// The folder itself or one above it, up to the home folder or the disk, is synced.
    static func isInSyncedFolder(_ path: String) -> Bool {
        var folder = path
        while folder != NSHomeDirectory(), folder != "/", !folder.isEmpty {
            if isSyncedFolder(folder) { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    /// Marks a folder that Syncthing, Resilio Sync or Synology Drive syncs under any name: a file removed there is
    /// removed on the other devices too.
    static func isSyncedFolder(_ path: String) -> Bool {
        ["/.stfolder", "/.sync/ID", "/.SynologyWorkingDirectory"].contains { FileInfo.exists(path + $0) }
    }
}
