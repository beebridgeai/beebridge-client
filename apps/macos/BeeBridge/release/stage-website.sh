#!/bin/bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
source "$script_dir/common.sh"
repo_dir=$(cd -- "$script_dir/../../../.." && pwd -P)

usage() { printf '%s\n' 'Usage: stage-website.sh VERSION BUILD DMG RELEASE_NOTES.md'; }
if [[ "${1:-}" == --help ]]; then usage; exit 0; fi
[[ $# == 4 ]] || { usage >&2; exit 2; }
version=$1 build=$2 image=$(absolute_path "$3") notes=$(absolute_path "$4")
validate_version "$version" "$build"
validate_team "${BEEBRIDGE_TEAM_ID:-}"
[[ -f "$image" && ! -L "$image" && "$image" == *.dmg ]] || fail 'Pass a regular .dmg file.'
[[ -f "$notes" && -s "$notes" && ! -L "$notes" ]] || fail 'Pass nonempty release notes.'

begin_stage "$repo_dir/build/macos-desktop/website/downloads/macos/beebridge/v$version"
image_name=$(release_image_name release "$version" "$build")
artifacts="$release_stage/artifacts"
# Verify the same bytes that will be published, regardless of the source filename.
/bin/cp "$image" "$artifacts/$image_name"
"$script_dir/verify.sh" release-online "$version" "$build" "$artifacts/$image_name"
/bin/cp "$notes" "$artifacts/RELEASE-NOTES.md"
(
    cd -- "$artifacts"
    /usr/bin/shasum -a 256 "$image_name" > SHA256SUMS
    /usr/bin/shasum -a 256 -c SHA256SUMS
)
finish_stage
printf 'Website files staged locally in %s\n' "$release_dir"
