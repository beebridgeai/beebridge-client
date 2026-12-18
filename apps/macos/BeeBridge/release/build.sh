#!/bin/bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
source "$script_dir/common.sh"
app_dir=$(cd -- "$script_dir/.." && pwd -P)
repo_dir=$(cd -- "$script_dir/../../../.." && pwd -P)

usage() { printf '%s\n' 'Usage: build.sh {local|release} VERSION BUILD'; }
if [[ "${1:-}" == --help ]]; then usage; exit 0; fi
[[ $# == 3 ]] || { usage >&2; exit 2; }
mode=$1 version=$2 build=$3
validate_version "$version" "$build"
[[ -f "$app_dir/BeeBridge.xcodeproj/project.pbxproj" ]] || fail 'The BeeBridge Xcode project is missing.'

case "$mode" in
    local)
        sign_args=(--force --sign - --timestamp=none)
        verify_mode=local
        volume_name=$local_volume_name
        ;;
    release)
        team=${BEEBRIDGE_TEAM_ID:-}
        identity=${BEEBRIDGE_SIGNING_IDENTITY:-}
        signing_keychain=${BEEBRIDGE_SIGNING_KEYCHAIN:-}
        notary_profile=${BEEBRIDGE_NOTARY_PROFILE:-}
        notary_keychain=${BEEBRIDGE_NOTARY_KEYCHAIN:-$signing_keychain}
        validate_team "$team"
        [[ "$identity" =~ ^[[:xdigit:]]{40}$ ]] || fail 'Provide the Developer ID Application certificate SHA-1 fingerprint in BEEBRIDGE_SIGNING_IDENTITY.'
        release_keychain_path "$signing_keychain" || fail 'Set BEEBRIDGE_SIGNING_KEYCHAIN to the absolute path of a dedicated signing keychain.'
        release_keychain_path "$notary_keychain" || fail 'Use a dedicated keychain for the notarization profile.'
        [[ -n "$notary_profile" ]] || fail 'Set BEEBRIDGE_NOTARY_PROFILE to an existing notarytool profile.'
        count=$(identity_count "$signing_keychain" "$identity") || fail 'Could not read the dedicated signing keychain.'
        [[ "$count" == 1 ]] || fail 'The selected keychain needs exactly one valid match for the configured Developer ID Application identity.'
        sign_args=(--force --sign "$identity" --keychain "$signing_keychain" --timestamp)
        verify_mode=release-online
        volume_name=BeeBridge
        ;;
    *) usage >&2; exit 2 ;;
esac

# Save the submission ID before waiting so a timeout can be investigated without a duplicate upload.
notarize() {
    local payload=$1 label=$2 submitted="$release_stage/$2-submission.plist" id status
    local auth=(--keychain-profile "$notary_profile" --keychain "$notary_keychain")
    /usr/bin/xcrun notarytool submit "$payload" "${auth[@]}" --output-format plist > "$submitted" </dev/null
    id=$(plist_string id "$submitted") || fail "Missing notarization submission ID for $label."
    [[ "$id" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || fail "Invalid notarization submission ID for $label."
    printf 'Apple notarization submission for %s is %s.\n' "$label" "$id"
    /usr/bin/xcrun notarytool wait "$id" "${auth[@]}" --timeout 30m --output-format plist > "$release_stage/$label-result.plist" </dev/null
    status=$(plist_string status "$release_stage/$label-result.plist") || fail "Missing notarization status for $label."
    [[ "$status" == Accepted ]] || fail "Apple notarization for $label returned $status ($id)."
}

begin_stage "$repo_dir/build/macos-desktop/$mode/v$version-build$build"
artifacts="$release_stage/artifacts"
app="$artifacts/BeeBridge.app"
image_name=$(release_image_name "$mode" "$version" "$build")
image="$artifacts/$image_name"

# Build both targets from the checked-out project with fresh intermediates and no Xcode signing.
printf 'Building BeeBridge %s build %s (%s).\n' "$version" "$build" "$mode"
if ! /usr/bin/xcodebuild -project "$app_dir/BeeBridge.xcodeproj" -scheme BeeBridge -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$release_stage/DerivedData" \
    -clonedSourcePackagesDirPath "$release_stage/SourcePackages" -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
    'ARCHS=arm64 x86_64' EXCLUDED_ARCHS= ONLY_ACTIVE_ARCH=NO MACOSX_DEPLOYMENT_TARGET=14.0 SWIFT_VERSION=5.0 \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= COMPILER_INDEX_STORE_ENABLE=NO \
    CONFIGURATION_BUILD_DIR="$release_stage/Products" MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" \
    build > "$release_stage/build.log" 2>&1; then
    /usr/bin/awk '
        /(^|[[:space:]])(fatal )?error:|\*\* BUILD FAILED \*\*/ {
            if (++count <= 12) print
        }
    ' "$release_stage/build.log" >&2
    fail 'The Release build failed.'
fi
/usr/bin/ditto "$release_stage/Products/BeeBridge.app" "$app"
check_app_layout "$app" "$version" "$build"

/usr/bin/codesign "${sign_args[@]}" --options runtime --identifier "$helper_id" "$app/Contents/Helpers/BeeBridgeCredential" </dev/null
/usr/bin/codesign "${sign_args[@]}" --options runtime --identifier "$app_id" "$app" </dev/null
check_app_signature "$app" "$mode" "${team:-}"
if [[ "$mode" == release ]]; then
    /usr/bin/syspolicy_check notary-submission "$app"
    /usr/bin/ditto -c -k --keepParent "$app" "$release_stage/BeeBridge.app.zip"
    notarize "$release_stage/BeeBridge.app.zip" app
    /usr/bin/xcrun stapler staple "$app"
fi

make_disk_image "$app" "$image" "$volume_name"
/usr/bin/codesign "${sign_args[@]}" --identifier "$image_id" "$image" </dev/null
if [[ "$mode" == release ]]; then
    check_signature "$image" "$image_id" release "$team" image
    notarize "$image" dmg
    /usr/bin/xcrun stapler staple "$image"
fi
"$script_dir/verify.sh" "$verify_mode" "$version" "$build" "$image"
(
    cd -- "$artifacts"
    /usr/bin/shasum -a 256 "$image_name" > SHA256SUMS
)
{
    printf 'Version: %s\nBuild: %s\nMode: %s\n' "$version" "$build" "$mode"
    printf 'Git HEAD: %s\n' "$(/usr/bin/git -C "$repo_dir" rev-parse HEAD)"
    tree_changes=$(GIT_OPTIONAL_LOCKS=0 /usr/bin/git -C "$repo_dir" status --porcelain -- "$app_dir")
    if [[ -n "$tree_changes" ]]; then printf '%s\n' 'App sources: working tree changes present'; fi
    /usr/bin/xcodebuild -version
    printf 'macOS SDK: %s\n' "$(/usr/bin/xcrun --sdk macosx --show-sdk-version)"
    if [[ "$mode" == release ]]; then
        printf 'Apple notarization app ID: %s\n' "$(plist_string id "$release_stage/app-submission.plist")"
        printf 'Apple notarization DMG ID: %s\n' "$(plist_string id "$release_stage/dmg-submission.plist")"
    fi
} > "$artifacts/BUILD.txt"
finish_stage
printf 'Artifacts in %s\n' "$release_dir"
/bin/cat "$release_dir/SHA256SUMS"
backup_installers "$release_dir"
