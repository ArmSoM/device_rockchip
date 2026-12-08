#!/bin/bash
# Validate the packaged audio configuration without changing the rootfs image.
set -euo pipefail

src=$(cd "$(dirname "$0")" && pwd)
master=$(realpath "$1")
image=$(realpath "$2")
assets=/usr/share/alsa/ucm2/ArmSoM

installed=$(debugfs -R "cat $assets/build.sha256" "$image" 2>/dev/null)
[[ $installed =~ ^[0-9a-f]{64}$ ]] || exit 1
expected=$(bash "$src/install.sh" --signature "$master")
[[ $installed != "$expected" ]] || exit 0

# The recorded signature is a digest of the original bytes. Recreate it from
# the installed files after checking that every difference is CRLF versus LF.
declare -A destinations=(
    [boards.list]="$assets/boards.list"
    [profiles/main.conf]="$assets/main.conf"
    [profiles/HiFi.conf]="$assets/HiFi.conf"
    [runtime/05-armsom-default.conf]=/etc/alsa/conf.d/05-armsom-default.conf
    [runtime/85-armsom-audio.rules]=/lib/udev/rules.d/85-armsom-audio.rules
    [runtime/default-pcm.conf]=/usr/lib/armsom-audio/default-pcm.conf
    [runtime/es8316-audio-setup.service]=/etc/systemd/system/es8316-audio-setup.service
    [runtime/es8316-setup]=/usr/local/bin/es8316-setup.sh
    [runtime/update-default]=/usr/lib/armsom-audio/update-default
)

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
snapshot=$scratch/asset
(
    cd "$src"
    find install.sh boards.list profiles runtime -type f ! -name 'test-*.sh' -print0 | LC_ALL=C sort -z
) > "$scratch/inputs"

record_digest() {
    local path=$1 name=$2 digest
    digest=$(sha256sum < "$path") || return 1
    printf '%s  %s\n' "${digest%% *}" "$name"
}

normalized_digest() {
    # NUL-delimited input preserves both an unterminated line and a lone CR.
    sed -z 's/\r\n/\n/g' "$1" | sha256sum
}

check_installed() {
    local source=$1 dest=$2 name=$3 source_digest snapshot_digest

    rm -f -- "$snapshot" || return 1
    debugfs -R "dump $dest \"$snapshot\"" "$image" 2>/dev/null || return 1
    [[ -f $snapshot ]] || return 1
    case "$name" in
        runtime/es8316-setup|runtime/update-default)
            cmp -s "$source" "$snapshot" || return 1
            ;;
        *)
            source_digest=$(normalized_digest "$source") || return 1
            snapshot_digest=$(normalized_digest "$snapshot") || return 1
            [[ $source_digest == "$snapshot_digest" ]] || return 1
            ;;
    esac
    record_digest "$snapshot" "$name"
}

reconstructed_signature() {
    local name dest
    while IFS= read -r -d '' name; do
        if [[ $name == install.sh ]]; then
            record_digest "$src/$name" "$name" || return 1
            continue
        fi
        dest=${destinations[$name]:-}
        [[ -n $dest ]] || return 1
        check_installed "$src/$name" "$dest" "$name" || return 1
    done < "$scratch/inputs"
    check_installed "$master" /usr/share/alsa/ucm2/ucm.conf -
}

reconstructed=$(reconstructed_signature | sha256sum)
[[ ${reconstructed%% *} == "$installed" ]]
