#!/bin/bash
# Install the shared ArmSoM audio configuration in either SDK root filesystem.
set -euo pipefail
umask 022
src=$(cd "$(dirname "$0")" && pwd)
master=$2
signature() {
    (
        cd "$src"
        find install.sh boards.list profiles runtime -type f ! -name 'test-*.sh' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
        sha256sum < "$master"
    ) | sha256sum | cut -d' ' -f1
}
master=$(realpath "$master")
if [[ $1 == --signature ]]; then
    signature
    exit
fi

root=$(realpath "$1")
ucm="$root/usr/share/alsa/ucm2"
assets="$ucm/ArmSoM"
install -d "$assets"
install -m 0644 "$master" "$ucm/ucm.conf"
install -m 0644 "$src/boards.list" "$assets/boards.list"
install -m 0644 "$src/profiles/main.conf" "$src/profiles/HiFi.conf" "$assets/"

# Probe the built-in analog card first on known boards. Other cards and
# boards continue through this distribution's normal UCM search paths.
awk -F '|' '
    /^#/ || /^[[:space:]]*$/ { next }
{
    if (NF != 3 || $1 == "" || $2 == "" || $3 !~ /^[a-z0-9-]+$/) {
        print "Invalid audio board entry at line " NR > "/dev/stderr"
        exit 1
    }
    printf "If.board%d {\n", NR
    printf "  Condition { Type String String1 \"${sys:firmware/devicetree/base/model}\" String2 \"%s\" }\n", $1
    print  "  True.If.card {"
    printf "    Condition { Type String String1 \"${CardLongName}\" String2 \"%s\" }\n", $2
    print  "    True {"
    printf "      Define.Route \"%s\"\n", $3
    print  "      UseCasePath.armsom { Directory \"ArmSoM\" File \"main.conf\" }"
    print  "    }"
    print  "  }\n}"
}' "$assets/boards.list" > "$assets/lookup.conf"

install -D -m 0644 "$src/runtime/05-armsom-default.conf" "$root/etc/alsa/conf.d/05-armsom-default.conf"
install -D -m 0644 "$src/runtime/85-armsom-audio.rules" "$root/lib/udev/rules.d/85-armsom-audio.rules"
install -D -m 0644 "$src/runtime/default-pcm.conf" "$root/usr/lib/armsom-audio/default-pcm.conf"
install -D -m 0755 "$src/runtime/update-default" "$root/usr/lib/armsom-audio/update-default"
install -D -m 0755 "$src/runtime/es8316-setup" "$root/usr/local/bin/es8316-setup.sh"
install -D -m 0644 "$src/runtime/es8316-audio-setup.service" "$root/etc/systemd/system/es8316-audio-setup.service"
# Repackaging an existing staging tree can leave wrappers from the former layout.
for previous in sige1 sige5 sige7 sige7s cm5-io cm7s-io; do
    old="$assets/$previous"
    [[ -d $old && ! -L $old && -f $old/card.conf ]] || continue
    grep -Fxq "Include.board.File \"/ArmSoM/$previous/main.conf\"" "$old/card.conf" || continue
    rm -f -- "$old/card.conf" "$old/main.conf"
    if [[ $previous != cm5-io ]]; then rm -f -- "$old/HiFi.conf"; fi
    rmdir --ignore-fail-on-non-empty -- "$old"
done
signature > "$assets/build.sha256"
chmod 0644 "$assets/lookup.conf" "$assets/build.sha256"
