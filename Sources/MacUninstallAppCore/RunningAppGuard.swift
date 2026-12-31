import AppKit
import Foundation
import MacUninstallCore

/// Ensures an app is not running before it is removed.
///
/// Deleting a running app leaves its processes alive holding open file handles, and
/// many apps rewrite their preferences on quit — recreating the very files that were
/// just deleted. Quitting first is what makes the removal stick.
@MainActor
public enum RunningAppGuard {

    public struct RunningProcess: Sendable, Identifiable, Equatable {
        public var id: pid_t { pid }
        public var pid: pid_t
        public var name: String
        public var bundleID: String?

        public init(pid: pid_t, name: String, bundleID: String?) {
            self.pid = pid
            self.name = name
            self.bundleID = bundleID
        }
    }

    struct Candidate: Sendable {
        var pid: pid_t
        var localizedName: String?
        var bundleID: String?
        var bundleURL: URL?
    }

    /// Returns processes belonging strictly to this app: the app itself, its nested
    /// helpers/bundle executables, and processes whose bundle ID matches one of the
    /// app's own strong identifiers (or dotted/dashed child thereof).
    ///
    /// Deliberately does **not** match on `reverseDNSPrefix`: that would force-quit
    /// every `com.apple.*` process when clearing Safari's data, and force-quit
    /// Google Drive when uninstalling Chrome.
    public static func runningProcesses(for identity: AppIdentity) -> [RunningProcess] {
        let candidates = NSWorkspace.shared.runningApplications.map { app in
            Candidate(
                pid: app.processIdentifier,
                localizedName: app.localizedName,
                bundleID: app.bundleIdentifier,
                bundleURL: app.bundleURL
            )
        }
        return matchingProcesses(for: identity, among: candidates)
    }

    static func matchingProcesses(
        for identity: AppIdentity,
        among candidates: [Candidate],
        excludingPID ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> [RunningProcess] {
        let strongIDs = identity.strongIdentifiers
            .map { $0.lowercased() }
            .filter { !$0.isEmpty }

        return candidates.compactMap { candidate in
            guard candidate.pid != ownPID else { return nil }

            let isSameBundle = candidate.bundleURL.map {
                Self.isInside($0, bundle: identity.bundleURL)
            } ?? false

            guard let appBundleID = candidate.bundleID?.lowercased() else {
                guard isSameBundle else { return nil }
                return RunningProcess(
                    pid: candidate.pid,
                    name: candidate.localizedName ?? candidate.bundleURL?.lastPathComponent ?? "Unknown",
                    bundleID: nil
                )
            }

            let isIdentifierMatch = strongIDs.contains {
                Matcher.matchesIdentifier(stem: appBundleID, identifier: $0)
            }

            guard isIdentifierMatch || isSameBundle else { return nil }
            return RunningProcess(
                pid: candidate.pid,
                name: candidate.localizedName ?? appBundleID,
                bundleID: candidate.bundleID
            )
        }
    }

    /// True when `url` is the bundle itself or something inside it.
    ///
    /// The separator matters: a bare prefix test also matches `Acme.app.backup`,
    /// which is a different app that happens to sort next to this one — the same
    /// mistake ``Matcher`` refuses to make when matching identifiers.
    static func isInside(_ url: URL, bundle: URL) -> Bool {
        let candidate = url.standardizedFileURL.path
        let root = bundle.standardizedFileURL.path
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    /// Asks the app to quit, then escalates to a forced termination.
    ///
    /// - Returns: `true` if nothing belonging to the app is still running.
    @discardableResult
    public static func quit(
        _ identity: AppIdentity,
        gracePeriod: Duration = .seconds(4)
    ) async -> Bool {
        let processes = runningProcesses(for: identity)
        guard !processes.isEmpty else { return true }

        let pids = Set(processes.map(\.pid))
        let apps = NSWorkspace.shared.runningApplications.filter { pids.contains($0.processIdentifier) }

        for app in apps { app.terminate() }

        // Poll rather than sleeping the full period, so a fast quit is not penalised.
        let deadline = ContinuousClock.now.advanced(by: gracePeriod)
        while ContinuousClock.now < deadline {
            if runningProcesses(for: identity).isEmpty { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }

        for app in NSWorkspace.shared.runningApplications
        where pids.contains(app.processIdentifier) && !app.isTerminated {
            app.forceTerminate()
        }

        try? await Task.sleep(for: .milliseconds(500))
        return runningProcesses(for: identity).isEmpty
    }
}
