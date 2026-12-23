#!/bin/bash -eE
# Called from the distro's /etc/init.d/rockchip.sh. Keep distro defaults
# separate from the shared kernel transaction and reboot coordinator.
case "${1:-}" in
    debian|ubuntu) distro=$1 ;;
    *) echo "Missing first-boot distribution" >&2; exit 1 ;;
esac

# Legacy GPU/ISP packages do not participate in the kernel/headers transaction.
install_legacy_driver()
{
    [ "$#" -eq 1 ] && [ -f "$1" ] || {
        first_boot_error "Expected one local driver package, found: $*"
        return 1
    }
    DEBIAN_FRONTEND=noninteractive SYSTEMD_OFFLINE=1 dpkg --force-confold --install "$1"
}

install_platform_packages()
{
    local mali='' arch=/usr/lib/arm-linux-gnueabihf
    case "$BOARD_SOC" in
        rk3562|rk3566|rk3568|rk3576|rk3588|rk3588s)
            if [ -d /usr/lib/aarch64-linux-gnu ]; then
                if [ -f /rknpu2.tar ]; then
                    # Support a rootfs staged by the older builder.
                    tar --no-same-owner -xf /rknpu2.tar -C /
                fi
                [[ -s /usr/lib/librknnrt.so && -x /usr/bin/rknn_server ]] || {
                    first_boot_error "Missing NPU runtime"
                    return 1
                }
            fi
            return 0
            ;;
        rk3288)
            mali=midgard-t76x-r18p0-r0p0
            if grep -qs r1p0 /sys/devices/platform/*gpu/gpuinfo; then
                mali=midgard-t76x-r18p0-r1p0
            fi
            ;;
        rk3399|rk3399pro) mali=midgard-t86x-r18p0; arch=/usr/lib/aarch64-linux-gnu ;;
        rk3328|rk3528) mali=utgard-450 ;;
        rk3326|px30) mali=bifrost-g31-g24p0; arch=/usr/lib/aarch64-linux-gnu ;;
        rk3128|rk3036) mali=utgard-400 ;;
        *) return 0 ;;
    esac

    if [ "$distro" = ubuntu ]; then
        if [ -f /etc/X11/xorg.conf.d/20-modesetting.conf ]; then
            sed -i 's/always/none/g' /etc/X11/xorg.conf.d/20-modesetting.conf
        fi
        return 0
    fi

    # All Debian RK3528 images install the same driver at rootfs build time.
    if [ "$mali" = utgard-450 ]; then
        if dpkg-query -W -f='${Status}\n' libmali-utgard-450-r7p0-x11-gbm 2>/dev/null |
            grep -Eq '^(install|hold) ok installed$'; then
            return 0
        fi
    elif [ -d "$arch" ]; then
        install_legacy_driver /camera_engine_rkisp*.deb
    fi
    install_legacy_driver /libmali-*"$mali"*-x11*.deb
}

# Preserve the small-memory Ubuntu default without disabling other swap
# devices or truncating an existing file on an interrupted first boot.
setup_ubuntu_swap()
{
    local size active tmp
    size=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
    [[ "$size" =~ ^[0-9]+$ ]] || return 1
    ((size < 1500)) || return 0
    active=$(swapon --noheadings --raw --show=NAME)
    if ! grep -Fxq /var/swapfile <<< "$active"; then
        [ ! -L /var/swapfile ] || return 1
        if [ ! -e /var/swapfile ]; then
            tmp=$(mktemp /var/.armsom-swap.XXXXXX)
            if ! dd if=/dev/zero of="$tmp" bs=1M count=1024 || ! mkswap "$tmp"; then
                rm -f -- "$tmp"
                return 1
            fi
            mv -T -- "$tmp" /var/swapfile
        fi
        swapon /var/swapfile
    fi
    if ! awk '$1 == "/var/swapfile" {found=1} END {exit !found}' /etc/fstab; then
        first_boot_fstab_add '/var/swapfile swap swap defaults 0 0'
    fi
}

platform_setup()
{
    if [ "$BOARD_SOC" = rk3399pro ]; then
        /usr/bin/npu-image.sh
        sleep 1
        /usr/bin/npu_transfer_proxy &
    fi
    # boot_init.sh waits for udev before mounting and returns synchronously.
    first_boot_timed boot-setup /etc/init.d/boot_init.sh

    if [ ! -e /usr/local/first_boot_flag ]; then
        echo "It's the first time booting. The rootfs will be configured."
        if [ "$distro" = ubuntu ]; then
            first_boot_timed swap setup_ubuntu_swap
        fi
        first_boot_timed platform-packages install_platform_packages
        if [ -e /usr/bin/gst-launch-1.0 ]; then
            setcap CAP_SYS_ADMIN+ep /usr/bin/gst-launch-1.0
        fi
    fi

    if [ -e /usr/sbin/pm-suspend ] && [ -e /etc/Powermanager ]; then
        if [ "$BOARD_SOC" = rk3399pro ]; then
            mv /etc/Powermanager/01npu /usr/lib/pm-utils/sleep.d/
            mv /etc/Powermanager/02npu /lib/systemd/system-sleep/
            service input-event-daemon restart
        fi
        rm -rf /etc/Powermanager
    fi

    # Chromium expects these V4L2 endpoints and library paths.
    echo dec > /dev/video-dec0
    echo enc > /dev/video-enc0
    chmod 660 /dev/video-*
    chown root:video /dev/video-*
    ln -rsf /usr/lib/*/libv4l2.so /usr/lib/
    if [ -d /usr/lib/aarch64-linux-gnu ]; then
        ln -Tsf lib /usr/lib64
    fi
}

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
mkdir -p /run/lock /var/log /var/lib/armsom
exec 9>/run/lock/armsom-first-boot.lock
flock -w 120 9 || { echo "Another initialization is still running" >&2; exit 1; }
exec > >(exec 9>&-; tee -a /var/log/armsom-first-boot.log) 2>&1
first_boot_failed()
{
    local rc=$1 line=$2
    trap - ERR
    first_boot_recover_kernel || echo "[first-boot] Recovery deferred; journal retained" >&2
    echo "[first-boot] FAILED at line $line (exit $rc); source packages retained" >&2
    exit "$rc"
}
. /usr/lib/armsom/first-boot-common.sh
first_boot_board_info
trap 'first_boot_failed "$?" "$LINENO"' ERR
planned_reboot=0
trap 'if [ "$planned_reboot" = 1 ]; then exit 0; fi; echo "Initialization interrupted; recovery journal retained" >&2; exit 1' TERM INT HUP

echo "[first-boot] Starting initialization for boot $(cat /proc/sys/kernel/random/boot_id)"
userspace_needed=0
[ -e /usr/local/first_boot_flag ] || userspace_needed=1
first_boot_timed platform-setup platform_setup 9>&-

[ -e /boot/boot_init ] || {
    echo "[first-boot] Boot stage incomplete; refusing userspace completion" >&2
    exit 1
}
if [ "$userspace_needed" = 1 ]; then
    # extboot records its decision during boot setup. User-space work alone
    # does not invalidate the running kernel. Preserve legacy layout policy.
    if [[ $BOARD_LAYOUT != extboot && ! -e /var/lib/armsom/first-boot-reboot ]]; then
        first_boot_request_reboot
    fi
    first_boot_mark /usr/local/first_boot_flag
fi

boot_id=$(cat /proc/sys/kernel/random/boot_id)
action=$(first_boot_next_action "$boot_id")
echo "[first-boot] Startup action: $action"
case "$action" in
    confirm|finalize)
        # No cleanup before both boot and userspace have succeeded. The
        # in-place path already verified the installed and running kernel.
        if [[ $action == confirm && -f /var/lib/armsom/first-boot-kernel-release ]]; then
            first_boot_verify_kernel || {
                first_boot_error "Expected initialized kernel is not running; keeping recovery files"
                exit 1
            }
        fi
        # A boot-only update can commit a backup without scheduling a reboot.
        first_boot_clean_committed || first_boot_error "Could not clean committed backups"
        cache=/var/lib/armsom/kernel-packages
        [[ ! -L $cache && ! -e /var/lib/armsom/kernel-install-backup ]] || exit 1
        shopt -s nullglob
        packages=("$cache"/linux-image-*.deb "$cache"/linux-headers-*.deb)
        if (( ${#packages[@]} )); then
            rm -f -- "${packages[@]}"
        fi
        rm -f -- /var/lib/armsom/first-boot-in-place /var/lib/armsom/first-boot-reboot
        sync -f /var/lib/armsom
        ;;
    reboot)
        [ -e /boot/boot_init ] && [ -e /usr/local/first_boot_flag ] || {
            echo "[first-boot] Initialization markers incomplete; refusing reboot" >&2
            exit 1
        }
        sync
        echo "[first-boot] Initialization complete; one planned reboot is required before desktop startup"
        planned_reboot=1
        systemctl --no-block reboot || { planned_reboot=0; exit 1; }
        # Keep the display manager from racing the shutdown transaction.
        sleep infinity
        exit 0
        ;;
    continue) ;;
    *) first_boot_error "Unknown boot action"; exit 1 ;;
esac
echo "[first-boot] Initialization complete; continuing normal boot"
