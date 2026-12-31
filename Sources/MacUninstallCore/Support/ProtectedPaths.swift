import Foundation

/// Last line of defence before anything is removed.
///
/// Every path is checked here immediately before deletion, regardless of how it
/// entered the plan. A scanner bug, a malicious app name, or a symlink pointing
/// somewhere unexpected must not be able to turn this app into `rm -rf /`.
public enum ProtectedPaths {

    /// Paths that must never be removed under any circumstances.
    public static var exactProtected: Set<String> {
        exactProtected(home: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    public static func exactProtected(home: String) -> Set<String> {
        var paths: Set<String> = [
            "/", "/Applications", "/Applications/Utilities", "/Library", "/System",
            "/Users", "/bin", "/sbin", "/usr", "/usr/bin", "/usr/local", "/etc",
            "/var", "/private", "/private/var", "/private/etc", "/tmp", "/opt", "/cores",
            "/Volumes", "/Network", "/System/Applications", "/System/Library",
            "/Library/Application Support", "/Library/Caches", "/Library/Preferences",
            "/Library/LaunchAgents", "/Library/LaunchDaemons", "/Library/Extensions",
            "/Library/PrivilegedHelperTools", "/Library/Logs", "/Library/Internet Plug-Ins",
            "/Library/Keychains", "/Library/Security", "/Library/Apple", "/Library/Updates",
            "/Library/Preferences/SystemConfiguration",
            "/Library/Application Support/Apple",
            "/Library/Application Support/com.apple.TCC",
        ]
        let normalizedHome = normalizeHome(home)
        for sub in [
            "", "/Library", "/Desktop", "/Documents", "/Downloads", "/Movies", "/Music",
            "/Pictures", "/Public", "/Applications", "/.Trash",
            "/Library/Application Support", "/Library/Caches", "/Library/Preferences",
            "/Library/Containers", "/Library/Group Containers", "/Library/Logs",
            "/Library/LaunchAgents", "/Library/Saved Application State",
            "/Library/HTTPStorages", "/Library/WebKit", "/Library/Cookies",
            "/Library/Application Scripts", "/Library/Internet Plug-Ins",
            "/Library/Mobile Documents", "/Library/Keychains", "/Library/CloudStorage",
        ] {
            paths.insert(normalizedHome + sub)
        }
        return paths
    }

    /// Directory trees we refuse to touch even for descendants, because damage
    /// there is unrecoverable or breaks the OS.
    public static var protectedTrees: [String] {
        protectedTrees(home: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    public static func protectedTrees(home: String) -> [String] {
        let normalizedHome = normalizeHome(home)
        return [
            "/System", "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/lib", "/etc",
            "/private/etc", "/dev", "/Network", "/cores",
            "/Library/Keychains",
            "/Library/Security",
            "/Library/Apple",
            "/Library/Updates",
            "/Library/Preferences/SystemConfiguration",
            "/Library/Application Support/Apple",
            "/Library/Application Support/com.apple.TCC",
            normalizedHome + "/Library/Keychains",
            normalizedHome + "/Library/Mobile Documents",   // iCloud Drive
            normalizedHome + "/Library/CloudStorage",        // Dropbox/OneDrive/Drive mounts
        ]
    }

    /// The only roots a leftover may legitimately live under. Anything outside
    /// these is rejected, which bounds the blast radius to app-data territory.
    public static var allowedRoots: [String] {
        allowedRoots(home: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    public static func allowedRoots(home: String) -> [String] {
        let normalizedHome = normalizeHome(home)
        return [
            "/Applications",
            "/Library",
            "/usr/local/lib",
            "/private/var/db/receipts",
            "/var/db/receipts",
            normalizedHome + "/Applications",
            normalizedHome + "/Library",
        ]
    }

    /// Reasons a path may be rejected, so the UI can explain the refusal.
    public enum Rejection: Sendable, Equatable {
        case protectedExactPath
        case insideProtectedTree(String)
        case outsideAllowedRoots
        case tooShallow
        case notAbsolute
        case symlinkEscapesAllowedRoots(String)

        public var explanation: String {
            switch self {
            case .protectedExactPath:
                "This is a system or top-level user folder and can never be removed."
            case .insideProtectedTree(let tree):
                "Inside the protected location \(tree)."
            case .outsideAllowedRoots:
                "Outside the folders where application data is expected to live."
            case .tooShallow:
                "Too close to the filesystem root to be app data."
            case .notAbsolute:
                "Not an absolute path."
            case .symlinkEscapesAllowedRoots(let target):
                "Resolves through a symbolic link to \(target), outside the allowed folders."
            }
        }
    }

    /// Returns `nil` when the path is safe to remove, or the reason it is not.
    ///
    /// The symlink check resolves the path first so a link planted inside a scanned
    /// folder cannot redirect a deletion outside the allowed roots.
    ///
    /// - Parameter home: The home directory of the user being acted on. The root
    ///   daemon passes the verified XPC caller's home explicitly, because its own
    ///   `homeDirectoryForCurrentUser` is `/var/root`.
    public static func rejection(
        for url: URL,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Rejection? {
        let path = url.standardizedFileURL.path
        let normalizedHome = normalizeHome(home)
        let exact = Set(exactProtected(home: normalizedHome).map(folded))
        let trees = protectedTrees(home: normalizedHome)
        let treesFolded = trees.map(folded)
        let rootsFolded = allowedRoots(home: normalizedHome).map(folded)

        guard path.hasPrefix("/") else { return .notAbsolute }
        if exact.contains(folded(path)) { return .protectedExactPath }

        if let tree = protectedTree(containing: path, trees: trees, foldedTrees: treesFolded) {
            return .insideProtectedTree(tree)
        }

        // Require real depth, so a stray two-component path cannot slip through.
        // Application bundles are the deliberate exception: `/Applications/Acme.app`
        // is only two components and is the most common removal target of all.
        let components = path.split(separator: "/")
        if components.count < 3 && !isDirectChildOfApplications(path, home: normalizedHome) {
            return .tooShallow
        }

        guard isUnderAllowedRoots(path, foldedRoots: rootsFolded) else {
            return .outsideAllowedRoots
        }

        // A symlink must not lead somewhere we would otherwise refuse.
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolved != path {
            if exact.contains(folded(resolved))
                || protectedTree(containing: resolved, trees: trees, foldedTrees: treesFolded) != nil {
                return .symlinkEscapesAllowedRoots(resolved)
            }
            let resolvedComponents = resolved.split(separator: "/")
            if resolvedComponents.count < 3 && !isDirectChildOfApplications(resolved, home: normalizedHome) {
                return .symlinkEscapesAllowedRoots(resolved)
            }
            guard isUnderAllowedRoots(resolved, foldedRoots: rootsFolded) else {
                return .symlinkEscapesAllowedRoots(resolved)
            }
        }

        return nil
    }

    public static func isSafeToRemove(
        _ url: URL,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        rejection(for: url, home: home) == nil
    }

    // MARK: - Comparison
    //
    // Every comparison below folds case, because the default macOS filesystem does.
    // `/Library/launchdaemons` opens the same directory as `/Library/LaunchDaemons`,
    // and a case-sensitive `==` against the protected list would have let a symlink
    // resolving to the lower-cased spelling through — while still clearing the
    // allowed-roots check, which `/Library/` matches either way.
    //
    // On a case-sensitive volume this is stricter than it needs to be rather than
    // looser: the protections match more paths, and every path the scanner produces
    // comes from reading a directory, so it already carries the on-disk spelling.

    private static func folded(_ path: String) -> String { path.lowercased() }

    private static func normalizeHome(_ home: String) -> String {
        URL(fileURLWithPath: home).standardizedFileURL.path
    }

    /// The protected tree a path sits in, named in its documented spelling so the
    /// explanation shown to the user reads properly.
    private static func protectedTree(
        containing path: String,
        trees: [String],
        foldedTrees: [String]
    ) -> String? {
        let candidate = folded(path)
        for (index, tree) in foldedTrees.enumerated()
        where candidate == tree || candidate.hasPrefix(tree + "/") {
            return trees[index]
        }
        return nil
    }

    private static func isUnderAllowedRoots(_ path: String, foldedRoots: [String]) -> Bool {
        let candidate = folded(path)
        return foldedRoots.contains { candidate.hasPrefix($0 + "/") }
    }

    /// True for `/Applications/Acme.app` and `~/Applications/Acme.app`, the only
    /// legitimate removal targets shallow enough to trip the depth rule.
    private static func isDirectChildOfApplications(_ path: String, home: String) -> Bool {
        let parents = ["/Applications", home + "/Applications"].map(folded)
        let parent = folded((path as NSString).deletingLastPathComponent)
        return parents.contains(parent)
    }
}
