import Foundation

/// Leftovers that share one bundle-identifier-shaped name whose app is gone.
public struct OrphanGroup: Sendable, Identifiable, Hashable, Codable {
    public var id: String { identifier }
    /// The identifier every item in the group belongs to, e.g. `com.acme.App`.
    public var identifier: String
    public var leftovers: [Leftover]

    public init(identifier: String, leftovers: [Leftover]) {
        self.identifier = identifier
        self.leftovers = leftovers
    }

    public var totalSizeBytes: Int64 { leftovers.compactMap(\.sizeBytes).reduce(0, +) }
    public var totalSizeIsPartial: Bool { leftovers.contains { $0.sizeIsPartial } }
}

/// Finds data belonging to apps that are no longer installed.
///
/// Every other entry point starts from a bundle on disk, which means the app cannot
/// help at the moment people most want it to: after something has already been
/// dragged to the Trash and the Trash emptied. There is no identity to match against
/// then — so this works the other way round, reading the identifiers the filesystem
/// already holds and subtracting everything that still has an app behind it.
///
/// Deliberately narrow. Only names shaped like bundle identifiers are considered: a
/// folder called `Acme` could belong to anything, and guessing at it would propose
/// deletions with no evidence behind them. Everything found is reported at
/// ``Confidence/possible``, because an identifier with no installed app is a strong
/// hint and not a proof — the app may live on an external disk, or simply not be
/// where this looks.
public struct OrphanScanner: Sendable {

    public struct Options: Sendable {
        public var measureSizes: Bool
        public var safetyCheck: @Sendable (URL) -> Bool
        /// Reads an installed app's team and app groups. Injectable so tests can
        /// describe apps that do not exist on disk.
        public var readSigning: @Sendable (URL) -> SigningInfo?
        /// Lists directory paths contained in a `.bom` receipt when its plist's
        /// `InstallPrefixPath` is a container root such as `Applications` or `/`.
        public var readBOMDirectories: @Sendable (URL) -> [String]

        public init(
            measureSizes: Bool = true,
            safetyCheck: @escaping @Sendable (URL) -> Bool = { ProtectedPaths.isSafeToRemove($0) },
            readSigning: @escaping @Sendable (URL) -> SigningInfo? = { SigningInfo.read(bundleURL: $0) },
            readBOMDirectories: @escaping @Sendable (URL) -> [String] = { OrphanScanner.defaultBOMDirectories(at: $0) }
        ) {
            self.measureSizes = measureSizes
            self.safetyCheck = safetyCheck
            self.readSigning = readSigning
            self.readBOMDirectories = readBOMDirectories
        }
    }

    let locations: [SearchLocation]
    let options: Options

    public init(
        locations: [SearchLocation] = SearchLocations.standard(),
        options: Options = .init()
    ) {
        self.locations = locations
        self.options = options
    }

    /// - Parameter installedApps: Everything still installed. Anything belonging to
    ///   one of these — or merely sharing its vendor namespace — is left alone.
    public func scan(installedApps: [AppIdentity]) async -> [OrphanGroup] {
        // App discovery skips signatures to stay fast, but here they are the best
        // evidence there is: a group container named in an installed app's
        // entitlements is in use, whatever its name looks like.
        let signing = installedApps.compactMap { options.readSigning($0.bundleURL) }
        let live = LiveIdentifiers(apps: installedApps, signing: signing)

        let found = await withTaskGroup(of: [Leftover].self) { group in
            for location in locations {
                group.addTask { self.sweep(location, live: live) }
            }
            var all: [Leftover] = []
            for await leftovers in group { all.append(contentsOf: leftovers) }
            return all
        }

        var measured = LeftoverScanner.ordered(found)
        if options.measureSizes {
            measured = await LeftoverScanner(locations: []).measureSizes(for: measured)
        }

        return Self.grouped(measured)
    }

    private func sweep(_ location: SearchLocation, live: LiveIdentifiers) -> [Leftover] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: location.url, includingPropertiesForKeys: [.isDirectoryKey], options: []
        ) else { return [] }

        let liveReceiptStems = location.category == .receipts
            ? Self.liveReceiptStems(
                in: entries,
                live: live,
                readBOMDirectories: options.readBOMDirectories
            )
            : []

        var found: [Leftover] = []
        for entry in entries {
            if Task.isCancelled { break }
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            let stem = Matcher.stem(of: entry.lastPathComponent, isDirectory: isDirectory)

            guard Matcher.looksLikeBundleIdentifier(stem),
                  !Matcher.isAppleOwned(name: stem),
                  !live.claims(stem),
                  !live.claims(Self.normalized(stem)),
                  !liveReceiptStems.contains(stem),
                  options.safetyCheck(entry) else { continue }

            found.append(Leftover(
                url: entry,
                category: location.category,
                // Never more than this. Nothing here was matched against an app —
                // the evidence is the absence of one.
                confidence: .possible,
                reason: "Belongs to \(Self.groupIdentifier(for: stem)), which is not installed.",
                requiresAdmin: location.requiresAdmin
            ))
        }
        return found
    }

    /// A `.pkg` receipt's `PackageIdentifier` is Apple's installer namespace, which
    /// vendors are free to keep entirely separate from their app's own
    /// `CFBundleIdentifier` — Tailscale's receipt is `com.tailscale.ipn.macsys` for an
    /// app whose bundle ID is `io.tailscale.ipn.macsys`. No bundle-ID heuristic
    /// bridges that gap, so this reads what the receipt itself says it installed
    /// (`InstallPrefixPath`), and when that prefix is a container root like
    /// `Applications` or `/`, checks the sibling `.bom` for any installed app bundle.
    static func liveReceiptStems(
        in entries: [URL],
        live: LiveIdentifiers,
        readBOMDirectories: (URL) -> [String] = { defaultBOMDirectories(at: $0) }
    ) -> Set<String> {
        var stems: Set<String> = []
        let bomsByStem = Dictionary(
            entries
                .filter { $0.pathExtension == "bom" }
                .map { (Matcher.stem(of: $0.lastPathComponent, isDirectory: false), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let containerPrefixes: Set<String> = ["", "/", "Applications", "/Applications"]

        for entry in entries where entry.pathExtension == "plist" {
            if Task.isCancelled { break }
            let stem = Matcher.stem(of: entry.lastPathComponent, isDirectory: false)
            guard !Matcher.isAppleOwned(name: stem),
                  !live.claims(stem),
                  !live.claims(Self.normalized(stem)) else {
                continue
            }
            guard let plist = AppScanner.readPlist(at: entry),
                  let prefix = plist["InstallPrefixPath"] as? String else {
                continue
            }

            let normalizedPrefix = "/" + prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if live.claimsPath(normalizedPrefix) {
                stems.insert(stem)
                continue
            }

            guard containerPrefixes.contains(prefix),
                  let bomURL = bomsByStem[stem] else {
                continue
            }

            let prefixBase = normalizedPrefix == "/" ? "" : normalizedPrefix
            for rawDir in readBOMDirectories(bomURL) {
                let relative = rawDir.hasPrefix("./") ? String(rawDir.dropFirst(2)) : rawDir
                guard relative.hasSuffix(".app") else { continue }
                let candidate = prefixBase + "/" + relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if live.claimsPath(candidate) {
                    stems.insert(stem)
                    break
                }
            }
        }
        return stems
    }

    public static func defaultBOMDirectories(at bomURL: URL) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lsbom")
        process.arguments = ["-d", "-s", bomURL.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }

    static func grouped(_ leftovers: [Leftover]) -> [OrphanGroup] {
        // Fold case for the dictionary key so `com.Acme.App` and `com.acme.app`
        // land in one group while preserving the first-seen display spelling.
        var groups: [String: (identifier: String, leftovers: [Leftover])] = [:]
        for leftover in leftovers {
            let stem = Matcher.stem(of: leftover.url.lastPathComponent, isDirectory: false)
            let identifier = groupIdentifier(for: stem)
            let key = identifier.lowercased()
            if var existing = groups[key] {
                existing.leftovers.append(leftover)
                groups[key] = existing
            } else {
                groups[key] = (identifier, [leftover])
            }
        }

        return groups.values
            .map { OrphanGroup(identifier: $0.identifier, leftovers: $0.leftovers) }
            // Biggest first: the reason to run this is to reclaim space, and an
            // identifier is not something anyone wants to read alphabetically.
            .sorted {
                if $0.totalSizeBytes != $1.totalSizeBytes {
                    return $0.totalSizeBytes > $1.totalSizeBytes
                }
                return $0.identifier.lowercased() < $1.identifier.lowercased()
            }
    }

    /// `com.acme.App.helper` and `com.acme.App` are one app's data, so they are one
    /// group. Three segments is where a vendor's namespace stops and a product
    /// begins, in the convention Apple documents and vendors follow.
    static func groupIdentifier(for stem: String) -> String {
        let parts = normalized(stem).split(separator: ".")
        guard parts.count > 3 else { return normalized(stem) }
        return parts.prefix(3).joined(separator: ".")
    }

    /// Drops the wrappers that sit in front of a real identifier.
    ///
    /// Group containers are named `Q6L2SF6YDW.com.acme.shared` or
    /// `group.com.acme.shared`, so the identifier that decides whether an app still
    /// owns this folder is not at the start of the name. Reading it as one would list
    /// an installed app's group container as an orphan.
    static func normalized(_ stem: String) -> String {
        var parts = stem.split(separator: ".").map(String.init)
        var stripped = 0
        // Stop while at least two segments remain: `2BUA8C4S2C.com.1password` is a
        // whole group container name, and requiring four segments left it unstripped,
        // so 1Password's live SSH-agent container was listed as an orphan.
        while parts.count > 2, stripped < 2, let first = parts.first,
              first.lowercased() == "group" || isTeamIdentifier(first) {
            parts.removeFirst()
            stripped += 1
        }
        return parts.joined(separator: ".")
    }

    /// Apple issues these as ten upper-case alphanumerics, e.g. `Q6L2SF6YDW`.
    static func isTeamIdentifier(_ value: String) -> Bool {
        value.count == 10 && value.allSatisfy { ($0.isLetter && $0.isUppercase) || $0.isNumber }
    }

}

/// The identifiers that still have an app behind them.
struct LiveIdentifiers: Sendable {
    private let identifiers: Set<String>
    private let prefixes: Set<String>
    private let installedPaths: Set<String>
    private let teamIDs: Set<String>
    private let appGroups: Set<String>

    init(apps: [AppIdentity], signing: [SigningInfo] = []) {
        var identifiers: Set<String> = []
        var prefixes: Set<String> = []
        var installedPaths: Set<String> = []
        var teamIDs: Set<String> = []
        for app in apps {
            if let team = app.teamID, !team.isEmpty { teamIDs.insert(team.lowercased()) }
            for identifier in app.strongIdentifiers { identifiers.insert(identifier.lowercased()) }
            if let prefix = app.reverseDNSPrefix { prefixes.insert(prefix.lowercased()) }
            installedPaths.insert(app.bundleURL.standardizedFileURL.path)
        }
        self.identifiers = identifiers
        self.prefixes = prefixes
        self.installedPaths = installedPaths
        for info in signing {
            if let team = info.teamID, !team.isEmpty { teamIDs.insert(team.lowercased()) }
        }
        self.teamIDs = teamIDs
        self.appGroups = Set(signing.flatMap(\.appGroups).map { $0.lowercased() })
    }

    /// True when `path` is exactly where a still-installed app lives.
    func claimsPath(_ path: String) -> Bool {
        installedPaths.contains(URL(fileURLWithPath: path).standardizedFileURL.path)
    }

    /// True when an installed app could plausibly own this name.
    ///
    /// The vendor prefix is included on purpose, and it is the conservative choice:
    /// `com.google.Keystone` is Chrome's shared updater, not an orphan, for as long as
    /// any Google app is installed. Missing a real orphan costs the user nothing but a
    /// folder that stays; proposing a live app's shared component is the
    /// cross-contamination bug this project already fixed once.
    func claims(_ stem: String) -> Bool {
        let lowered = stem.lowercased()
        if appGroups.contains(where: { lowered == $0 || lowered.hasPrefix($0 + ".") }) {
            return true
        }
        // A team identifier is issued by Apple to one developer, and macOS only lets
        // that developer's apps use `<TeamID>.*` group containers. While any app from
        // the team is installed, such a container may be in use by it — 1Password's
        // holds its SSH agent socket — whatever the rest of the name says.
        if let first = lowered.split(separator: ".").first, teamIDs.contains(String(first)) {
            return true
        }
        if identifiers.contains(where: { Matcher.matchesIdentifier(stem: lowered, identifier: $0) }) {
            return true
        }
        return prefixes.contains { lowered == $0 || lowered.hasPrefix($0 + ".") }
    }
}
