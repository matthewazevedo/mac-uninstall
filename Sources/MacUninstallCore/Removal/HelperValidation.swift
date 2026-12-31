import Darwin
import Foundation

/// A single entry in the root-owned quarantine manifest (`.manifest.jsonl`).
public struct QuarantineManifestEntry: Codable, Sendable, Equatable, Hashable {
    public var originalPath: String
    public var quarantinedPath: String

    public init(originalPath: String, quarantinedPath: String) {
        self.originalPath = originalPath
        self.quarantinedPath = quarantinedPath
    }
}

/// Argument checks the root daemon applies to everything it receives.
///
/// These live in the shared library rather than in the helper executable so they can
/// be tested directly. They are the daemon's own checks, independent of anything the
/// client already validated — the client is not trusted.
public enum HelperValidation {

    /// Base directory of the root-owned quarantine vault.
    ///
    /// Privileged items live here under `<base>/<uid>/<session>` owned by `root:wheel`
    /// (`0755` directories so Finder and the app can inspect/reveal them, writable
    /// only by root). Keeping them out of the user-writable home directory stops an
    /// unprivileged process from planting or tampering with a LaunchDaemon plist
    /// before the user clicks Undo.
    public static let privilegedQuarantineBase = "/Library/Application Support/MacUninstall/Quarantine"

    /// Human-readable manifest listing original paths of quarantined items.
    public static let manifestTextFilename = "MANIFEST.txt"

    /// Authoritative root-owned JSONL ledger consulted by `restore`.
    public static let manifestJSONLFilename = ".manifest.jsonl"

    /// Existence check that also returns `true` for dangling symbolic links.
    ///
    /// `FileManager.fileExists(atPath:)` follows symlinks and reports `false` for a
    /// broken link, which causes quarantine to skip broken links and restore to
    /// overwrite them.
    public static func pathExists(_ path: String) -> Bool {
        var statBuf = stat()
        return Darwin.lstat(path, &statBuf) == 0
    }

    /// The quarantine destination must be `<base>/<uid>/<session>` with no traversal.
    ///
    /// Without this the caller could name any destination, turning "move a file with
    /// root privileges" into "write anywhere on the system".
    public static func isAcceptableQuarantineDirectory(
        _ directory: String,
        forUID uid: uid_t? = nil,
        base: String = privilegedQuarantineBase
    ) -> Bool {
        guard !directory.isEmpty, directory.hasPrefix("/") else { return false }
        guard !directory.contains("/../"), !directory.hasSuffix("/..") else { return false }

        let rawComponents = directory.split(separator: "/", omittingEmptySubsequences: false)
        guard !rawComponents.contains("..") else { return false }

        let standardizedBase = URL(fileURLWithPath: base).standardizedFileURL.path
        let standardized = URL(fileURLWithPath: directory).standardizedFileURL.path
        guard standardized.hasPrefix(standardizedBase + "/") else { return false }

        let relative = String(standardized.dropFirst(standardizedBase.count + 1))
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // Strictly `<uid>/<session>`: no extra nesting, no targeting the root or uid dir.
        guard parts.count == 2 else { return false }

        let uidPart = parts[0]
        let sessionPart = parts[1]
        guard !uidPart.isEmpty,
              uidPart.allSatisfy({ $0.isASCII && $0.isNumber }),
              !sessionPart.isEmpty,
              sessionPart != ".",
              sessionPart != ".." else {
            return false
        }

        if let uid {
            return uidPart == String(uid)
        }
        return true
    }

    /// True for a path that sits directly inside a quarantine session folder and is
    /// not one of the manifest files.
    ///
    /// Restoring moves a file *out* of quarantine, so the source has to be pinned to
    /// the same area the destination check pins the target to — otherwise "put this
    /// back" would move any file on the system, as root.
    public static func isQuarantinedItem(
        _ path: String,
        forUID uid: uid_t? = nil,
        base: String = privilegedQuarantineBase
    ) -> Bool {
        guard !path.isEmpty, path.hasPrefix("/") else { return false }
        guard !path.contains("/../"), !path.hasSuffix("/..") else { return false }
        let rawComponents = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !rawComponents.contains("..") else { return false }

        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        let parent = (standardized as NSString).deletingLastPathComponent
        let name = (standardized as NSString).lastPathComponent
        guard !name.isEmpty,
              name != ".",
              name != "..",
              name != manifestTextFilename,
              name != manifestJSONLFilename else {
            return false
        }
        return isAcceptableQuarantineDirectory(parent, forUID: uid, base: base)
    }

    /// The top of the app's quarantine area (`.../MacUninstall`) for a given session
    /// directory.
    public static func quarantineRoot(
        containing directory: String,
        base: String = privilegedQuarantineBase
    ) -> String? {
        guard isAcceptableQuarantineDirectory(directory, base: base) else { return nil }
        let standardizedBase = URL(fileURLWithPath: base).standardizedFileURL.path
        return (standardizedBase as NSString).deletingLastPathComponent
    }

    /// Walks every existing ancestor from `/` down to `path` via `lstat`, returning
    /// `false` if any component is a symbolic link.
    ///
    /// macOS's immutable top-level aliases (`/var -> private/var`,
    /// `/tmp -> private/tmp`, `/etc -> private/etc`) are canonicalised before walking
    /// so legitimate paths such as `/var/db/receipts/...` are not falsely refused.
    ///
    /// When `rootOwnedPrefix` is provided, every existing component at or below that
    /// prefix must also be owned by root (`uid == 0`) and not group/world writable.
    public static func hasNoSymlinkComponents(
        at path: String,
        requireRootOwnedFrom rootOwnedPrefix: String? = nil
    ) -> Bool {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard standardized.hasPrefix("/") else { return false }
        let normalizedPath = canonicalizingSystemRootAlias(standardized)
        let parts = normalizedPath.split(separator: "/").map(String.init)
        let normalizedPrefix = rootOwnedPrefix.map {
            canonicalizingSystemRootAlias(URL(fileURLWithPath: $0).standardizedFileURL.path)
        }

        var current = ""
        for part in parts {
            current += "/" + part
            var st = stat()
            if Darwin.lstat(current, &st) != 0 {
                // Stop once we reach a component that does not exist yet.
                if errno == ENOENT { return true }
                return false
            }
            if (st.st_mode & S_IFMT) == S_IFLNK {
                return false
            }
            if let prefix = normalizedPrefix,
               current == prefix || current.hasPrefix(prefix + "/") {
                if st.st_uid != 0 || (st.st_mode & 0o022) != 0 {
                    return false
                }
            }
        }
        return true
    }

    private static func canonicalizingSystemRootAlias(_ path: String) -> String {
        for alias in ["/var", "/tmp", "/etc"] {
            if path == alias || path.hasPrefix(alias + "/") {
                if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: alias),
                   target == "private" + alias || target == "/private" + alias {
                    return "/private" + path
                }
            }
        }
        return path
    }

    /// Launchd labels are reverse-DNS style identifiers and nothing else.
    ///
    /// The label is concatenated into a launchd domain target, so anything exotic —
    /// a slash, a space, a traversal — could reach a domain the caller did not name.
    public static func isValidLaunchdLabel(_ label: String) -> Bool {
        guard !label.isEmpty, label.count <= 256 else { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        return label.unicodeScalars.allSatisfy { allowed.contains($0) }
            && !label.contains("..")
    }
}
