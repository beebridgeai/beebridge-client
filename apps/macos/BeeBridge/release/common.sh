# Shared by the release entry points. Requires macOS system tools and Xcode.
export LC_ALL=C

fail() { printf 'BeeBridge release: %s\n' "$*" >&2; exit 1; }

validate_version() {
    [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || fail 'Use a three-part version such as 0.1.0.'
    [[ "$2" =~ ^[1-9][0-9]*$ ]] || fail 'Use a positive integer build number.'
}

validate_team() {
    [[ "$1" =~ ^[A-Z0-9]{10}$ ]] || fail 'Provide the expected ten-character Apple Team ID in BEEBRIDGE_TEAM_ID.'
}

absolute_path() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s/%s\n' "$PWD" "$1" ;;
    esac
}

app_id=com.beeaicloud.BeeBridge
helper_id=com.beeaicloud.BeeBridge.Credential
image_id=com.beeaicloud.BeeBridge.DiskImage
local_volume_name='BeeBridge (Local Ad-Hoc)'

plist_string() {
    /usr/bin/plutil -extract "$1" raw -expect string -o - "$2"
}

check_plist() {
    local value
    value=$(plist_string "$2" "$1") || fail "Missing $2 in the app's Info.plist."
    [[ "$value" == "$3" ]] || fail "The app's $2 must be $3."
}

check_macho() {
    local binary=$1 arch archs build_info
    [[ -f "$binary" && -x "$binary" && ! -L "$binary" ]] || fail "Missing executable: $binary"
    archs=$(/usr/bin/xcrun lipo -archs "$binary")
    case "$archs" in
        'arm64 x86_64'|'x86_64 arm64') ;;
        *) fail "Expected exactly arm64 and x86_64 in $binary (found $archs)." ;;
    esac
    for arch in arm64 x86_64; do
        build_info=$(/usr/bin/xcrun otool -arch "$arch" -l "$binary")
        if ! /usr/bin/awk '$1 == "cmd" { build = ($2 == "LC_BUILD_VERSION") }
            build && $1 == "platform" && ($2 == "1" || toupper($2) == "MACOS") { mac = 1 }
            build && $1 == "minos" && $2 ~ /^14\.0(\.0)?$/ { target = 1 }
            END { exit !(mac && target) }' <<< "$build_info"; then
            fail "Expected macOS 14.0 in the $arch Mach-O load commands of $binary."
        fi
    done
}

check_app_layout() {
    local app=$1 version=$2 build=$3 plist="$1/Contents/Info.plist"
    [[ -d "$app" && ! -L "$app" && -f "$plist" && ! -L "$plist" ]] || fail "Invalid app bundle: $app"
    check_plist "$plist" CFBundleIdentifier "$app_id"
    check_plist "$plist" CFBundleExecutable BeeBridge
    check_plist "$plist" CFBundlePackageType APPL
    check_plist "$plist" CFBundleShortVersionString "$version"
    check_plist "$plist" CFBundleVersion "$build"
    check_plist "$plist" LSMinimumSystemVersion 14.0
    check_macho "$app/Contents/MacOS/BeeBridge"
    check_macho "$app/Contents/Helpers/BeeBridgeCredential"
}

developer_id_requirement() {
    printf 'anchor apple generic and identifier "%s" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "%s"\n' "$1" "$2"
}

check_signature() {
    local path=$1 identifier=$2 mode=$3 team=$4 arch signature requirement
    shift 4
    if [[ "$mode" == release ]]; then
        requirement=$(developer_id_requirement "$identifier" "$team")
        if ! /usr/bin/codesign --verify --strict --all-architectures -R "=$requirement" "$path" >/dev/null 2>&1; then
            fail "Expected a valid Apple Developer ID Application signature for $identifier and the supplied Team ID."
        fi
    else
        /usr/bin/codesign --verify --strict --all-architectures "$path"
    fi
    for arch in "$@"; do
        local display=(--display --verbose=4)
        [[ "$arch" == image ]] || display+=(--architecture "$arch")
        signature=$(/usr/bin/codesign "${display[@]}" "$path" 2>&1) || fail "Cannot read the $arch code signature for $identifier."
        /usr/bin/grep -Fxq "Identifier=$identifier" <<< "$signature" || fail "Unexpected signing identifier for $identifier ($arch)."
        if [[ "$arch" != image ]]; then
            /usr/bin/grep -Eq '^CodeDirectory .*flags=[^(]+\(([^)]*,)?runtime(,[^)]*)?\)' <<< "$signature" || fail "Hardened runtime is missing for $identifier ($arch)."
        fi
        if [[ "$mode" == release ]]; then
            if [[ "$arch" != image ]]; then
                /usr/bin/grep -Fxq "TeamIdentifier=$team" <<< "$signature" || fail "Unexpected Team ID for $identifier ($arch)."
            fi
            /usr/bin/grep -q '^Timestamp=.' <<< "$signature" || fail "A trusted timestamp is missing for $identifier ($arch)."
        else
            /usr/bin/grep -Fxq 'Signature=adhoc' <<< "$signature" || fail "Expected an ad-hoc signature for $identifier ($arch)."
        fi
    done
}

check_app_signature() {
    local app=$1 mode=$2 team=$3
    check_signature "$app" "$app_id" "$mode" "$team" arm64 x86_64
    check_signature "$app/Contents/Helpers/BeeBridgeCredential" "$helper_id" "$mode" "$team" arm64 x86_64
    /usr/bin/codesign --verify --deep --strict --all-architectures "$app"
}

release_keychain_path() {
    # Select a dedicated keychain explicitly rather than using the login keychain.
    [[ "$1" == /* && -f "$1" && ! -L "$1" ]] || return 1
    case "${1##*/}" in
        login.keychain|login.keychain-db) return 1 ;;
    esac
}

identity_count() {
    local keychain=$1 wanted=${2:-}
    /usr/bin/security find-identity -v -p codesigning "$keychain" 2>/dev/null |
        /usr/bin/awk -v wanted="$wanted" '
            /^[[:space:]]*[0-9]+[)][[:space:]]+[[:xdigit:]]+[[:space:]]+"Developer ID Application:/ &&
                (wanted == "" || toupper($2) == toupper(wanted)) { n++ }
            /valid identities found/ { seen = 1 }
            END { if (!seen) exit 1; print n + 0 }
        '
}

release_image_name() {
    local suffix=
    [[ "$1" != local ]] || suffix=-adhoc
    printf 'BeeBridge-%s-build%s-macos-universal2%s.dmg\n' "$2" "$3" "$suffix"
}

make_disk_image() (
    local app=$1 image=$2 volume=$3 image_root="$release_stage/image-root"
    local writable_image="$release_stage/layout.dmg" mount_dir attempt
    /bin/mkdir -p "$image_root/.background"
    /usr/bin/ditto "$app" "$image_root/BeeBridge.app"
    /bin/ln -s /Applications "$image_root/Applications"
    /bin/cp "$script_dir/dmg/install.tiff" "$image_root/.background/install.tiff"

    # Finder's background alias must refer to the file on the image itself.
    /usr/bin/hdiutil create -quiet -srcfolder "$image_root" -volname "$volume" -fs HFS+ -format UDRW "$writable_image"
    /usr/bin/hdiutil attach "$writable_image" -noautoopen -nobrowse -plist > "$release_stage/layout-mount.plist"
    mount_dir=$(/usr/bin/xmllint --xpath 'string(//key[.="mount-point"]/following-sibling::string[1])' "$release_stage/layout-mount.plist")
    [[ -n "$mount_dir" ]] || fail 'Could not identify the mounted layout volume.'
    trap '/usr/bin/hdiutil detach "$mount_dir" -quiet || exit 1' EXIT
    /usr/bin/osascript "$script_dir/dmg/layout.applescript" "$mount_dir"
    # Finder writes view settings asynchronously after its window closes.
    for ((attempt=0; attempt<50; attempt++)); do
        [[ ! -s "$mount_dir/.DS_Store" ]] || break
        /bin/sleep 0.2
    done
    [[ -s "$mount_dir/.DS_Store" ]] || fail 'Finder did not save the disk image layout.'
    /usr/bin/hdiutil detach "$mount_dir" -quiet
    trap - EXIT
    /usr/bin/hdiutil convert "$writable_image" -format UDZO -o "$image" -quiet
)

release_dir=
release_lock=
release_stage=

cleanup_stage() {
    local status=$?
    trap - EXIT
    if [[ -n "$release_stage" ]]; then
        if [[ "$status" == 0 ]]; then
            /bin/rm -rf "$release_stage"
        else
            printf 'Diagnostic files retained at %s\n' "$release_stage" >&2
        fi
    fi
    if [[ -n "$release_lock" ]]; then /bin/rmdir "$release_lock"; fi
    exit "$status"
}

begin_stage() {
    release_dir=$1
    local parent="${release_dir%/*}" lock="$release_dir.lock"
    /bin/mkdir -p "$parent"
    [[ ! -e "$release_dir" && ! -L "$release_dir" ]] || fail "Version directory already exists: $release_dir"
    /bin/mkdir "$lock" 2>/dev/null || fail "Could not take the version lock: $lock"
    release_lock=$lock
    trap cleanup_stage EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    [[ ! -e "$release_dir" && ! -L "$release_dir" ]] || fail "Version directory already exists: $release_dir"
    release_stage=$(/usr/bin/mktemp -d "$parent/.beebridge-release.XXXXXXXX")
    /bin/mkdir "$release_stage/artifacts"
}

finish_stage() {
    [[ ! -e "$release_dir" && ! -L "$release_dir" ]] || fail "Version directory already exists: $release_dir"
    /bin/mv -h -n "$release_stage/artifacts" "$release_dir"
    [[ ! -e "$release_stage/artifacts" ]] || fail "Could not finalize version directory: $release_dir"
}

backup_installers() {
    local python=${BEEBRIDGE_OSS_PYTHON-}
    if [[ -z "${BEEBRIDGE_OSS_PYTHON+x}" ]]; then
        python=$(/usr/bin/git -C "$script_dir" config --local --get beebridge.ossPython 2>/dev/null) || return 0
    fi
    [[ -n "$python" ]] || return 0
    "$python" -I "$script_dir/../../../../scripts/backup_installers.py" "$1"
}
