#!/bin/bash -eE

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Boot partition initialization. Reboot is owned by rockchip.sh.
. /usr/lib/armsom/first-boot-common.sh
. /usr/lib/armsom/first-boot-match.sh
boot_init_failed()
{
    first_boot_error "Boot initialization failed at line $2 (exit $1)"
    exit "$1"
}
trap 'boot_init_failed "$?" "$LINENO"' ERR
for tool in awk findmnt lsblk mountpoint udevadm fsck mount readlink wc stat dpkg dpkg-deb tar cmp flock sha256sum; do
    command -v "$tool" >/dev/null || { echo "Required boot initialization tool missing: $tool" >&2; exit 1; }
done
mkdir -p /run/lock
exec 8>/run/lock/armsom-boot-init.lock
flock -n 8 || { echo "Boot initialization is already running" >&2; exit 1; }
# Read by first_boot_recover_kernel in the sourced helper.
# shellcheck disable=SC2034
FIRST_BOOT_INIT_LOCK_HELD=1

# Validate /boot on every boot, including systems already initialized.
# Boot mount helpers are in first-boot-common.sh.
first_boot_board_info
first_boot_timed boot-mount first_boot_mount_boot
first_boot_timed boot-recovery first_boot_recover_kernel
[ -e /boot/boot_init ] && exit 0

# Scope partition detection to the active boot disk; a USB/SD userdata
# label must not change how this system initializes its kernel.
boot_source=$(readlink -f "$(findmnt -nro SOURCE -M /boot)")
boot_disk=$(lsblk -ndo PKNAME "$boot_source")
[ -n "$boot_disk" ] || { echo "Cannot identify the mounted boot partition disk" >&2; exit 1; }
# ArmSoM profiles declare extboot explicitly. Probe partition labels only on
# the legacy layout and never turn an lsblk error into an install decision.
layout=$BOARD_LAYOUT
if [ "$layout" = auto ]; then
    labels=$(lsblk -nrpo PARTLABEL "/dev/$boot_disk")
    if grep -Fxq userdata <<< "$labels"; then
        layout=userdata
    else
        layout=extboot
    fi
fi
if [ "$layout" = extboot ]; then
    [ -n "$BOARD_DTB" ] && [ -n "$BOARD_UENV" ] || {
        first_boot_error "No board descriptor for extboot; boot links unchanged"
        exit 1
    }
    printf '[boot-init] %s %s %s\n' "$BOARD_SOC" "$BOARD_DTB" "$BOARD_UENV"
    # Check all inputs before installing packages or replacing working links.
    [ -f "/boot/dtb/$BOARD_DTB" ] && [ -f "/boot/uEnv/$BOARD_UENV" ] || {
        echo "Missing board DTB/uEnv; boot links unchanged" >&2; exit 1;
    }
    first_boot_timed cache-packages first_boot_cache_debs
    shopt -s nullglob
    packages=(/var/lib/armsom/kernel-packages/linux-image-*.deb /var/lib/armsom/kernel-packages/linux-headers-*.deb)
    [ "${#packages[@]}" -gt 0 ] || { echo "Missing local kernel packages" >&2; exit 1; }
    reboot_reason='unverified boot state'
    first_boot_timed kernel-setup first_boot_prepare_debs "${packages[@]}"
    [ -f "/boot/dtb/$BOARD_DTB" ] && [ -f "/boot/uEnv/$BOARD_UENV" ] || {
        echo "Installed kernel lacks board DTB/uEnv; initialization incomplete" >&2
        exit 1
    }
    first_boot_link "dtb/$BOARD_DTB" /boot/rk-kernel.dtb
    first_boot_link "$BOARD_UENV" /boot/uEnv/uEnv.txt
    # Preserve both shared and board-specific logos. Only fill a missing one.
    if [ -f /boot/logo_kernel.bmp ] && [ ! -e /boot/logo.bmp ]; then
        cp -f /boot/logo_kernel.bmp /boot/logo.bmp
    fi
    if [[ -n $reboot_reason ]]; then
        printf '[first-boot] Reboot required: %s\n' "$reboot_reason"
        first_boot_request_reboot
    else
        # Persist this decision before boot_init so cleanup can resume after
        # an interruption in the userspace stage without forcing a reboot.
        first_boot_mark /var/lib/armsom/first-boot-in-place
        echo '[first-boot] Running kernel and boot selection verified; no reboot required'
    fi
else
    for label in oem userdata; do
        target="/$label"
        partition=$(lsblk -nrpo NAME,PARTLABEL "/dev/$boot_disk" | awk -v l="$label" '$2 == l { print $1; exit }')
        [ -n "$partition" ] || continue
        uuid=$(lsblk -ndo UUID "$partition")
        [ -n "$uuid" ] || { echo "Missing filesystem UUID for $partition" >&2; exit 1; }
        if ! awk -v t="$target" '$1 !~ /^#/ && $2 == t { found=1 } END { exit !found }' /etc/fstab; then
            first_boot_fstab_add "UUID=$uuid $target ext4 defaults 0 2"
        fi
    done
fi
first_boot_mark /boot/boot_init
first_boot_commit_kernel
