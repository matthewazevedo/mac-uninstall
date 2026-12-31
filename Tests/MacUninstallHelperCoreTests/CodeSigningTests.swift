import XCTest
@testable import MacUninstallHelperCore

final class CodeSigningTests: XCTestCase {

    func testClientRequirementPinsTeamIDWhenPresent() {
        let requirement = CodeSigning.clientRequirement(
            teamID: "F57J2WBYN8",
            allowAdHocFallback: false
        )
        XCTAssertEqual(
            requirement,
            """
            anchor apple generic \
            and identifier "com.macuninstall.app" \
            and certificate leaf[subject.OU] = "F57J2WBYN8"
            """
        )
    }

    func testClientRequirementFailsClosedInReleaseWithoutTeamID() {
        XCTAssertNil(
            CodeSigning.clientRequirement(teamID: nil, allowAdHocFallback: false)
        )
        XCTAssertNil(
            CodeSigning.clientRequirement(teamID: "", allowAdHocFallback: false)
        )
    }

    func testClientRequirementAllowsAdHocFallbackOnlyWhenPermitted() {
        XCTAssertEqual(
            CodeSigning.clientRequirement(teamID: nil, allowAdHocFallback: true),
            "identifier \"com.macuninstall.app\""
        )
    }

    func testReadsTeamIdentifierFromSignedHelperBinaryIfPresent() throws {
        let helperURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appending(path: "dist/MacUninstall.app/Contents/MacOS/com.macuninstall.helper")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: helperURL.path),
            "No built helper bundle in dist/"
        )
        let teamID = CodeSigning.teamIdentifier(at: helperURL)
        // Only assert if the binary is actually signed with a team ID.
        if let teamID {
            XCTAssertEqual(teamID.count, 10)
        } else {
            throw XCTSkip("Built helper bundle is ad-hoc signed without a team identifier")
        }
    }
}
