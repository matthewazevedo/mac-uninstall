import Foundation
import ServiceManagement

/// Talks to the privileged daemon over XPC, registering it on first use.
///
/// `SMAppService` installs the daemon from inside the app bundle, so there is no
/// separate installer and no `setuid` binary on disk. The user approves it once in
/// System Settings; after that, removals need no password prompt at all.
public actor HelperClient: PrivilegedExecutor {

    public enum Status: Sendable, Equatable {
        case notRegistered
        case requiresApproval
        case enabled
        /// The app is not in /Applications, which is where launchd looks for a
        /// bundled daemon.
        case needsInstallInApplications
        case unavailable(String)

        public var isUsable: Bool { self == .enabled }
    }

    private var connection: NSXPCConnection?

    public init() {}

    // MARK: - Registration

    nonisolated public static var service: SMAppService {
        SMAppService.daemon(plistName: HelperConstants.daemonPlistName)
    }

    nonisolated public static var status: Status {
        switch service.status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound:
            // launchd reports notFound for a bundled daemon it has never been asked
            // to register, so before the first attempt this is indistinguishable from
            // notRegistered — treating it as an error would dead-end the user with no
            // way to install. Only the location is worth distinguishing here, because
            // launchd will not resolve a bundled daemon outside Applications at all.
            // Any genuine problem surfaces from register(), which returns a real error.
            isInstalledInApplications ? .notRegistered : .needsInstallInApplications
        @unknown default: .unavailable("Unknown service status.")
        }
    }

    /// True when the app runs from a system or user Applications folder.
    nonisolated public static var isInstalledInApplications: Bool {
        let path = Bundle.main.bundleURL.standardizedFileURL.path
        let userApplications = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Applications").path
        return path.hasPrefix("/Applications/") || path.hasPrefix(userApplications + "/")
    }

    /// Registers the daemon, returning the resulting status.
    ///
    /// Registration is idempotent; `alreadyRegistered` is a success, not an error.
    @discardableResult
    nonisolated public static func register() -> Status {
        do {
            try service.register()
        } catch {
            let nsError = error as NSError
            // kSMErrorAlreadyRegistered
            if nsError.code != 134 {
                // register() can throw while the daemon was in fact installed —
                // observed as "Operation not permitted" on a registration that
                // launchd went on to bootstrap successfully. The resulting status is
                // authoritative, so only report a failure the system also agrees with.
                let resulting = status
                if resulting == .enabled || resulting == .requiresApproval {
                    return resulting
                }
                return .unavailable(error.localizedDescription)
            }
        }
        return status
    }

    nonisolated public static func unregister() async throws {
        try await service.unregister()
    }

    /// Opens the Login Items pane where the user enables the helper.
    nonisolated public static func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - Connection

    private func activeConnection() throws -> NSXPCConnection {
        guard Self.status.isUsable else {
            throw Self.status == .requiresApproval
                ? RemovalError.helperNeedsApproval
                : RemovalError.helperUnavailable(String(describing: Self.status))
        }

        if connection == nil {
            let new = NSXPCConnection(
                machServiceName: HelperConstants.machServiceName,
                options: .privileged
            )
            new.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
            let connectionID = ObjectIdentifier(new)
            // `self` is bound to an immutable local before the inner Task captures it.
            // Capturing the weak optional directly is a mutable capture, which strict
            // concurrency rejects when the handler is passed as a `sending` parameter.
            new.invalidationHandler = { [weak self] in
                guard let self else { return }
                Task { await self.clearConnection(matching: connectionID) }
            }
            new.interruptionHandler = { [weak self] in
                guard let self else { return }
                Task { await self.clearConnection(matching: connectionID) }
            }
            new.resume()
            connection = new
        }

        guard let connection else {
            throw RemovalError.helperUnavailable("Could not open a connection.")
        }
        return connection
    }

    private func clearConnection(matching id: ObjectIdentifier) {
        guard let connection, ObjectIdentifier(connection) == id else { return }
        connection.invalidate()
        self.connection = nil
    }

    // MARK: - PrivilegedExecutor

    /// Guarantees a continuation is resumed exactly once.
    ///
    /// An XPC call completes through either its reply block or its error handler.
    /// Resuming a continuation twice traps, so the two paths are funnelled through
    /// this rather than trusting that only one of them ever fires.
    private final class ResumeOnce<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        init(_ continuation: CheckedContinuation<T, Error>) {
            self.continuation = continuation
        }

        func finish(_ result: sending Result<T, Error>) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(with: result)
        }
    }

    /// Runs one call against the daemon, mapping transport failures to a usable error.
    private func withProxy<T: Sendable>(
        _ body: @Sendable @escaping (HelperProtocol, @Sendable @escaping (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        let connection = try activeConnection()

        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)

            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                once.finish(.failure(RemovalError.helperUnavailable(error.localizedDescription)))
            }) as? HelperProtocol else {
                once.finish(.failure(RemovalError.helperUnavailable("Could not obtain a proxy.")))
                return
            }

            body(proxy) { once.finish($0) }
        }
    }

    public func quarantine(items: [URL], into directory: URL) async throws -> QuarantineResult {
        guard !items.isEmpty else { return QuarantineResult() }
        let paths = items.map(\.path)
        let destination = directory.path

        return try await withProxy { proxy, finish in
            proxy.quarantine(paths: paths, into: destination) { failures, destinations in
                finish(.success(QuarantineResult(failures: failures, destinations: destinations)))
            }
        }
    }

    public func restore(_ items: [RestoreRequest]) async throws -> [String: String] {
        guard !items.isEmpty else { return [:] }
        let mapping = Dictionary(
            items.map { ($0.quarantinedPath, $0.originalPath) },
            uniquingKeysWith: { first, _ in first }
        )

        return try await withProxy { proxy, finish in
            proxy.restore(items: mapping) { failures in
                finish(.success(failures))
            }
        }
    }

    public func bootoutDaemon(label: String) async throws {
        let errorMessage: String? = try await withProxy { proxy, finish in
            proxy.bootoutDaemon(label: label) { message in
                finish(.success(message))
            }
        }
        if let errorMessage {
            throw RemovalError.helperUnavailable(errorMessage)
        }
    }

    /// Round-trips the protocol version, which also confirms the daemon is reachable
    /// and not a stale build left by a previous install.
    public func installedVersion() async throws -> Int {
        try await withProxy { proxy, finish in
            proxy.version { finish(.success($0)) }
        }
    }
}

/// Chooses the daemon when it is available and falls back to an authenticated prompt.
///
/// The fallback matters: the helper needs a one-time approval in System Settings, and
/// the app must still work before that happens rather than dead-ending the user.
public struct AdaptivePrivilegedExecutor: PrivilegedExecutor {
    let helper: HelperClient
    let fallback: PrivilegedExecutor

    public init(
        helper: HelperClient = HelperClient(),
        fallback: PrivilegedExecutor = AppleScriptPrivilegedExecutor()
    ) {
        self.helper = helper
        self.fallback = fallback
    }

    public func quarantine(items: [URL], into directory: URL) async throws -> QuarantineResult {
        if HelperClient.status.isUsable {
            do {
                return try await helper.quarantine(items: items, into: directory)
            } catch {
                // Fall through to the prompt rather than failing the removal outright.
            }
        }
        return try await fallback.quarantine(items: items, into: directory)
    }

    public func restore(_ items: [RestoreRequest]) async throws -> [String: String] {
        if HelperClient.status.isUsable {
            do {
                return try await helper.restore(items)
            } catch {
                // Same reasoning as quarantine: a prompt beats a failed restore.
            }
        }
        return try await fallback.restore(items)
    }

    public func bootoutDaemon(label: String) async throws {
        if HelperClient.status.isUsable {
            if (try? await helper.bootoutDaemon(label: label)) != nil { return }
        }
        try await fallback.bootoutDaemon(label: label)
    }
}
