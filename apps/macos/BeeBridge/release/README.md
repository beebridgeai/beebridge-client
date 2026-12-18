# BeeBridge macOS release

Build on a macOS host with Xcode 26 selected. The shared BeeBridge scheme builds the app and its credential helper for arm64 and x86_64 in Release using Swift 5 and the macOS 14.0 deployment target. It places the executables at `Contents/MacOS/BeeBridge` and `Contents/Helpers/BeeBridgeCredential`. Use the same source revision, Xcode build, SDK, version and build number to repeat the build. Apple signing timestamps, notarization tickets and DMG metadata can vary between runs, so keep the original artifacts and checksums for each published version.

Run the following commands from the repository root.

```sh
apps/macos/BeeBridge/release/preflight.sh
apps/macos/BeeBridge/release/build.sh local 0.1.0 1
```

The local command creates an ad-hoc signed `BeeBridge.app` and `BeeBridge-0.1.0-build1-macos-universal2-adhoc.dmg` under `build/macos-desktop/local/v0.1.0-build1/`. The DMG volume also says Local Ad-Hoc. `SHA256SUMS` covers the final image bytes and `BUILD.txt` records the source revision and toolchain. Both local and release packaging use Finder in a logged-in macOS session to save the icon layout and illustrated drag-to-install guide. macOS may ask the packaging terminal for permission to control Finder. The local build uses Xcode and macOS utilities with no signing account. Use this candidate for engineering checks. The ad-hoc signature lacks a Developer ID Team ID and Apple notarization.

## Package an existing local app with Command Line Tools

Copy the complete ad-hoc signed app bundle from the Xcode build, preserving its bundle structure and signature. If transferring it as one file, create and extract a ZIP with `ditto -c -k --keepParent` and `ditto -x -k`. On the packaging Mac, keep `package-existing-app.sh`, `common.sh`, `verify.sh` and the `dmg/` assets together. Apple Command Line Tools supply `lipo` and `otool`. The packaging command does not invoke Xcode or SwiftPM.

```sh
./package-existing-app.sh 0.1.0 1 /path/to/BeeBridge.app /path/to/output
```

The command verifies the input bundle and preserves its signatures. It creates and signs the ad-hoc disk image and verifies the mounted app, then writes the copied app, DMG and `SHA256SUMS` under `output/local-packaged/v0.1.0-build1/`. Run `shasum -a 256 -c SHA256SUMS` from that directory for an independent checksum check. The original and repackaged images can differ in bytes. Use the checksum produced alongside the actual image being shared.

## Developer ID signing and notarization

The release operator supplies the following existing references through the environment.

| Variable | Value |
| --- | --- |
| `BEEBRIDGE_TEAM_ID` | The expected ten-character Apple Developer Team ID. |
| `BEEBRIDGE_SIGNING_IDENTITY` | SHA-1 fingerprint of the Developer ID Application certificate. |
| `BEEBRIDGE_SIGNING_KEYCHAIN` | Absolute path to the dedicated signing keychain with the identity and private key. |
| `BEEBRIDGE_NOTARY_PROFILE` | Name of the existing notarytool profile authorized for the same team. |
| `BEEBRIDGE_NOTARY_KEYCHAIN` | Absolute path to the profile's dedicated keychain. If omitted, the script uses the signing keychain. |

The preflight prints presence and absence for those references and a valid Developer ID Application identity count from the configured dedicated signing keychain. With no configured keychain, it counts the System keychain only. The operator arranges noninteractive access for `codesign` and `notarytool` before a release build. Keep the private key and notary credentials in the provisioned keychains.

Use one Developer ID Application identity for the app and the helper. The signing IDs are `com.beeaicloud.BeeBridge` and `com.beeaicloud.BeeBridge.Credential`. An upgrade must read the app’s legacy Keychain items and replace the installed helper with the same designated signing requirement. The upgraded helper reads the local credentials file. Keep the signing Team ID and both identifiers stable across releases, and coordinate any change with the credential helper owner. The current project declares no custom signing entitlements. The release verifier checks both architectures of each signature, Apple’s Developer ID certificate chain, the expected Team ID, hardened runtime and signed timestamps. [Apple code signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)

```sh
apps/macos/BeeBridge/release/build.sh release 0.1.0 1
```

The command above submits two artifacts to Apple. It signs the helper before the app, submits a ZIP of the app, and staples the accepted ticket to the app. It packages that stapled app in a compressed drag-to-Applications DMG, signs the image, submits it and staples the image’s accepted ticket. Secure signing timestamps and these Apple service steps require network access. The script verifies the final DMG and its mounted app before recording the checksums and placing them under `build/macos-desktop/release/v0.1.0-build1/`. [Apple notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

Each run uses fresh intermediates under the ignored build directory. Xcode uses local packages or versions recorded in the project’s Package.resolved and skips package updates. A failed run leaves its diagnostic directory and, once submitted, Apple’s response and submission ID. If Apple’s wait times out, use the saved ID to check Apple’s result before retrying the upload. For a failed verification, use the saved build and notary diagnostics to establish what failed. Reserve a new build number for a new candidate once a build directory exists.

## Validate without access to the signing keychain

```sh
apps/macos/BeeBridge/release/verify.sh local 0.1.0 1 \
  build/macos-desktop/local/v0.1.0-build1/BeeBridge-0.1.0-build1-macos-universal2-adhoc.dmg

export BEEBRIDGE_TEAM_ID='<expected Apple Team ID>'
apps/macos/BeeBridge/release/verify.sh release 0.1.0 1 \
  build/macos-desktop/release/v0.1.0-build1/BeeBridge-0.1.0-build1-macos-universal2.dmg
```

Both commands also accept a standalone `BeeBridge.app`. The release check accepts only the expected Developer ID Application signer and uses the Mac’s Gatekeeper to evaluate notarization. Run it on a clean macOS 14+ machine with Xcode developer tools installed, Gatekeeper enabled and the network disconnected to check that the resulting DMG works offline. For offline first-launch acceptance, also test the normal Finder install flow on clean Intel and Apple Silicon Macs. The script opens the DMG read-only and detaches it after inspecting the app. To independently check Apple’s latest stapled-ticket records on a connected verification host, select `release-online`. That mode additionally runs Apple’s `stapler validate` for the DMG and its app. [Apple trusted execution troubleshooting](https://developer.apple.com/forums/thread/706442)

Run the local regressions with `apps/macos/BeeBridge/release/test.sh` on a macOS runner with permission to mount a test image. The fixture uses no real credentials and does not launch the app or run an installer.

## Intel compatibility checks

On Apple Silicon with Rosetta installed, run `arch -x86_64 xcrun swift test --package-path apps/macos/BeeBridge --force-resolved-versions --arch x86_64 --scratch-path /private/tmp/beebridge-rosetta-tests` to exercise the x86_64 tests. Record the commit and the execution environment alongside the results.

Use the same notarized candidate on an Intel Mac running macOS 14 for interactive acceptance. In a separate user account, install it in Finder, open it once offline, hide the menu bar item, and reopen the main window. Connect online, sign in, refresh usage, and make a request from each configured desktop tool. Upgrade an existing build 21 installation, exercise its existing Codex credential helper binding, and restore the previous Codex configuration and Claude Gateway profile. Record the OS, Mac model, tool versions, DMG checksum and results before publication.

For build 23, the release owner accepted the local results and waived both native Intel CI and physical Intel testing. The SwiftPM suite passed all 348 tests on arm64 and all 348 under Rosetta x86_64. No physical Intel Mac was available.

## Publish a macOS release

Build the release from a clean checkout of the commit intended for the platform tag (for example `macos-v0.1.0`). Choose a build number greater than those used for earlier candidates. Keep the build receipt and notarization submission records privately. Verify that the final app carries the project, TOMLDecoder, and LobeHub license texts in `Contents/Resources`.

The existing `stage-website.sh` can prepare a verified local directory containing the formal DMG, `SHA256SUMS`, and public release notes. It runs `verify.sh release-online` on the copied bytes. Upload those same files to a draft GitHub Release. Complete installation, account and upgrade checks on both Apple Silicon and Intel before publishing. With a legacy test account, confirm migration, restart the app, refresh the account and invoke the existing Codex binding. Confirm the backup can be restored and ordinary use no longer prompts for Keychain access. Download the published DMG without credentials and check its `SHA256SUMS`, then point the website to the immutable release asset. For a withdrawal, restore the previous verified website link, or remove the entry if this was the first release. Publish corrected bytes under a new version and tag.

## OSS backup on the build host

`build.sh` and `package-existing-app.sh` run the [installer backup](../../../../docs/oss-backup.md) after finalizing the output. Configure `beebridge.ossPython` in the trusted checkout or set `BEEBRIDGE_OSS_PYTHON` for one invocation. Backups inherit public read access, including ad-hoc images. Set `BEEBRIDGE_OSS_PYTHON=''` for a private build. An upload failure leaves the verified package in place for retry without another notarization.
