#!/bin/bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
source "$script_dir/common.sh"

usage() { printf '%s\n' 'Usage: verify.sh {local|release|release-online} VERSION BUILD APP_OR_DMG'; }
if [[ "${1:-}" == --help ]]; then usage; exit 0; fi
[[ $# == 4 ]] || { usage >&2; exit 2; }
mode=$1 version=$2 build=$3 artifact=$(absolute_path "$4")
validate_version "$version" "$build"
team=
online=no
case "$mode" in
    local) ;;
    release-online) online=yes; mode=release ;;
    release) ;;
    *) usage >&2; exit 2 ;;
esac
if [[ "$mode" == release ]]; then
    team=${BEEBRIDGE_TEAM_ID:-}
    validate_team "$team"
    if [[ $(/usr/sbin/spctl --status) != 'assessments enabled' ]]; then
        fail 'Enable Gatekeeper assessments on the verification Mac.'
    fi
fi

verify_app() {
    local app=$1
    check_app_layout "$app" "$version" "$build"
    check_app_signature "$app" "$mode" "$team"
    if [[ "$mode" == release ]]; then
        [[ -f "$app/Contents/CodeResources" && -s "$app/Contents/CodeResources" && ! -L "$app/Contents/CodeResources" ]] || fail 'The app is missing its stapled notarization ticket.'
        if [[ "$online" == yes ]]; then /usr/bin/xcrun stapler validate "$app"; fi
        /usr/bin/syspolicy_check distribution "$app"
    fi
}

mount_dir=
cleanup_image() {
    local status=$?
    trap - EXIT
    if [[ -n "$mount_dir" ]] && ! /usr/bin/hdiutil detach "$mount_dir" -quiet; then
        printf 'Could not detach %s\n' "$mount_dir" >&2
        exit 1
    fi
    /bin/rm -rf "$verify_dir"
    exit "$status"
}

case "$artifact" in
    *.app) verify_app "$artifact" ;;
    *.dmg)
        [[ -f "$artifact" && ! -L "$artifact" ]] || fail "Missing disk image: $artifact"
        check_signature "$artifact" "$image_id" "$mode" "$team" image
        /usr/bin/hdiutil verify "$artifact" -quiet
        if [[ "$mode" == release ]]; then
            if [[ "$online" == yes ]]; then /usr/bin/xcrun stapler validate "$artifact"; fi
            assessment=$(/usr/sbin/spctl --assess --type open --context context:primary-signature \
                --ignore-cache --no-cache --verbose=4 "$artifact" 2>&1) || fail 'Gatekeeper rejected the disk image.'
            /usr/bin/grep -Fxq 'source=Notarized Developer ID' <<< "$assessment" || fail 'Gatekeeper did not classify the disk image as Notarized Developer ID.'
        fi
        verify_dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/beebridge-verify.XXXXXXXX")
        trap cleanup_image EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        /bin/mkdir "$verify_dir/volume"
        /usr/bin/hdiutil attach "$artifact" -readonly -nobrowse -noautoopen -mountpoint "$verify_dir/volume" -quiet
        mount_dir="$verify_dir/volume"
        verify_app "$mount_dir/BeeBridge.app"
        [[ -L "$mount_dir/Applications" && $(/usr/bin/readlink "$mount_dir/Applications") == /Applications ]] || fail 'Expected a drag-to-Applications link on the disk image.'
        /usr/bin/hdiutil detach "$mount_dir" -quiet
        mount_dir=
        ;;
    *) fail 'Pass a .app or .dmg.' ;;
esac
printf 'Verified BeeBridge %s build %s (%s).\n' "$version" "$build" "$mode"
