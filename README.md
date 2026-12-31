# Mac Uninstall

Removing a Mac app by dragging it to the Trash leaves its data behind — preferences,
caches, containers, launch daemons, privileged helpers. This app finds the rest of the
footprint, shows you exactly what it found and why, and moves it somewhere you can get
it back from.

## Install

Download `MacUninstall.dmg` from the
[latest release](https://github.com/matthewazevedo/mac-uninstall/releases/latest),
open it, and drag the app to Applications.

**It has to live in `/Applications`.** launchd only resolves the bundled helper daemon
for apps installed there; anywhere else the app still works, but system-level removals
fall back to asking for your password every time. The app detects this and says so.

Then grant **Full Disk Access** in System Settings → Privacy & Security. Without it,
protected folders read as *empty* rather than erroring, so leftovers are silently
missed — the app shows a warning banner rather than pretending the scan was complete.

## Updating

The app updates itself through [Sparkle](https://sparkle-project.org). It checks once a
day and on **Mac Uninstall → Check for Updates…**, but never installs anything on its
own: an app whose whole argument is that it shows you what it will delete before it
deletes it should not replace itself without asking either.

An update is only accepted if it is signed by the project's EdDSA key. The public half
is compiled into the app (`SPARKLE_PUBLIC_KEY` in `Scripts/build-app.sh`); the private
half lives in the maintainer's login keychain and in one CI secret. Serving a malicious
feed is not enough to ship code — the signature is checked before anything is unpacked.

The feed is `releases/latest/download/appcast.xml`. GitHub resolves that to whichever
release is newest, so the URL baked into every copy of the app never changes while the
file behind it does. **This requires the repository to be public**, since an installed
copy fetches the feed and the disk image with no credentials.

Cutting a release, and rehearsing an update against a local feed before shipping one,
are in [CONTRIBUTING.md](CONTRIBUTING.md).

## Status

Working v1. Scanning, review, and removal all function end to end. Distributed directly
(not via the Mac App Store), because the sandbox cannot read other apps' Library folders
and a sandboxed uninstaller cannot honestly claim to be thorough.

The privileged helper is verified working on macOS 26: installed from `/Applications`,
registered via `SMAppService`, activated on demand by launchd as root, and reached over
XPC with the code-signature pin enforced.

Released builds are signed with Developer ID, notarised and stapled by the release
workflow, so they open on a Mac that has never seen them without a Gatekeeper warning.
A local `Scripts/build-app.sh` build is signed but not notarised, which is fine on the
machine that built it.

Apple Silicon only. `swift build` produces a native binary, so the appcast advertises
`arm64` and an Intel Mac is correctly never offered an update. Building universal would
mean compiling both slices and `lipo`-ing them together in the bundle assembly.

## Build and run

```bash
Scripts/build-app.sh release
```

The signed bundle lands in `dist/MacUninstall.app`.

**Keep this repository out of iCloud Drive or any syncing folder.** A file provider
re-attaches a `com.apple.FinderInfo` xattr within seconds of each write, and `codesign`
refuses to seal a bundle carrying one, so builds fail strict verification no matter how
often the xattr is stripped. Sync can also revert uncommitted edits without warning.

**Install it to `/Applications` to use the privileged helper.** launchd only resolves a
bundled daemon for apps in Applications; anywhere else, `SMAppService` reports the
service as not found. The app detects this and says so rather than failing silently.

Then build the installer:

```bash
Scripts/make-dmg.sh
```

That produces `dist/MacUninstall.dmg` — the app beside an `/Applications` alias, so
the install gesture is the one that puts it where the helper needs it. The image is
signed with the same Developer ID as the app.

A DMG rather than a `.pkg`: signing a package needs a *Developer ID Installer*
certificate, which is a different cert from the *Developer ID Application* one, and
the drag gesture makes the `/Applications` requirement visible rather than silent.

Finally, notarise. Store credentials once — this prompts for an app-specific
password, so run it yourself:

```bash
xcrun notarytool store-credentials MacUninstall --apple-id "you@example.com" --team-id F57J2WBYN8
```

```bash
Scripts/notarize.sh
```

```bash
swift test
```

Grant **Full Disk Access** in System Settings → Privacy & Security. Without it, protected
folders read as *empty* rather than erroring, so leftovers are silently missed. The app
detects this and shows a warning banner instead of pretending the scan was complete.

Full Disk Access is bound to the code-signing identity, so an ad-hoc build must be
re-granted after each rebuild. Set `MACUNINSTALL_SIGN_IDENTITY` to a Developer ID to get
a stable identity you can also notarise.

## How matching works

A bundle identifier alone finds only a fraction of a real app's footprint. Six signals
are collected per app and matched as a union, each carrying its own confidence:

| Signal | Example | Confidence |
| --- | --- | --- |
| Bundle ID and dotted children | `com.acme.App.helper.plist` | Certain |
| Nested helper and login-item IDs | `com.acme.App.Updater` | Certain |
| Reverse-DNS siblings | `com.acme.SharedUpdater` | Likely |
| Executable or display name | `~/Library/Logs/Acme` | Likely |
| Team identifier prefix | `AB12CD34EF.com.acme.group` | Likely |
| Vendor name | `Application Support/AcmeSoft` | Needs review |
| File contents referencing the app | `com.todesktop.230313mzl4w4u92.plist` | Needs review |

That last row matters: Electron and ToDesktop apps store data under opaque identifiers
that no name rule can match, so unmatched preference files are searched for the app's
identifier and bundle path.

**Only `Certain` matches are ticked by default.** Everything else is listed with a
plain-English reason and left for you to decide.

## Apps you have already removed

Dragging an app to the Trash first and looking for a cleaner afterwards is the normal
order of events, and it is the one case a bundle-driven scan cannot serve: there is no
identity left to match against. **Find leftovers from removed apps** works the other way
round — it reads the bundle identifiers your Library already holds and subtracts
everything that still has an app behind it.

Only reverse-DNS names are considered. A folder called `Acme` could belong to anything,
and guessing at it would propose deletions with no evidence behind them. Everything found
is listed as *Needs review* and nothing is pre-selected: an identifier with no installed
app is a strong hint, not a proof — the app may live on an external disk, or somewhere
this does not look.

Anything an installed app could still own is left alone, including its whole vendor
namespace and its group containers, which are named `<TeamID>.com.acme.shared` and so do
not carry the owning identifier at the front. `com.google.Keystone` is Chrome's shared
updater, not an orphan. Missing a real orphan costs you a folder that stays; the opposite
mistake destroys a working app's data.

## Safety

The core risk in this category is deleting something shared. The design answers it in
four places:

1. **Vendor folders are never claimed whole.** Uninstalling Chrome proposes
   `Application Support/Google/Chrome`, not `Application Support/Google`, because the
   latter also holds Google Drive's data. The scanner descends into a shared parent and
   prefers specific children.
2. **Embedded third-party frameworks are not evidence.** Sparkle, Electron, and crash
   reporters ship inside hundreds of apps. Only nested bundle IDs within the app's own
   namespace count.
3. **macOS system files are never attributed to an app.** `com.apple.dock.plist` names
   every app with a Dock tile; being mentioned in a shared system registry is normal and
   proves nothing.
4. **Nothing is ever hard-deleted.** User files go to the Trash, so Finder's *Put Back*
   works. Root-owned files are moved to a timestamped, root-owned quarantine folder under
   `/Library/Application Support/MacUninstall/Quarantine/<uid>/` with a `MANIFEST.txt`
   of their original paths and a root-owned `.manifest.jsonl` ledger checked by Undo.

Every path is re-validated against `ProtectedPaths` immediately before removal,
independently of how it entered the plan. The filesystem root, system directories,
top-level user folders, Library container roots, keychains, and iCloud/CloudStorage
trees are refused unconditionally, as is anything outside the allowed roots or reached
through a symlink that escapes them.

Points 1–3 were each found by running the scanner against a real Mac; all three would
have caused data loss and none were visible against synthetic fixtures. They are locked
down by regression tests in `CrossContaminationTests`.

Running apps are quit before removal — many rewrite their preferences on exit and would
otherwise recreate the files just deleted.

Every removal writes a receipt of where each item went, so **Undo** puts the whole thing
back — including the root-owned items in quarantine, which Finder's *Put Back* cannot
help with. Restored system files get their ownership back rather than staying as the
user's, because a user-writable launch daemon is a privilege escalation. The offer
appears only while the files are still where the removal left them; emptying the Trash
withdraws it rather than leaving a button that cannot work.

## Layout

```
Sources/MacUninstallCore/     Pure Foundation; safe to link into a root process
  Models/       AppIdentity, Leftover, Confidence, ScanResult
  Discovery/    AppScanner — bundle identity, code signature, nested helpers
  Scanning/     SearchLocation catalog, Matcher, LeftoverScanner, OrphanScanner
  Removal/      Remover, PrivilegedExecutor, HelperClient, HelperValidation,
                RemovalReceipt
  Support/      ProtectedPaths, PermissionChecker
Sources/MacUninstallHelperCore/ Testable helper daemon service and code-signing pin
Sources/MacUninstallHelper/     The root daemon entrypoint: XPC listener
Sources/MacUninstallAppCore/    AppModel and RunningAppGuard — the app's own logic, in a
                                library because a SwiftPM executable cannot be tested
Sources/MacUninstallApp/        SwiftUI views and the app entry point
  Updater.swift   Sparkle; linked by the app alone, never by the root daemon
Tests/                          Unit and read-only smoke tests across Core, AppCore, and HelperCore
```

Every branch and pull request builds all three products and runs the tests on a macOS
runner — see `.github/workflows/ci.yml`.

## The privileged helper

System-level leftovers — launch daemons, privileged helper tools, installer receipts —
need root to remove. Rather than prompting for a password on every uninstall, the app
ships a daemon that `SMAppService` installs from inside its own bundle. There is no
separate installer and no `setuid` binary. The user approves it once under Login Items.

The interface across that boundary is a fixed vocabulary of three operations —
`quarantine`, `restore`, and `bootoutDaemon` — not "run this command". An earlier design
passed a shell script, which is fine for a one-shot authenticated prompt but would be a
local privilege-escalation hole in a daemon that stays installed: anything able to reach
the Mach service would get arbitrary root execution.

Boot-out is daemon-only because this process is root. A user agent lives in the calling
user's own launchd domain, which a uid-0 process cannot name — `gui/$(getuid())` there
resolves to `gui/0`, which is nobody's session — and which the user can reach without
any help.

The daemon trusts nothing the client sends:

- Callers are pinned to the app's code signature with `setCodeSigningRequirement`. The
  requirement is derived from the helper's *own* signature at runtime, so one source
  tree builds correctly for Developer ID and for local ad-hoc use without a build-time
  substitution that could silently produce a helper accepting anyone.
- Every path is re-validated against `ProtectedPaths` on the root side.
- The destination must be inside the caller's root-owned quarantine vault
  (`/Library/Application Support/MacUninstall/Quarantine/<uid>/<session>`), with no
  symlink components along the path — and `restore` refuses any pair not recorded in
  the helper's own root-owned `.manifest.jsonl` ledger.
- Launchd labels are restricted to a strict character set, because the label is
  concatenated into a domain target.

`MacUninstallCore` links no UI framework, so nothing from AppKit is ever loaded into a
root process. If the helper is absent or unapproved, `AdaptivePrivilegedExecutor` falls
back to the authenticated prompt — the app works before approval rather than
dead-ending.

## Known limitations

- `SMAppService.register()` can throw while the registration in fact succeeds — seen as
  "Operation not permitted" on a job launchd then bootstrapped normally. `HelperClient`
  re-reads the resulting status and trusts that over the thrown error.
- Full Disk Access and the helper approval both bind to the signing identity, so both
  must be re-granted whenever the certificate changes.
- Mac App Store item IDs are only read when an app declares `ITunesItemIdentifier`;
  parsing the signed receipt would cover the rest.
- A scan takes a few seconds on a full Library. Results render before sizes are
  measured, so the list is usable immediately.
- Undo works from the receipt of the last removal. It cannot help once the Trash has
  been emptied, and it says so by not offering itself.
- The scan for apps you have already removed only recognises reverse-DNS names, so a
  vendor folder like `Application Support/Acme` is not attributed to a missing app.
