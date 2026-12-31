import XCTest
@testable import MacUninstallCore

/// The daemon runs as root and is reachable over XPC, so these argument checks are
/// the boundary between "move a file with privileges" and "write anywhere as root".
final class HelperValidationTests: XCTestCase {

    // MARK: - Quarantine destination

    func testAcceptsAGenuineQuarantineDirectory() {
        let session = "/Library/Application Support/MacUninstall/Quarantine/501/2026-08-03T12-00-00Z-abcd1234"
        XCTAssertTrue(HelperValidation.isAcceptableQuarantineDirectory(session))
        XCTAssertTrue(HelperValidation.isAcceptableQuarantineDirectory(session, forUID: 501))
        XCTAssertFalse(HelperValidation.isAcceptableQuarantineDirectory(session, forUID: 502))
    }

    func testRejectsDestinationsOutsideTheQuarantineArea() {
        for directory in [
            "/",
            "/System/Library",
            "/Library/LaunchDaemons",
            "/tmp/anywhere",
            "/Users/someone/Documents",
            "/Users/someone/Library/Application Support/MacUninstall/Quarantine/501/session",
            "/Users/someone/Library/Application Support/SomethingElse",
            "/private/etc",
            "/Library/Application Support/MacUninstall/Quarantine/notauid/session",
            "/Library/Application Support/MacUninstall/Quarantine/501/session/nested",
        ] {
            XCTAssertFalse(
                HelperValidation.isAcceptableQuarantineDirectory(directory),
                "\(directory) must be refused as a destination"
            )
        }
    }

    func testRejectsTraversalOutOfTheQuarantineArea() {
        // Escaping the quarantine area would let the caller place root-owned files
        // anywhere on the system.
        XCTAssertFalse(HelperValidation.isAcceptableQuarantineDirectory(
            "/Library/Application Support/MacUninstall/Quarantine/501/../../../../../../System"
        ))
        XCTAssertFalse(HelperValidation.isAcceptableQuarantineDirectory(
            "/Library/Application Support/MacUninstall/Quarantine/501/a/../../../../etc"
        ))
        XCTAssertFalse(HelperValidation.isAcceptableQuarantineDirectory(
            "/Library/Application Support/MacUninstall/Quarantine/501/.."
        ))
    }

    func testRejectsAQuarantineRootWithNoSessionFolder() {
        // Both `<uid>` and `<session>` are required.
        XCTAssertFalse(HelperValidation.isAcceptableQuarantineDirectory(
            "/Library/Application Support/MacUninstall/Quarantine"
        ))
        XCTAssertFalse(HelperValidation.isAcceptableQuarantineDirectory(
            "/Library/Application Support/MacUninstall/Quarantine/501"
        ))
    }

    func testRejectsManifestFilesAndTraversalAsQuarantinedItems() {
        let session = "/Library/Application Support/MacUninstall/Quarantine/501/session-1"
        XCTAssertTrue(HelperValidation.isQuarantinedItem("\(session)/com.acme.plist", forUID: 501))
        XCTAssertFalse(HelperValidation.isQuarantinedItem("\(session)/com.acme.plist", forUID: 502))
        XCTAssertFalse(HelperValidation.isQuarantinedItem("\(session)/MANIFEST.txt", forUID: 501))
        XCTAssertFalse(HelperValidation.isQuarantinedItem("\(session)/.manifest.jsonl", forUID: 501))
        XCTAssertFalse(HelperValidation.isQuarantinedItem("\(session)/sub/file.plist", forUID: 501))
        XCTAssertFalse(HelperValidation.isQuarantinedItem("\(session)/..", forUID: 501))
    }

    func testHasNoSymlinkComponentsDetectsSymlinks() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "MacUninstallSymTest-\(UUID().uuidString)")
        let real = root.appending(path: "real")
        let link = root.appending(path: "link")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        defer { try? fm.removeItem(at: root) }

        XCTAssertTrue(HelperValidation.hasNoSymlinkComponents(at: real.appending(path: "child").path))
        XCTAssertFalse(HelperValidation.hasNoSymlinkComponents(at: link.appending(path: "child").path))
    }

    // MARK: - Launchd labels

    func testAcceptsRealLaunchdLabels() {
        for label in ["com.acme.helper", "io.tailscale.ipn.macsys", "com.acme.App-Updater", "a_b.c"] {
            XCTAssertTrue(HelperValidation.isValidLaunchdLabel(label), label)
        }
    }

    /// The label is concatenated into a launchd domain target, so anything that could
    /// change which domain is addressed has to be refused.
    func testRejectsLabelsThatCouldRedirectTheDomain() {
        for label in [
            "",
            "com.acme/../../system/com.apple.important",
            "system/com.apple.thing",
            "com.acme helper",
            "com.acme;reboot",
            "com.acme\nsystem/other",
            "com.acme$(whoami)",
            "com.acme`id`",
            "..",
            String(repeating: "a", count: 257),
        ] {
            XCTAssertFalse(
                HelperValidation.isValidLaunchdLabel(label),
                "\(label.debugDescription) must be refused"
            )
        }
    }
}

extension HelperValidationTests {

    func testQuarantineRootIsTheTopOfTheAppsOwnArea() {
        let session = "/Library/Application Support/MacUninstall/Quarantine/501/2026-08-04T21-32-47Z-abcd1234"
        XCTAssertEqual(
            HelperValidation.quarantineRoot(containing: session),
            "/Library/Application Support/MacUninstall"
        )
    }

    /// It must never return a root for something outside the quarantine vault.
    func testQuarantineRootIsNilForUnacceptableDirectories() {
        for directory in [
            "/Users/someone/Library/Application Support/SomethingElse",
            "/Users/someone/Library/Application Support/MacUninstall/Quarantine/501/x",
            "/Library/Application Support/MacUninstall/Quarantine/x",
            "/Library/Application Support/MacUninstall/Quarantine/501/../../../../..",
            "/tmp/MacUninstall/Quarantine/501/x",
        ] {
            XCTAssertNil(
                HelperValidation.quarantineRoot(containing: directory),
                "\(directory) must not yield a root"
            )
        }
    }
}
