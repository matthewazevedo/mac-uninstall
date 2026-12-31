import Foundation
import Security

/// Builds the XPC code-signing requirement that pins the root daemon to its host app.
public enum CodeSigning {

    public static let appIdentifier = "com.macuninstall.app"

    #if DEBUG
    private static let isDebugBuild = true
    #else
    private static let isDebugBuild = false
    #endif

    /// The requirement a client must satisfy, derived from this helper's own signature.
    ///
    /// Reading it at runtime rather than baking in a team identifier means the same
    /// source builds correctly for a Developer ID release and for a local signed build,
    /// without a build-time substitution step that could silently produce a helper that
    /// accepts anyone.
    ///
    /// In non-debug builds, a missing team identifier fails closed (`nil`) so the XPC
    /// listener rejects all connections instead of degrading to an identifier-only check.
    public static let clientRequirement: String? = clientRequirement(
        teamID: ownTeamIdentifier(),
        allowAdHocFallback: isDebugBuild
    )

    public static func clientRequirement(
        teamID: String?,
        allowAdHocFallback: Bool
    ) -> String? {
        if let teamID, !teamID.isEmpty {
            return """
                anchor apple generic \
                and identifier "\(appIdentifier)" \
                and certificate leaf[subject.OU] = "\(teamID)"
                """
        }

        if allowAdHocFallback {
            return "identifier \"\(appIdentifier)\""
        }

        return nil
    }

    public static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }

        return teamIdentifier(for: staticCode)
    }

    public static func teamIdentifier(at url: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }

        return teamIdentifier(for: staticCode)
    }

    private static func teamIdentifier(for staticCode: SecStaticCode) -> String? {
        var info: CFDictionary?
        // kSecCSSigningInformation is required for kSecCodeInfoTeamIdentifier to be
        // populated; passing empty flags always yields nil even on Developer ID binaries.
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty else {
            return nil
        }
        return team
    }
}
