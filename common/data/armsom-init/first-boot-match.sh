#!/bin/bash
# Shared by the image builder, the rootfs chroot and first boot. This file
# defines functions only. No writable cache can vouch for its own contents.

first_boot_pair_digest()
(
    local -a images headers
    cd -- "$1" || return 1
    shopt -s nullglob
    images=(linux-image-*.deb)
    headers=(linux-headers-*.deb)
    [[ ${#images[@]} == 1 && ${#headers[@]} == 1 &&
       -f ${images[0]} && ! -L ${images[0]} && -s ${images[0]} &&
       -f ${headers[0]} && ! -L ${headers[0]} && -s ${headers[0]} ]] || return 1
    sha256sum -- "${images[0]}" "${headers[0]}"
)

# Check data installed from the image package. depmod may regenerate indices;
# verify actual modules and immutable inputs instead. Menus are conffiles and
# are checked separately when deciding whether this boot can stay running.
first_boot_payload_matches()
(
    local release=$1 root=${2:-/} info modules headers
    set -o pipefail
    cd -- "$root" || return 1
    info=var/lib/dpkg/info
    modules=lib/modules/$release
    headers=usr/src/linux-headers-$release
    [[ -s $modules/modules.dep && -s $modules/modules.dep.bin &&
       -s $headers/Makefile && -s $headers/.config &&
       -s $headers/include/generated/utsrelease.h &&
       -s $headers/include/config/kernel.release &&
       -s usr/lib/linux-image-$release/System.map &&
       -s boot/Image-$release && -s boot/boot.cmd && -s boot/boot.scr &&
       -s boot/dtb/$BOARD_DTB ]] || return 1
    [[ $(< "$headers/include/config/kernel.release") == "$release" &&
       $(readlink -- "$modules/build") == "/$headers" &&
       $(readlink -- "boot/System.map-$release") == "/usr/lib/linux-image-$release/System.map" ]] || return 1

    # The control checksums are produced by builddeb. Never use filenames
    # from the removable boot partition to select host files for validation.
    awk -v rel="$release" -v dtb="$BOARD_DTB" '
        $2 ~ /^boot\/uEnv\// || $2 ~ /^usr\/share\/doc\// {next}
        $2 ~ /^lib\/modules\/[^/]+\/modules\./ &&
            $2 !~ /\/modules\.(order|builtin|builtin.modinfo)$/ {next}
        $2 == "boot/Image-" rel {image=1}
        $2 == "boot/dtb/" dtb {board=1}
        $2 == "boot/boot.scr" {script=1}
        $2 == "usr/lib/linux-image-" rel "/System.map" {map=1}
        $2 ~ /\.ko(\.(xz|gz|zst))?$/ {mod=1}
        {print}
        END {if (!(image && board && script && mod && map)) exit 1}
    ' "$info/linux-image-$release.md5sums" | md5sum --strict --quiet -c - || return 1
    awk -v base="$headers/" '
        index($2,base) == 1 {print}
        $2 == base "include/config/kernel.release" {id=1}
        $2 == base "Makefile" {make=1}
        END {if (!(id && make)) exit 1}
    ' "$info/linux-headers-$release.md5sums" | md5sum --strict --quiet -c -
)

# Missing or uncertain evidence must not opt a board into the no-reboot path.
# A complete UTS version (including its build timestamp) is required, even
# when different SDK builds reuse the release and build number.
first_boot_running_matches()
{
    local release=$1 version=$2 image=$3 lines line
    [[ $version =~ ^#[0-9]+[[:space:]].+ && -s $image ]] || return 1
    lines=$(LC_ALL=C grep -ao 'Linux version [[:print:]]*' "$image") || return 1
    while IFS= read -r line; do
        [[ $line == "Linux version $release "*" $version" ]] && return 0
    done <<< "$lines"
    return 1
}

# Check the boot files before dpkg can replace them. The old rootfs may
# still have the previous package's menu checksum at this point.
first_boot_boot_paths_match()
(
    local release=$1 menu alt
    for alt in boot/Image boot/initrd "boot/initrd-$release"; do
        [[ ! -e $alt && ! -L $alt ]] || return 1
    done
    menu=boot/uEnv/$BOARD_UENV
    [[ -s $menu && ! -L $menu && -s boot/dtb/$BOARD_DTB &&
       ! -L boot/dtb/$BOARD_DTB && -s boot/rk-kernel.dtb &&
       $(readlink -- boot/uEnv/uEnv.txt) == "$BOARD_UENV" ]] || return 1
    # A regular copy and a link to the same DTB have identical boot effects.
    cmp -s -- boot/rk-kernel.dtb "boot/dtb/$BOARD_DTB" || return 1
    grep -Fxq "uname_r=$release" "$menu" || return 1
    # The current dtfile command does not report individual overlay failures.
    # Preserve the conservative path for custom or active overlay selections.
    awk '/^[[:space:]]*(dtoverlay|dtparam|initrd_file|initrd_required)[^=]*=/ {exit 1}' "$menu"
)

first_boot_selectors_match()
(
    local release=$1 cmdline=$2 root=${3:-/} menu=boot/uEnv/$BOARD_UENV
    set -o pipefail
    cd -- "$root" || return 1
    # boot_part is added by boot.cmd, not the extlinux fallback. Mount and
    # board identity have already been validated by boot_init.sh.
    [[ " $cmdline " =~ [[:space:]]boot_part=[1-9][0-9]{0,2}[[:space:]] ]] || return 1
    first_boot_boot_paths_match "$release" || return 1
    awk -v menu="$menu" '$2 == menu {print; n++} END {if (n != 1) exit 1}' \
        "var/lib/dpkg/info/linux-image-$release.md5sums" |
        md5sum --strict --quiet -c -
)

# A boot-only flash can start the new kernel with the previous rootfs's
# modules. Compare actual files across installation, including additions
# and removals. Ignore headers, build links and package revision numbers.
first_boot_runtime_digest()
(
    local release=$1 root=${2:-/} modules=lib/modules/$1
    set -o pipefail
    cd -- "$root" || return 1
    first_boot_boot_paths_match "$release" || return 1
    [[ -d $modules && ! -L $modules && -s $modules/modules.dep ]] || return 1
    {
        sha256sum -- "boot/Image-$release" boot/boot.scr boot/rk-kernel.dtb \
            "boot/uEnv/$BOARD_UENV" || exit 1
        find "$modules" -type f -print0 |
            LC_ALL=C sort -z | xargs -0 -r sha256sum --
    } | sha256sum
)

first_boot_active_matches()
{
    local release=$1 running cmdline
    [[ $(uname -r) == "$release" ]] || return 1
    running=$(uname -v) || return 1
    cmdline=$(cat /proc/cmdline) || return 1
    first_boot_running_matches "$release" "$running" "/boot/Image-$release" || return 1
    first_boot_selectors_match "$release" "$cmdline"
}
