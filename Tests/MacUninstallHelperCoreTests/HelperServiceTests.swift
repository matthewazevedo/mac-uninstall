import Darwin
import MacUninstallCore
import XCTest
@testable import MacUninstallHelperCore

final class HelperServiceTests: XCTestCase {

    private var root: URL!
    private var quarantineBase: URL!
    private var fakeHome: URL!
    private let uid: uid_t = getuid()
    private let gid: gid_t = getgid()

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "MacUninstallHelperTest-\(UUID().uuidString)")
        quarantineBase = root.appending(path: "Quarantine")
        fakeHome = URL(fileURLWithPath: "/Users/macuninstalltest-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: quarantineBase, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeService(callerUID: uid_t? = nil, home: String? = nil) -> HelperService {
        let resolvedUID = callerUID ?? uid
        let resolvedGID = gid
        let resolvedHome = home ?? FileManager.default.homeDirectoryForCurrentUser.path
        return HelperService(
            quarantineBase: quarantineBase.path,
            enforceRootOwnership: false,
            callerIdentity: {
                CallerIdentity(uid: resolvedUID, gid: resolvedGID, home: resolvedHome)
            }
        )
    }

    private func sessionURL(_ name: String = "session-1", forUID targetUID: uid_t? = nil) -> URL {
        quarantineBase
            .appending(path: "\(targetUID ?? uid)")
            .appending(path: name)
    }

    func testQuarantineAndRestoreRoundTripUsesManifest() throws {
        let fm = FileManager.default
        let support = fm.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        try XCTSkipUnless(fm.isWritableFile(atPath: support.path), "Application Support not writable")

        let victim = support.appending(path: "MacUninstallHelperVictim-\(UUID().uuidString)")
        try Data("payload".utf8).write(to: victim)
        defer { try? fm.removeItem(at: victim) }

        let service = makeService()
        let session = sessionURL()

        var qFailures: [String: String] = [:]
        var qDestinations: [String: String] = [:]
        service.quarantine(paths: [victim.path], into: session.path) { failures, destinations in
            qFailures = failures
            qDestinations = destinations
        }

        XCTAssertTrue(qFailures.isEmpty, "\(qFailures)")
        let landed = try XCTUnwrap(qDestinations[victim.path])
        XCTAssertFalse(HelperValidation.pathExists(victim.path))
        XCTAssertTrue(HelperValidation.pathExists(landed))
        XCTAssertTrue(HelperValidation.pathExists(session.appending(path: "MANIFEST.txt").path))
        XCTAssertTrue(HelperValidation.pathExists(session.appending(path: ".manifest.jsonl").path))

        var rFailures: [String: String] = [:]
        service.restore(items: [landed: victim.path]) { failures in
            rFailures = failures
        }

        XCTAssertTrue(rFailures.isEmpty, "\(rFailures)")
        XCTAssertTrue(HelperValidation.pathExists(victim.path))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "payload")
    }

    func testRestoreRefusesUnlistedItemNotInManifest() throws {
        let fm = FileManager.default
        let session = sessionURL("tampered-session")
        try fm.createDirectory(at: session, withIntermediateDirectories: true)

        let planted = session.appending(path: "com.evil.daemon.plist")
        try Data("<plist/>".utf8).write(to: planted)

        let target = fm.homeDirectoryForCurrentUser
            .appending(path: "Library/LaunchAgents/com.evil.daemon-\(UUID().uuidString).plist")
        defer { try? fm.removeItem(at: target) }

        let service = makeService()
        var failures: [String: String] = [:]
        service.restore(items: [planted.path: target.path]) { result in
            failures = result
        }

        XCTAssertNotNil(failures[target.path])
        XCTAssertTrue(failures[target.path]?.contains("manifest") == true, "\(failures)")
        XCTAssertFalse(HelperValidation.pathExists(target.path))
        XCTAssertTrue(HelperValidation.pathExists(planted.path))
    }

    func testQuarantineRejectsUIDMismatch() {
        let service = makeService(callerUID: uid + 1)
        let session = sessionURL("wrong-uid", forUID: uid)

        var failures: [String: String] = [:]
        service.quarantine(paths: ["/Library/LaunchDaemons/com.acme.plist"], into: session.path) { f, _ in
            failures = f
        }

        XCTAssertNotNil(failures["/Library/LaunchDaemons/com.acme.plist"])
    }

    func testQuarantineRejectsSymlinkDestinationDirectory() throws {
        let fm = FileManager.default
        let uidDir = quarantineBase.appending(path: "\(uid)")
        let realTarget = root.appending(path: "real-target")
        try fm.createDirectory(at: uidDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let symlinkSession = uidDir.appending(path: "evil-link")
        try fm.createSymbolicLink(at: symlinkSession, withDestinationURL: realTarget)

        let service = makeService()
        var failures: [String: String] = [:]
        service.quarantine(paths: ["/Library/LaunchDaemons/com.acme.plist"], into: symlinkSession.path) { f, _ in
            failures = f
        }

        XCTAssertNotNil(failures["/Library/LaunchDaemons/com.acme.plist"])
    }

    func testCallerHomeAllowsUsersPathEvenWhenDaemonHomeIsVarRoot() throws {
        let fm = FileManager.default
        let callerHome = fm.homeDirectoryForCurrentUser.path
        let support = fm.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        try XCTSkipUnless(fm.isWritableFile(atPath: support.path), "Application Support not writable")

        let victim = support.appending(path: "MacUninstallCallerHome-\(UUID().uuidString)")
        try Data("ok".utf8).write(to: victim)
        defer { try? fm.removeItem(at: victim) }

        let service = makeService(callerUID: uid, home: callerHome)
        var failures: [String: String] = [:]
        var destinations: [String: String] = [:]
        service.quarantine(paths: [victim.path], into: sessionURL("caller-home").path) { f, d in
            failures = f
            destinations = d
        }

        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertNotNil(destinations[victim.path])
    }

    func testQuarantineAcceptsDanglingSymlinkSourceAndRestoreRefusesToOverwriteDanglingSymlink() throws {
        let fm = FileManager.default
        let support = fm.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        try XCTSkipUnless(fm.isWritableFile(atPath: support.path), "Application Support not writable")

        let dangling = support.appending(path: "MacUninstallDangling-\(UUID().uuidString)")
        try fm.createSymbolicLink(at: dangling, withDestinationURL: URL(fileURLWithPath: "/nonexistent/macuninstall-target"))
        defer { try? fm.removeItem(at: dangling) }

        let service = makeService()
        let session = sessionURL("dangling-session")

        var qFailures: [String: String] = [:]
        var qDestinations: [String: String] = [:]
        service.quarantine(paths: [dangling.path], into: session.path) { f, d in
            qFailures = f
            qDestinations = d
        }

        XCTAssertTrue(qFailures.isEmpty, "\(qFailures)")
        let landed = try XCTUnwrap(qDestinations[dangling.path])
        XCTAssertFalse(HelperValidation.pathExists(dangling.path))
        XCTAssertTrue(HelperValidation.pathExists(landed))

        // Plant a new dangling symlink at the original path; restore must refuse to overwrite it.
        try fm.createSymbolicLink(at: dangling, withDestinationURL: URL(fileURLWithPath: "/nonexistent/replacement"))
        var rFailures: [String: String] = [:]
        service.restore(items: [landed: dangling.path]) { failures in
            rFailures = failures
        }
        XCTAssertTrue(rFailures[dangling.path]?.contains("already") == true, "\(rFailures)")
    }

    func testSetOwnerNoFollowDoesNotFollowSymlinkTarget() throws {
        let fm = FileManager.default
        let dir = root.appending(path: "tree")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = root.appending(path: "target.txt")
        try Data("target".utf8).write(to: target)
        let link = dir.appending(path: "link.txt")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)

        // Running unprivileged, verify the method completes cleanly without traversing
        // the symlink or throwing/modifying target attributes.
        HelperService.setOwnerNoFollow(uid: uid, gid: gid, at: dir.path)
        XCTAssertTrue(HelperValidation.pathExists(link.path))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "target")
    }
}
