import Darwin
import Foundation
import MacUninstallCore

/// Verified identity of the calling XPC process.
public struct CallerIdentity: Sendable, Equatable {
    public var uid: uid_t
    public var gid: gid_t
    public var home: String

    public init(uid: uid_t, gid: gid_t, home: String) {
        self.uid = uid
        self.gid = gid
        self.home = home
    }

    /// Reads the effective UID from the current XPC connection and resolves its
    /// group ID and home directory via `getpwuid`. Fails closed (`nil`) when there
    /// is no active XPC connection or the UID has no passwd entry.
    public static func currentFromXPC() -> CallerIdentity? {
        guard let connection = NSXPCConnection.current() else { return nil }
        return fromUID(connection.effectiveUserIdentifier)
    }

    public static func fromUID(_ uid: uid_t) -> CallerIdentity? {
        guard let entry = getpwuid(uid), let dirPtr = entry.pointee.pw_dir else {
            return nil
        }
        let home = String(cString: dirPtr)
        guard !home.isEmpty, home.hasPrefix("/") else { return nil }
        return CallerIdentity(
            uid: uid,
            gid: entry.pointee.pw_gid,
            home: URL(fileURLWithPath: home).standardizedFileURL.path
        )
    }
}

/// Implements the privileged operations. Every instance runs as root.
///
/// The guiding rule is that this class trusts nothing the client sends. The app has
/// already validated these paths, but the daemon validates them again against the
/// verified XPC caller's identity and home directory, stores quarantined items in a
/// root-owned vault with a root-owned manifest, and never follows symlinks when
/// changing ownership.
public final class HelperService: NSObject, HelperProtocol, @unchecked Sendable {

    private let quarantineBase: String
    private let enforceRootOwnership: Bool
    private let callerIdentity: @Sendable () -> CallerIdentity?

    public init(
        quarantineBase: String = HelperValidation.privilegedQuarantineBase,
        enforceRootOwnership: Bool = (geteuid() == 0),
        callerIdentity: @escaping @Sendable () -> CallerIdentity? = { CallerIdentity.currentFromXPC() }
    ) {
        self.quarantineBase = URL(fileURLWithPath: quarantineBase).standardizedFileURL.path
        self.enforceRootOwnership = enforceRootOwnership
        self.callerIdentity = callerIdentity
        super.init()
    }

    public func version(reply: @escaping (Int) -> Void) {
        reply(HelperConstants.protocolVersion)
    }

    // MARK: - Quarantine

    public func quarantine(
        paths: [String],
        into directory: String,
        reply: @escaping ([String: String], [String: String]) -> Void
    ) {
        var failures: [String: String] = [:]
        var destinations: [String: String] = [:]
        let fm = FileManager.default

        guard let caller = callerIdentity() else {
            for path in paths {
                failures[path] = "Refused by the helper: could not identify the calling user."
            }
            reply(failures, [:])
            return
        }

        // The destination must be `<base>/<caller.uid>/<session>` with no symlink
        // components or user-writable ancestors.
        guard HelperValidation.isAcceptableQuarantineDirectory(
            directory, forUID: caller.uid, base: quarantineBase
        ),
        let quarantineRoot = HelperValidation.quarantineRoot(
            containing: directory, base: quarantineBase
        ),
        HelperValidation.hasNoSymlinkComponents(
            at: directory,
            requireRootOwnedFrom: enforceRootOwnership ? quarantineRoot : nil
        ) else {
            for path in paths {
                failures[path] = "Rejected an unacceptable quarantine destination."
            }
            reply(failures, [:])
            return
        }

        var accepted: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            if let rejection = ProtectedPaths.rejection(for: url, home: caller.home) {
                failures[path] = "Refused by the helper: \(rejection.explanation)"
                continue
            }
            // `lstat` detects dangling symlinks that `fileExists` would skip.
            guard HelperValidation.pathExists(path) else {
                failures[path] = "No longer present."
                continue
            }
            accepted.append(path)
        }

        guard !accepted.isEmpty else {
            reply(failures, [:])
            return
        }

        do {
            try createQuarantineDirectory(directory, under: quarantineRoot)
        } catch {
            for path in accepted { failures[path] = "Could not create the quarantine folder." }
            reply(failures, [:])
            return
        }

        var movedEntries: [QuarantineManifestEntry] = []
        for path in accepted {
            let source = URL(fileURLWithPath: path)
            var destination = URL(fileURLWithPath: directory)
                .appending(path: source.lastPathComponent)

            // Distinct items can share a filename; keep both rather than clobbering.
            if HelperValidation.pathExists(destination.path) {
                destination = URL(fileURLWithPath: directory)
                    .appending(path: "\(UUID().uuidString)-\(source.lastPathComponent)")
            }

            do {
                try fm.moveItem(at: source, to: destination)
                if enforceRootOwnership {
                    // Lock quarantined items to root so an unprivileged process cannot
                    // tamper with a LaunchDaemon plist or helper tool before Undo.
                    Self.setOwnerNoFollow(uid: 0, gid: 0, at: destination.path)
                }
                destinations[path] = destination.path
                movedEntries.append(QuarantineManifestEntry(
                    originalPath: path,
                    quarantinedPath: destination.path
                ))
            } catch {
                failures[path] = error.localizedDescription
            }
        }

        writeManifests(entries: movedEntries, into: directory)
        reply(failures, destinations)
    }

    // MARK: - Restore

    public func restore(items: [String: String], reply: @escaping ([String: String]) -> Void) {
        var failures: [String: String] = [:]
        let fm = FileManager.default

        guard let caller = callerIdentity() else {
            for original in items.values {
                failures[original] = "Refused by the helper: could not identify the calling user."
            }
            reply(failures)
            return
        }

        var manifestCache: [String: Set<QuarantineManifestEntry>] = [:]

        for (quarantined, original) in items {
            // Both ends are pinned to this caller's quarantine vault and allowed roots.
            guard HelperValidation.isQuarantinedItem(
                quarantined, forUID: caller.uid, base: quarantineBase
            ) else {
                failures[original] = "Refused by the helper: not an item in quarantine."
                continue
            }

            let sessionDir = (URL(fileURLWithPath: quarantined).standardizedFileURL.path as NSString)
                .deletingLastPathComponent
            guard let quarantineRoot = HelperValidation.quarantineRoot(
                containing: sessionDir, base: quarantineBase
            ),
            HelperValidation.hasNoSymlinkComponents(
                at: sessionDir,
                requireRootOwnedFrom: enforceRootOwnership ? quarantineRoot : nil
            ) else {
                failures[original] = "Refused by the helper: quarantine folder failed integrity checks."
                continue
            }

            let originalURL = URL(fileURLWithPath: original)
            if let rejection = ProtectedPaths.rejection(for: originalURL, home: caller.home) {
                failures[original] = "Refused by the helper: \(rejection.explanation)"
                continue
            }

            let entries: Set<QuarantineManifestEntry>
            if let cached = manifestCache[sessionDir] {
                entries = cached
            } else {
                let loaded = readManifestEntries(from: sessionDir)
                manifestCache[sessionDir] = loaded
                entries = loaded
            }

            let expected = QuarantineManifestEntry(
                originalPath: original,
                quarantinedPath: URL(fileURLWithPath: quarantined).standardizedFileURL.path
            )
            guard entries.contains(expected) else {
                failures[original] = "Refused by the helper: item is not in the quarantine manifest."
                continue
            }

            guard HelperValidation.pathExists(quarantined) else {
                failures[original] = "No longer in quarantine."
                continue
            }
            // Something may have been reinstalled there since the removal (including
            // a dangling symlink), and putting the old copy back over it would destroy it.
            guard !HelperValidation.pathExists(original) else {
                failures[original] = "Something is already at that location."
                continue
            }

            let parent = (original as NSString).deletingLastPathComponent
            guard HelperValidation.hasNoSymlinkComponents(at: parent) else {
                failures[original] = "Refused by the helper: destination parent contains a symbolic link."
                continue
            }

            do {
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                try fm.moveItem(atPath: quarantined, toPath: original)
            } catch {
                failures[original] = error.localizedDescription
                continue
            }

            restoreOwnership(of: original, caller: caller)
        }

        reply(failures)
    }

    /// Puts ownership back to what the destination implies, without following symlinks.
    ///
    /// A user-writable launch daemon is a local privilege escalation, so anything
    /// restored outside the caller's home directory is owned by `root:wheel`.
    private func restoreOwnership(of path: String, caller: CallerIdentity) {
        let lowerPath = path.lowercased()
        let lowerHome = caller.home.lowercased()
        if lowerPath.hasPrefix(lowerHome + "/") {
            Self.setOwnerNoFollow(uid: caller.uid, gid: caller.gid, at: path)
        } else if enforceRootOwnership {
            Self.setOwnerNoFollow(uid: 0, gid: 0, at: path)
        }
    }

    // MARK: - Launchd

    public func bootoutDaemon(label: String, reply: @escaping (String?) -> Void) {
        // A launchd label is a bare identifier. Anything else is rejected outright so
        // the argument cannot be used to reach a different domain.
        guard HelperValidation.isValidLaunchdLabel(label) else {
            reply("Rejected an invalid launchd label.")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        // Arguments are passed as an array, so there is no shell to inject into. The
        // domain is always `system`: this process is root, so it cannot name the
        // user's GUI domain — `gui/$(getuid())` here would always resolve to `gui/0`,
        // which is nobody's session.
        process.arguments = ["bootout", "system/\(label)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            reply(nil)
        } catch {
            reply(error.localizedDescription)
        }
    }

    // MARK: - Ownership & Vault Directories

    private func createQuarantineDirectory(_ directory: String, under quarantineRoot: String) throws {
        let fm = FileManager.default
        let standardizedDir = URL(fileURLWithPath: directory).standardizedFileURL.path
        let standardizedRoot = URL(fileURLWithPath: quarantineRoot).standardizedFileURL.path

        try fm.createDirectory(
            atPath: standardizedDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )

        // Ensure every directory from `quarantineRoot` down to the session folder is
        // 0755 (traversable/readable, never group/world writable) and root-owned.
        guard standardizedDir.hasPrefix(standardizedRoot + "/") else { return }
        let suffix = String(standardizedDir.dropFirst(standardizedRoot.count + 1))
        var current = standardizedRoot
        let chain = [standardizedRoot] + suffix.split(separator: "/").map { component -> String in
            current += "/" + component
            return current
        }
        for dir in chain {
            if enforceRootOwnership {
                _ = Darwin.lchown(dir, 0, 0)
            }
            _ = Darwin.chmod(dir, 0o755)
        }
    }

    /// Changes ownership of `root` and every descendant without ever following symlinks.
    ///
    /// Uses POSIX `lstat` + `lchown` directly because `FileManager.setAttributes` calls
    /// `chown(2)`, which follows symlinks and would let a user-planted symlink hand any
    /// root-owned file to an unprivileged account.
    public static func setOwnerNoFollow(uid: uid_t, gid: gid_t, at root: String) {
        var rootStat = stat()
        guard Darwin.lstat(root, &rootStat) == 0 else { return }

        _ = Darwin.lchown(root, uid, gid)

        // Only descend into genuine directories, never into a symlink to a directory.
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else { return }

        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: root) else { return }

        for case let relative as String in enumerator {
            let fullPath = (root as NSString).appendingPathComponent(relative)
            var entryStat = stat()
            guard Darwin.lstat(fullPath, &entryStat) == 0 else { continue }
            _ = Darwin.lchown(fullPath, uid, gid)
            if (entryStat.st_mode & S_IFMT) == S_IFLNK {
                enumerator.skipDescendants()
            }
        }
    }

    // MARK: - Manifests

    /// Records both the human-readable `MANIFEST.txt` and the authoritative JSONL ledger.
    private func writeManifests(entries: [QuarantineManifestEntry], into directory: String) {
        guard !entries.isEmpty else { return }

        let textURL = URL(fileURLWithPath: directory)
            .appending(path: HelperValidation.manifestTextFilename)
        let existingText = (try? String(contentsOf: textURL, encoding: .utf8)) ?? ""
        let newText = existingText
            + entries.map(\.originalPath).sorted().joined(separator: "\n") + "\n"
        try? newText.write(to: textURL, atomically: true, encoding: .utf8)
        if enforceRootOwnership {
            _ = Darwin.lchown(textURL.path, 0, 0)
        }
        _ = Darwin.chmod(textURL.path, 0o644)

        let jsonlURL = URL(fileURLWithPath: directory)
            .appending(path: HelperValidation.manifestJSONLFilename)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines = (try? String(contentsOf: jsonlURL, encoding: .utf8)) ?? ""
        if !lines.isEmpty, !lines.hasSuffix("\n") { lines += "\n" }
        for entry in entries {
            if let data = try? encoder.encode(entry),
               let line = String(data: data, encoding: .utf8) {
                lines += line + "\n"
            }
        }
        try? lines.write(to: jsonlURL, atomically: true, encoding: .utf8)
        if enforceRootOwnership {
            _ = Darwin.lchown(jsonlURL.path, 0, 0)
        }
        _ = Darwin.chmod(jsonlURL.path, 0o600)
    }

    private func readManifestEntries(from sessionDir: String) -> Set<QuarantineManifestEntry> {
        let jsonlPath = (sessionDir as NSString)
            .appendingPathComponent(HelperValidation.manifestJSONLFilename)

        var st = stat()
        guard Darwin.lstat(jsonlPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return []
        }
        if enforceRootOwnership, (st.st_uid != 0 || (st.st_mode & 0o022) != 0) {
            return []
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: jsonlPath)),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }

        let decoder = JSONDecoder()
        var result: Set<QuarantineManifestEntry> = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let lineData = line.data(using: .utf8),
                  let entry = try? decoder.decode(QuarantineManifestEntry.self, from: lineData) else {
                continue
            }
            let normalized = QuarantineManifestEntry(
                originalPath: entry.originalPath,
                quarantinedPath: URL(fileURLWithPath: entry.quarantinedPath).standardizedFileURL.path
            )
            result.insert(normalized)
        }
        return result
    }
}
