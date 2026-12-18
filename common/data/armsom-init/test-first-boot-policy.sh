#!/bin/bash
# No host mounts, package operations or reboot commands. All files are fixtures.
set -euo pipefail
here=$(dirname "$(realpath "$0")")
. "$here/first-boot-common.sh"
. "$here/first-boot-match.sh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

reject()
{
    if "$@" >/dev/null 2>&1; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
}

(
    cd "$tmp"
    mkdir state pair
    [[ $(first_boot_next_action A state) == continue ]]
    echo A > state/first-boot-in-place
    [[ $(first_boot_next_action A state) == finalize ]]
    [[ $(first_boot_next_action B state) == finalize ]]
    echo A > state/first-boot-reboot
    [[ $(first_boot_next_action A state) == reboot ]]
    [[ $(first_boot_next_action B state) == confirm ]]
    : > state/first-boot-reboot
    reject first_boot_next_action B state

    echo image > pair/linux-image-1.deb
    reject first_boot_pair_digest pair
    echo headers > pair/linux-headers-1.deb
    first_boot_pair_digest pair > before
    echo changed > pair/linux-image-1.deb
    first_boot_pair_digest pair > after
    reject cmp -s before after
    cp pair/linux-image-{1,2}.deb
    reject first_boot_pair_digest pair

    release=6.1.118-rk3588
    uts='#333 SMP sample'
    BOARD_DTB=rk3588s-armsom-sige7s.dtb
    BOARD_UENV=uEnvarmsom-sige7s.txt
    modules=lib/modules/$release
    headers=usr/src/linux-headers-$release
    info=var/lib/dpkg/info
    map=usr/lib/linux-image-$release/System.map
    menu=boot/uEnv/$BOARD_UENV
    mkdir -p "$modules" "$headers"/include/{generated,config} "$info" "${map%/*}" boot/{dtb,uEnv}
    printf 'Linux version %s (arm64) %s\0' "$release" "$uts" > "boot/Image-$release"
    first_boot_running_matches "$release" "$uts" "boot/Image-$release"
    reject first_boot_running_matches "$release" '#333 SMP other' "boot/Image-$release"
    reject first_boot_running_matches "$release" '#332 SMP sample' "boot/Image-$release"
    reject first_boot_running_matches "$release" "$uts" before
    echo dtb > "boot/dtb/$BOARD_DTB"
    cp "boot/dtb/$BOARD_DTB" boot/rk-kernel.dtb
    echo "uname_r=$release" > "$menu"
    echo '#dtoverlay=/disabled.dtbo' >> "$menu"
    ln -s "$BOARD_UENV" boot/uEnv/uEnv.txt
    echo "$release" > "$headers/include/config/kernel.release"
    ln -s "/$headers" "$modules/build"
    ln -s "/$map" "boot/System.map-$release"
    for f in boot/boot.{cmd,scr} "$modules"/{driver.ko,modules.dep,modules.dep.bin} \
        "$headers"/{Makefile,.config,include/generated/utsrelease.h} "$map"; do
        printf 'content\n' > "$f"
    done
    md5sum "boot/Image-$release" boot/boot.{cmd,scr} "boot/dtb/$BOARD_DTB" "$menu" \
        "$modules/driver.ko" "$map" > "$info/linux-image-$release.md5sums"
    md5sum "$headers"/{Makefile,.config,include/generated/utsrelease.h,include/config/kernel.release} \
        > "$info/linux-headers-$release.md5sums"

    first_boot_payload_matches "$release" .
    cmdline='root=/dev/mmcblk0p3 boot_part=2 console=tty1'
    first_boot_selectors_match "$release" "$cmdline" .
    reject first_boot_selectors_match "$release" 'console=tty1' .
    echo wrong > boot/rk-kernel.dtb
    reject first_boot_selectors_match "$release" "$cmdline" .
    ln -sf "dtb/$BOARD_DTB" boot/rk-kernel.dtb
    first_boot_selectors_match "$release" "$cmdline" .
    touch boot/Image
    reject first_boot_selectors_match "$release" "$cmdline" .
    rm boot/Image
    echo 'dtoverlay=/custom.dtbo' >> "$menu"
    first_boot_payload_matches "$release" .
    reject first_boot_selectors_match "$release" "$cmdline" .
    md5sum "$menu" > "$info/linux-image-$release.md5sums.test"
    sed -i '\| boot/uEnv/|d' "$info/linux-image-$release.md5sums"
    cat "$info/linux-image-$release.md5sums.test" >> "$info/linux-image-$release.md5sums"
    reject first_boot_selectors_match "$release" "$cmdline" .
    echo changed > "$modules/driver.ko"
    reject first_boot_payload_matches "$release" .
    echo content > "$modules/driver.ko"
    first_boot_payload_matches "$release" .
    echo changed > "$headers/.config"
    reject first_boot_payload_matches "$release" .
)
echo 'PASS: first-boot evidence, stale packages, boot selectors and restart decisions'
