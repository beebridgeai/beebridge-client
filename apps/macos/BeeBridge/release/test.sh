#!/bin/bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
source "$script_dir/common.sh"
export BEEBRIDGE_OSS_PYTHON=''

fixture_dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/beebridge-release-test.XXXXXXXX")
trap '/bin/rm -rf "$fixture_dir"' EXIT
mkdir "$fixture_dir/home"
version=1.2.3
build=42
app="$fixture_dir/image/BeeBridge.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.beeaicloud.BeeBridge</string>
    <key>CFBundleExecutable</key><string>BeeBridge</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.2.3</string>
    <key>CFBundleVersion</key><string>42</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict>
</plist>
PLIST
printf '%s\n' 'int main(void) { return 0; }' > "$fixture_dir/main.c"
export CFFIXED_USER_HOME="$fixture_dir/home"
/usr/bin/env HOME="$fixture_dir/home" /usr/bin/xcrun clang -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    "$fixture_dir/main.c" -o "$app/Contents/MacOS/BeeBridge"
/bin/cp "$app/Contents/MacOS/BeeBridge" "$app/Contents/Helpers/BeeBridgeCredential"
adhoc=(--force --sign - --timestamp=none)
/usr/bin/codesign "${adhoc[@]}" --options runtime --identifier "$helper_id" "$app/Contents/Helpers/BeeBridgeCredential"
/usr/bin/codesign "${adhoc[@]}" --options runtime --identifier "$app_id" "$app"

reject() {
    local expected=$1 log="$fixture_dir/last-rejection.log"
    shift
    if "$@" > "$log" 2>&1; then fail "Unexpected success. Expected $expected"; fi
    if ! /usr/bin/grep -Fq "$expected" "$log"; then
        /bin/cat "$log" >&2
        fail "Unexpected error. Expected $expected"
    fi
    printf 'Rejected as expected. %s\n' "$expected"
}

"$script_dir/verify.sh" local "$version" "$build" "$app"
reject 'CFBundleVersion must be 43' "$script_dir/verify.sh" local "$version" 43 "$app"
export BEEBRIDGE_TEAM_ID=MOCKTEAM01
reject 'Expected a valid Apple Developer ID Application signature' "$script_dir/verify.sh" release "$version" "$build" "$app"

thin="$fixture_dir/thin.app"
/usr/bin/ditto "$app" "$thin"
/usr/bin/xcrun lipo "$thin/Contents/Helpers/BeeBridgeCredential" -thin arm64 -output "$fixture_dir/thin-helper"
/bin/mv "$fixture_dir/thin-helper" "$thin/Contents/Helpers/BeeBridgeCredential"
/bin/chmod +x "$thin/Contents/Helpers/BeeBridgeCredential"
reject 'Expected exactly arm64 and x86_64' "$script_dir/verify.sh" local "$version" "$build" "$thin"

package_root="$fixture_dir/packages"
package_dir="$package_root/local-packaged/v$version-build$build"
image="$package_dir/$(release_image_name local "$version" "$build")"
"$script_dir/package-existing-app.sh" "$version" "$build" "$app" "$package_root"
/usr/bin/cmp "$app/Contents/MacOS/BeeBridge" "$package_dir/BeeBridge.app/Contents/MacOS/BeeBridge"
/usr/bin/cmp "$app/Contents/Helpers/BeeBridgeCredential" "$package_dir/BeeBridge.app/Contents/Helpers/BeeBridgeCredential"
reject 'Version directory already exists' "$script_dir/package-existing-app.sh" "$version" "$build" "$app" "$package_root"

# Reopen the finished image to check the layout Finder will use on first mount.
(
    volume="$fixture_dir/remounted"
    /bin/mkdir "$volume"
    /usr/bin/hdiutil attach "$image" -readonly -nobrowse -noautoopen -mountpoint "$volume" -quiet
    trap '/usr/bin/hdiutil detach "$volume" -quiet || exit 1' EXIT
    /usr/bin/cmp "$script_dir/dmg/install.tiff" "$volume/.background/install.tiff"
    /usr/bin/grep -aFq backgroundImageAlias "$volume/.DS_Store" || fail 'The Finder layout is missing its background picture.'
    /usr/bin/osascript - "$volume" <<'APPLESCRIPT'
on run argv
    set volumeFile to POSIX file (item 1 of argv)
    tell application "Finder"
        set installVolume to item volumeFile
        set w to make new Finder window to installVolume
        set savedView to current view of w
        set {appX, appY} to position of item "BeeBridge.app" of installVolume
        set {targetX, targetY} to position of item "Applications" of installVolume
        close w
        if savedView is not icon view or appX ≥ targetX or appY ≠ targetY then error "Expected BeeBridge to the left of Applications in icon view."
    end tell
end run
APPLESCRIPT
)

# Run website staging in a disposable checkout layout and exercise the actual gate.
mock_scripts="$fixture_dir/repo/apps/macos/BeeBridge/release"
mock_website="$fixture_dir/repo/build/macos-desktop/website/downloads/macos/beebridge"
old="$mock_website/v1.2.2"
mkdir -p "$mock_scripts" "$old"
/bin/cp "$script_dir/common.sh" "$script_dir/verify.sh" "$script_dir/stage-website.sh" "$mock_scripts/"
printf '%s\n' 'prior release, keep for rollback' > "$old/RELEASE-NOTES.md"
prior=$(/usr/bin/shasum -a 256 "$old/RELEASE-NOTES.md")
notes="$fixture_dir/RELEASE-NOTES.md"
printf '%s\n' 'Fixture release notes' > "$notes"
renamed="$fixture_dir/$(release_image_name release "$version" "$build")"
/bin/cp "$image" "$renamed"
reject 'Expected a valid Apple Developer ID Application signature' "$mock_scripts/stage-website.sh" "$version" "$build" "$renamed" "$notes"
[[ ! -e "$mock_website/v$version" ]] || fail 'A failed staging attempt published a version directory.'
reject 'Version directory already exists' "$mock_scripts/stage-website.sh" 1.2.2 "$build" "$renamed" "$notes"
[[ $(/usr/bin/shasum -a 256 "$old/RELEASE-NOTES.md") == "$prior" ]] || fail 'The previous release was changed.'

# Prove the Apple requirement is syntactically accepted and rejects the ad-hoc signature.
# codesign exit 3 specifically means a valid signature failed the designated requirement.
requirement=$(developer_id_requirement "$image_id" "$BEEBRIDGE_TEAM_ID")
status=0
/usr/bin/codesign --verify --strict -R "=$requirement" "$renamed" >/dev/null 2>&1 || status=$?
[[ "$status" == 3 ]] || fail "Unexpected Developer ID requirement result: $status"
printf '%s\n' 'Release verification and rollback checks passed.'
