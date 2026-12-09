#!/bin/bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
source "$script_dir/common.sh"
[[ $# == 0 ]] || fail 'Usage: preflight.sh'
/usr/bin/sw_vers
printf 'Architecture: %s\n' "$(/usr/bin/uname -m)"
/usr/bin/xcodebuild -version
printf 'macOS SDK: %s\n' "$(/usr/bin/xcrun --sdk macosx --show-sdk-version)"
for ref in lipo otool notarytool stapler; do
    /usr/bin/xcrun --find "$ref" >/dev/null || fail "Xcode tool unavailable: $ref"
done
for ref in BEEBRIDGE_SIGNING_IDENTITY BEEBRIDGE_SIGNING_KEYCHAIN BEEBRIDGE_TEAM_ID BEEBRIDGE_NOTARY_PROFILE BEEBRIDGE_NOTARY_KEYCHAIN; do
    if [[ -n "${!ref:-}" ]]; then status=present; else status=absent; fi
    printf '%s: %s\n' "$ref" "$status"
done
keychain=${BEEBRIDGE_SIGNING_KEYCHAIN:-/Library/Keychains/System.keychain}
if release_keychain_path "$keychain" && count=$(identity_count "$keychain"); then
    if [[ -n "${BEEBRIDGE_SIGNING_KEYCHAIN:-}" ]]; then label='Dedicated signing keychain'; else label='System keychain'; fi
    printf '%s valid Developer ID Application identities: %s\n' "$label" "$count"
else
    printf '%s\n' 'Developer ID Application identity count unavailable.'
fi
