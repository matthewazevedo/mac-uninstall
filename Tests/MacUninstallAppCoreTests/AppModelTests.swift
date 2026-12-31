import MacUninstallCore
import XCTest
@testable import MacUninstallAppCore

/// The model decides what is ticked before anything is removed, which makes it part
/// of the safety story rather than a detail of the views.
@MainActor
final class AppModelTests: XCTestCase {

    private func identity(_ name: String, at path: String, bundleID: String? = nil) -> AppIdentity {
        AppIdentity(
            bundleURL: URL(fileURLWithPath: path),
            bundleID: bundleID,
            displayName: name
        )
    }

    private func leftover(
        _ path: String,
        _ confidence: Confidence = .certain,
        admin: Bool = false,
        size: Int64? = nil,
        partial: Bool = false
    ) -> Leftover {
        Leftover(
            url: URL(fileURLWithPath: path),
            category: .supportFiles,
            confidence: confidence,
            reason: "test",
            sizeBytes: size,
            sizeIsPartial: partial,
            requiresAdmin: admin
        )
    }

    private func makeModel(with leftovers: [Leftover]) -> AppModel {
        let model = AppModel()
        model.scanResult = ScanResult(
            identity: identity("Acme", at: "/Applications/Acme.app", bundleID: "com.acme.App"),
            leftovers: leftovers
        )
        return model
    }

    // MARK: - The app list

    func testSearchMatchesNameOrIdentifier() {
        let model = AppModel()
        model.installedApps = [
            identity("Acme", at: "/Applications/Acme.app", bundleID: "com.acme.App"),
            identity("Birdo", at: "/Applications/Birdo.app", bundleID: "com.birdo.App"),
        ]

        model.searchText = "birdo"
        XCTAssertEqual(model.filteredApps.map(\.displayName), ["Birdo"])

        model.searchText = "com.acme"
        XCTAssertEqual(model.filteredApps.map(\.displayName), ["Acme"])

        model.searchText = ""
        XCTAssertEqual(model.filteredApps.count, 2)
    }

    /// Apple's own apps are listed so the sidebar matches Finder, but they are split
    /// out because their bundles cannot be removed.
    func testSystemAppsAreSeparatedFromRemovableOnes() {
        let model = AppModel()
        model.installedApps = [
            identity("Acme", at: "/Applications/Acme.app"),
            identity("Mail", at: "/System/Applications/Mail.app"),
        ]

        XCTAssertEqual(model.removableApps.map(\.displayName), ["Acme"])
        XCTAssertEqual(model.systemApps.map(\.displayName), ["Mail"])
    }

    // MARK: - Selection

    /// Only unambiguous matches are ticked. Everything else is a decision the user
    /// has to make, which is the entire argument the review screen makes.
    func testSelectingCertainOnlyLeavesEverythingElseUnticked() {
        let model = makeModel(with: [
            leftover("/Users/x/Library/Caches/com.acme.App", .certain),
            leftover("/Users/x/Library/Application Support/Acme", .likely),
            leftover("/Users/x/Library/Application Support/AcmeSoft", .possible),
        ])

        model.selectAll()
        XCTAssertEqual(model.selectedLeftovers.count, 3)
        XCTAssertTrue(model.selectionIncludesUnreviewed)

        model.selectCertainOnly()
        XCTAssertEqual(model.selectedLeftovers.map(\.confidence), [.certain])
        XCTAssertFalse(model.selectionIncludesUnreviewed)
    }

    func testTogglingAndGroupSelectionTrackTheSameSet() {
        let items = [
            leftover("/Users/x/Library/Caches/one"),
            leftover("/Users/x/Library/Caches/two"),
        ]
        let model = makeModel(with: items)
        model.selectedPaths = []

        model.toggle(items[0])
        XCTAssertEqual(model.selectedLeftovers.count, 1)
        model.toggle(items[0])
        XCTAssertTrue(model.selectedLeftovers.isEmpty)

        model.setSelection(true, for: items)
        XCTAssertEqual(model.selectedLeftovers.count, 2)
        model.setSelection(false, for: items)
        XCTAssertTrue(model.selectedLeftovers.isEmpty)
    }

    func testTheFooterKnowsWhenTheSelectionNeedsAPasswordOrIsOnlyAFloor() {
        let model = makeModel(with: [
            leftover("/Library/LaunchDaemons/com.acme.plist", admin: true, size: 100),
            leftover("/Users/x/Library/Caches/com.acme.App", size: 900, partial: true),
        ])
        model.selectAll()

        XCTAssertTrue(model.selectionNeedsAdmin)
        XCTAssertEqual(model.selectedSizeBytes, 1000)
        XCTAssertTrue(model.selectedSizeIsPartial, "One unmeasurable item makes the total a floor")
    }

    // MARK: - Sizes arriving late

    /// Sizes are measured after the list is on screen, and a big Library takes
    /// seconds. If the user has moved on, those numbers belong to another app.
    func testMeasurementsForAPreviousScanAreDiscarded() {
        let item = leftover("/Users/x/Library/Caches/com.acme.App")
        let model = makeModel(with: [item])

        var measured = item
        measured.sizeBytes = 4096

        model.applyMeasuredSizes([measured], from: URL(fileURLWithPath: "/Applications/Birdo.app"))
        XCTAssertNil(model.scanResult?.leftovers.first?.sizeBytes, "Wrong app, wrong numbers")

        model.applyMeasuredSizes([measured], from: URL(fileURLWithPath: "/Applications/Acme.app"))
        XCTAssertEqual(model.scanResult?.leftovers.first?.sizeBytes, 4096)
    }

    // MARK: - Orphans

    func testOpeningAGroupOfOrphansTicksNothing() {
        let model = AppModel()
        let group = OrphanGroup(identifier: "com.acme.App", leftovers: [
            leftover("/Users/x/Library/Preferences/com.acme.App.plist", .possible),
            leftover("/Users/x/Library/Caches/com.acme.App", .possible),
        ])
        model.orphanGroups = [group]

        model.inspect(group)

        XCTAssertEqual(model.phase, .reviewing)
        XCTAssertEqual(model.scanResult?.identity.bundleID, "com.acme.App")
        XCTAssertEqual(model.scanResult?.leftovers.count, 2)
        XCTAssertTrue(
            model.selectedLeftovers.isEmpty,
            "The absence of an app is a hint, not proof, so nothing is pre-selected"
        )
    }

    // MARK: - Navigation

    private func modelReviewingAnOrphanGroup() -> AppModel {
        let model = AppModel()
        let group = OrphanGroup(
            identifier: "com.acme.App",
            leftovers: [leftover("/Users/x/Library/Caches/com.acme.App", .possible)]
        )
        model.orphanGroups = [group]
        model.inspect(group)
        return model
    }

    /// Back from a group goes to the list rather than making the user search again.
    func testBackFromAGroupReturnsToTheOrphanList() {
        let model = modelReviewingAnOrphanGroup()

        model.goBack()

        XCTAssertEqual(model.phase, .orphans)
        XCTAssertNil(model.scanResult)
        XCTAssertEqual(model.orphanGroups.count, 1)
    }

    /// Home used to do what Back does here, which made it a second back button.
    func testHomeFromAGroupGoesToTheStartScreen() {
        let model = modelReviewingAnOrphanGroup()

        model.goHome()

        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.scanResult)
        XCTAssertTrue(model.orphanGroups.isEmpty)
    }

    func testBackTwiceFromAGroupReachesTheStartScreen() {
        let model = modelReviewingAnOrphanGroup()

        model.goBack()
        model.goBack()

        XCTAssertEqual(model.phase, .idle)
    }

    func testBackFromAnOrdinaryScanReturnsToTheStartScreen() {
        let model = makeModel(with: [leftover("/Users/x/Library/Caches/com.acme.App")])
        model.phase = .reviewing

        model.goBack()

        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.scanResult)
    }

    func testThereIsNowhereToGoFromTheStartScreenOrMidRemoval() {
        let model = AppModel()
        XCTAssertFalse(model.canGoBack)
        XCTAssertFalse(model.canGoHome)

        model.phase = .removing
        model.goHome()
        XCTAssertEqual(model.phase, .removing, "Leaving would lose the report of how it went")
    }

    // MARK: - Undo

    func testUndoDoesNothingWithoutARestorableRemoval() {
        let model = AppModel()
        model.undoableReceipt = nil

        model.undoLastRemoval()

        XCTAssertEqual(model.phase, .idle, "No receipt, no undo, and no dead-end state")
    }

    // MARK: - Drops

    func testDroppingSomethingThatIsNotAnAppSaysSoRatherThanScanning() {
        let model = AppModel()
        model.handleDrop(url: URL(fileURLWithPath: "/Users/x/Documents/notes.txt"))

        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.scanResult)
        XCTAssertEqual(model.phase, .idle)
    }

    // MARK: - Formatting

    func testAPartialMeasurementIsShownAsAFloor() {
        XCTAssertEqual(Int64(1_000).formattedBytes(partial: false), Int64(1_000).formattedBytes)
        XCTAssertTrue(Int64(1_000).formattedBytes(partial: true).hasPrefix("≥ "))
        XCTAssertEqual(leftover("/x", size: nil).sizeDescription, "—")
    }

    // MARK: - Concurrency & busy guards

    func testSwitchingFromOrphanReviewToAnInstalledAppResetsOrphanTarget() async {
        let model = AppModel(dependencies: .init(
            scanApp: { identity, _ in
                ScanResult(identity: identity, leftovers: [])
            },
            measureSizes: { $0 }
        ))
        let group = OrphanGroup(
            identifier: "com.acme.Old",
            leftovers: [leftover("/Users/x/Library/Caches/com.acme.Old", .possible)]
        )
        model.orphanGroups = [group]
        model.inspect(group)
        XCTAssertTrue(model.isOrphanTarget)

        model.scan(identity("Birdo", at: "/Applications/Birdo.app", bundleID: "com.birdo.App"))
        XCTAssertFalse(model.isOrphanTarget)

        // Wait briefly for the async scan task to finish.
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.phase, .reviewing)
        XCTAssertEqual(model.scanResult?.identity.displayName, "Birdo")
        XCTAssertFalse(model.isOrphanTarget)
    }

    func testStaleScanResultDoesNotOverwriteNewerScan() async {
        let firstStarted = AsyncStream<Void>.makeStream()
        let releaseFirst = AsyncStream<Void>.makeStream()

        let model = AppModel(dependencies: .init(
            scanApp: { identity, _ in
                if identity.displayName == "Slow" {
                    firstStarted.continuation.yield()
                    for await _ in releaseFirst.stream { break }
                }
                return ScanResult(identity: identity, leftovers: [])
            },
            measureSizes: { $0 }
        ))

        model.scan(identity("Slow", at: "/Applications/Slow.app", bundleID: "com.acme.Slow"))
        for await _ in firstStarted.stream { break }

        model.scan(identity("Fast", at: "/Applications/Fast.app", bundleID: "com.acme.Fast"))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.scanResult?.identity.displayName, "Fast")

        releaseFirst.continuation.yield()
        releaseFirst.continuation.finish()
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(model.scanResult?.identity.displayName, "Fast")
    }

    func testNavigationAndDropsAreIgnoredWhileBusy() {
        let model = AppModel(dependencies: .init(
            scanApp: { identity, _ in ScanResult(identity: identity, leftovers: []) },
            measureSizes: { $0 }
        ))
        model.phase = .removing

        model.scan(identity("Acme", at: "/Applications/Acme.app"))
        XCTAssertEqual(model.phase, .removing)

        model.findOrphans()
        XCTAssertEqual(model.phase, .removing)

        model.handleDrop(url: URL(fileURLWithPath: "/Applications/Acme.app"))
        XCTAssertEqual(model.phase, .removing)
        XCTAssertNil(model.errorMessage)
    }
}

@MainActor
final class RunningAppGuardTests: XCTestCase {

    /// A bare prefix test also matches `Acme.app.backup`, which is a different app
    /// that happens to sort next to this one.
    func testBundleContainmentRequiresAPathSeparator() {
        let bundle = URL(fileURLWithPath: "/Applications/Acme.app")

        XCTAssertTrue(RunningAppGuard.isInside(bundle, bundle: bundle))
        XCTAssertTrue(RunningAppGuard.isInside(
            URL(fileURLWithPath: "/Applications/Acme.app/Contents/MacOS/Acme"), bundle: bundle
        ))
        XCTAssertFalse(RunningAppGuard.isInside(
            URL(fileURLWithPath: "/Applications/Acme.app.backup/Contents/MacOS/Acme"), bundle: bundle
        ))
        XCTAssertFalse(RunningAppGuard.isInside(
            URL(fileURLWithPath: "/Applications/Birdo.app"), bundle: bundle
        ))
    }

    func testSafariDoesNotMatchOtherAppleApps() {
        let safari = AppIdentity(
            bundleURL: URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"),
            bundleID: "com.apple.Safari",
            displayName: "Safari"
        )
        let candidates: [RunningAppGuard.Candidate] = [
            .init(pid: 10, localizedName: "Finder", bundleID: "com.apple.finder", bundleURL: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")),
            .init(pid: 11, localizedName: "Dock", bundleID: "com.apple.dock", bundleURL: URL(fileURLWithPath: "/System/Library/CoreServices/Dock.app")),
            .init(pid: 12, localizedName: "Terminal", bundleID: "com.apple.Terminal", bundleURL: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")),
            .init(pid: 13, localizedName: "Safari", bundleID: "com.apple.Safari", bundleURL: safari.bundleURL),
            .init(pid: 14, localizedName: "Safari Web Content", bundleID: "com.apple.Safari.WebContent", bundleURL: nil),
        ]

        let matched = RunningAppGuard.matchingProcesses(for: safari, among: candidates, excludingPID: 999)
        XCTAssertEqual(Set(matched.map(\.pid)), [13, 14])
    }

    func testVendorSiblingsAreNotMatchedAndOwnPIDIsExcluded() {
        let chrome = AppIdentity(
            bundleURL: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
            bundleID: "com.google.Chrome",
            displayName: "Google Chrome"
        )
        let candidates: [RunningAppGuard.Candidate] = [
            .init(pid: 100, localizedName: "Google Chrome", bundleID: "com.google.Chrome", bundleURL: chrome.bundleURL),
            .init(pid: 101, localizedName: "Chrome Helper", bundleID: "com.google.Chrome.helper", bundleURL: chrome.bundleURL.appending(path: "Contents/Frameworks/Helper.app")),
            .init(pid: 102, localizedName: "Google Drive", bundleID: "com.google.drivefs", bundleURL: URL(fileURLWithPath: "/Applications/Google Drive.app")),
            .init(pid: 103, localizedName: "Embedded Unnamed", bundleID: nil, bundleURL: chrome.bundleURL.appending(path: "Contents/MacOS/crashpad")),
        ]

        let matched = RunningAppGuard.matchingProcesses(for: chrome, among: candidates, excludingPID: 100)
        XCTAssertEqual(Set(matched.map(\.pid)), [101, 103])
    }
}
