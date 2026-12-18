#!/bin/bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
source "$script_dir/common.sh"

usage() { printf '%s\n' 'Usage: package-existing-app.sh VERSION BUILD APP OUTPUT_ROOT'; }
if [[ "${1:-}" == --help ]]; then usage; exit 0; fi
[[ $# == 4 ]] || { usage >&2; exit 2; }
version=$1 build=$2 source_app=$(absolute_path "$3") output_root=$(absolute_path "$4")
validate_version "$version" "$build"
[[ "$source_app" == *.app && -d "$source_app" && ! -L "$source_app" ]] || fail 'Pass the existing local ad-hoc BeeBridge.app bundle.'

begin_stage "${output_root%/}/local-packaged/v$version-build$build"
artifacts="$release_stage/artifacts"
app="$artifacts/BeeBridge.app"
image_name=$(release_image_name local "$version" "$build")
image="$artifacts/$image_name"

# Preserve and verify the input signatures. Only the new disk image is signed here.
/usr/bin/ditto "$source_app" "$app"
check_app_layout "$app" "$version" "$build"
check_app_signature "$app" local ''
make_disk_image "$app" "$image" "$local_volume_name"
/usr/bin/codesign --sign - --timestamp=none --identifier "$image_id" "$image" </dev/null
"$script_dir/verify.sh" local "$version" "$build" "$image"
(
    cd -- "$artifacts"
    /usr/bin/shasum -a 256 "$image_name" > SHA256SUMS
    /usr/bin/shasum -a 256 -c SHA256SUMS
)
finish_stage
printf 'Local ad-hoc artifacts in %s\n' "$release_dir"
/bin/cat "$release_dir/SHA256SUMS"
backup_installers "$release_dir"
