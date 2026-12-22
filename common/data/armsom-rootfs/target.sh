#!/bin/bash
# Sourced by /packages/rootfs-chroot.sh inside a private image filesystem.
if [[ $0 != /packages/rootfs-chroot.sh || ! -d /packages/install_packages ||
      $# -lt 7 || ! $1 =~ ^[0-9]+$ ]]; then
    echo "Wrong rootfs chroot invocation" >&2
    exit 1
fi

SOC=$2
ARCH=$3
TARGET=$4
VERSION=$5
ISP=$6
MIRROR=$7
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
printf 'Setting up %s/%s/%s (%s) with %s, mirror %s\n' "$SOC" "$ARCH" "$TARGET" "$VERSION" "$ISP" "${MIRROR:-default}"

install_packages() {
    apt-get install -fy --allow-downgrades "$@"
}

fix_rootfs_owners() {
    local owner=$1 home user
    if [[ $owner != 0 ]]; then
        # Do not change files in /proc, /sys or the bind-mounted /dev.
        find / -xdev -uid "$owner" -exec chown -h 0:0 -- {} +
    fi
    for home in /home/*; do
        [[ -d $home && ! -L $home ]] || continue
        user=${home##*/}
        if id "$user" >/dev/null 2>&1; then
            chown -hR -- "$user:$user" "$home"
        fi
    done
}

# The build uses the root filesystem for /boot. Limit the preinst exception
# to this chroot installation, never to the persistent build-host flag alone.
install_kernel_packages() (
    local pair=(/var/lib/armsom/kernel-packages/*.deb)
    [[ -f ${pair[0]} ]] || return 0
    [[ ${#pair[@]} == 2 && -f /boot/build-host ]] || {
        echo 'Expected a staged kernel package pair and build-host flag' >&2
        exit 1
    }
    mkdir -p /run
    trap 'rm -f -- /run/armsom-image-build' EXIT
    printf '%s\n' chroot > /run/armsom-image-build
    install_packages "${pair[@]}"
    verify_debs "${pair[@]}"
    # Keep proof of what chroot actually installed. The writable DEB cache
    # may be replaced at first boot by a newer, independently built kernel.
    . /usr/lib/armsom/first-boot-match.sh
    first_boot_pair_digest /var/lib/armsom/kernel-packages > /usr/share/armsom/kernel-pair.sha256
)

verify_debs() {
    local deb name expected installed
    for deb; do
        name=$(dpkg-deb -f "$deb" Package)
        expected=$(dpkg-deb -f "$deb" Version)
        installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$name")
        if [[ $installed != "installed $expected" ]]; then
            echo "Expected $name $expected, got $installed" >&2
            return 1
        fi
    done
}

# The same architecture-independent package is used on desktop and server.
install_overlay_tool() {
    local deb=/packages/armsom-overlay.deb digest file
    apt-get install -y --no-remove --reinstall "$deb" || return 1
    verify_debs "$deb" || return 1
    # A base image may already have a different build of this version.
    [[ -x /usr/sbin/armsom-overlay && -s /usr/lib/armsom-overlay/overlay.py ]] || return 1
    # Ubuntu minimal images can omit /usr/share/doc. Compare the runtime files.
    for file in usr/sbin/armsom-overlay usr/lib/armsom-overlay/overlay.py; do
        dpkg-deb --fsys-tarfile "$deb" | tar -xOf - "./$file" | cmp - "/$file" || return 1
    done
    digest=$(sha256sum -- "$deb") || return 1
    mkdir -p /var/lib/armsom || return 1
    printf '%s\n' "${digest%% *}" > /var/lib/armsom/overlay-package.sha256
}

configure_power_key() {
    # Some base images use the distribution's own triggerhappy service.
    if [[ -f /etc/Powermanager/triggerhappy.service ]]; then
        cp /etc/Powermanager/triggerhappy.service /lib/systemd/system/triggerhappy.service
    fi
    sed -i 's/#HandlePowerKey=.*/HandlePowerKey=ignore/' /etc/systemd/logind.conf
}

configure_network_services() {
    systemctl mask systemd-networkd-wait-online.service
    systemctl mask NetworkManager-wait-online.service
    if [[ -f /lib/systemd/system/hostapd.service || -f /etc/systemd/system/hostapd.service ||
          -f /etc/init.d/hostapd ]]; then
        systemctl disable hostapd
    fi
    systemctl enable wifibt-init
    rm -f /lib/systemd/system/wpa_supplicant@.service
}

# Match the original hold policy but ignore apt's "Listing..." heading.
hold_upgradable_packages() {
    apt list --upgradable | awk -F/ 'NF > 1 { print $1 }' | xargs -r apt-mark hold
}

trim_dri_drivers() {
    local libdir driver
    for libdir in /usr/lib/arm-linux-gnueabihf /usr/lib/aarch64-linux-gnu; do
        [[ -d $libdir/dri ]] || continue
        if [[ -f /usr/bin/X ]]; then
            sed -i "1aexport LD_PRELOAD=$libdir/libdrm-cursor.so.1" /usr/bin/X
        fi
        # Keep software renderers and the Rockchip driver in place. Server
        # images may have only a subset. Never move unrelated files from /.
        for driver in "$libdir"/dri/*.so; do
            case "${driver##*/}" in
                kms_swrast_dri.so|swrast_dri.so|rockchip_dri.so) continue ;;
            esac
            rm -f -- "$driver"
        done
        if [[ $libdir == /usr/lib/aarch64-linux-gnu ]]; then
            rm -f /etc/profile.d/qt.sh
        fi
    done
}

finish_rootfs() {
    local partial boot_dir=/boot
    # Do not turn metadata warnings from old vendor packages into install failures.
    partial=$(dpkg-query -W -f='${binary:Package} ${db:Status-Status}\n' |
        awk '$2 ~ /^(unpacked|half-installed|half-configured|triggers-awaited|triggers-pending)$/')
    if [[ -n $partial ]]; then
        printf 'Incomplete package installation:\n%s\n' "$partial" >&2
        return 1
    fi
    # The two distributions ship different model directories. Unpack their
    # own archive, only for platforms which used to do this on the board.
    case "$SOC/$ARCH" in
        rk3562/arm64|rk3566/arm64|rk3568/arm64|rk3576/arm64|rk3588/arm64|rk3588s/arm64)
            tar --no-same-owner -xf /rknpu2.tar -C /
            [[ -s /usr/lib/librknnrt.so && -x /usr/bin/rknn_server ]] || {
                echo "Incomplete NPU runtime in rootfs" >&2
                return 1
            }
            rm -f -- /rknpu2.tar
            ;;
    esac
    # Generate a distinct machine ID on first boot.
    truncate -s 0 /etc/machine-id
    if [[ -f /var/lib/dbus/machine-id && ! -L /var/lib/dbus/machine-id ]]; then
        truncate -s 0 /var/lib/dbus/machine-id
    fi
    [[ -d $boot_dir && ! -L $boot_dir ]] || { echo 'Invalid chroot boot directory' >&2; return 1; }
    rm -rf -- /var/lib/apt/lists/* /var/cache/ /packages/ "${boot_dir:?}"/*
}

configure_server_console() {
    local chvt_path
    [[ $TARGET == server ]] || return 0
    install_packages kbd
    systemctl set-default multi-user.target
    systemctl mask bootanim.service
    systemctl unmask getty@tty1.service
    systemctl enable getty@tty1.service
    chvt_path=$(command -v chvt)
    mkdir -p /etc/systemd/system/getty@tty1.service.d
    printf '%s\n' '[Service]' 'TTYVTDisallocate=yes' \
        "ExecStartPre=-${chvt_path} 1" \
        > /etc/systemd/system/getty@tty1.service.d/armsom-server-console.conf
}

configure_time() {
    # Use the distro time client on both new and cached base rootfs tarballs.
    install_packages --purge systemd-timesyncd
    systemctl unmask systemd-timesyncd.service
    systemctl enable systemd-timesyncd.service
    mkdir -p /usr/lib/systemd/timesyncd.conf.d
    printf '%s\n' '[Time]' 'NTP=ntp.aliyun.com time.cloudflare.com ntp.ubuntu.com' \
        > /usr/lib/systemd/timesyncd.conf.d/20-armsom.conf
    ln -snf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
    printf '%s\n' Asia/Shanghai > /etc/timezone
}

update_packages() {
    # Avoid long APT stalls; retain normal signature, TLS and date checks.
    printf '%s\n' 'Acquire::http::Timeout "15";' 'Acquire::https::Timeout "15";' \
        'Acquire::Retries "1";' > /etc/apt/apt.conf.d/80armsom-network
    apt-get -o APT::Update::Error-Mode=any update
    apt-get upgrade -y
}
