#!/bin/bash
# Sourced only by the Debian 12 and Ubuntu 22.04 host build scripts.
ROOTFS_DATA=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1

# Never traverse an old chroot mount or follow a replaced staging path.
rootfs_check_staging() {
    local root mounts target
    root=$(pwd -P)/binary || return 1
    if [[ $root == //binary || -L binary || $(realpath -m -- "$TARGET_ROOTFS_DIR") != "$root" ]]; then
        echo "Refusing unsafe rootfs path: $TARGET_ROOTFS_DIR" >&2
        return 1
    fi
    mounts=$(findmnt -rn -o TARGET) || return 1
    while IFS= read -r target; do
        target=$(printf '%b' "$target")
        if [[ $target == "$root" || $target == "$root/"* ]]; then
            echo "Unmount $target before building the rootfs" >&2
            return 1
        fi
    done <<< "$mounts"
}

# Resolve the GPU and ISP packages once, before replacing the staging directory.
rootfs_select_packages() {
    local distro=$1 mali variant=x11
    MIRROR=
    local platform prefixes policy root initrd extra found=no
    # Read the same non-executable declarations as the runtime board generator.
    while read -r platform prefixes policy root initrd mali variant ISP MIRROR extra; do
        [[ -n $platform && $platform != \#* ]] || continue
        if [[ ,$prefixes, == *",$SOC,"* ]]; then
            [[ $policy == extboot && -n $root && -n $initrd && -z $extra &&
                $mali =~ ^[a-z0-9-]+$ && $variant =~ ^[a-z0-9-]+$ &&
                $ISP =~ ^rk[a-z0-9_]+$ && $MIRROR =~ ^[a-z0-9-]+$ ]] || return 1
            [[ $MIRROR != - ]] || MIRROR=
            found=yes
            break
        fi
    done < "$ROOTFS_DATA/armsom-init/platforms.tsv" || return 1
    # Retain the older standalone rootfs targets not using ArmSoM extboot.
    if [[ $found == no ]]; then
        variant=x11
        MIRROR=
        case "$SOC" in
            rk3399|rk3399pro) mali=midgard-t86x-r18p0; ISP=rkisp ;;
            rk3328) mali=utgard-450; ISP=rkisp; MIRROR=carp-rk352x ;;
            rk3128|rk3036) mali=utgard-400; ISP=rkisp ;;
            rk3562|rk356x|rk3566|rk3568)
                mali=bifrost-g52-g13p0
                variant=x11-wayland-gbm
                MIRROR=carp-rk356x
                ISP=rkaiq_rk3568
                if [[ $SOC == rk3562 ]]; then
                    ISP=rkaiq_rk3562
                    if [[ $distro == ubuntu && ${TARGET%-full} != gnome ]]; then
                        variant=x11-gbm
                    fi
                fi
                ;;
            *) echo "No rootfs packages configured for SoC: $SOC" >&2; return 1 ;;
        esac
    fi
    local -a gpu=(packages/"$ARCH"/libmali/libmali-*"$mali"*-"$variant"*.deb)
    local -a camera=(packages/"$ARCH"/"${ISP:0:5}"/camera_engine_"$ISP"*.deb)
    if [[ ! -f ${gpu[0]} || ! -f ${camera[0]} ]]; then
        echo "Missing GPU or camera package for $SOC/$ARCH ($mali, $ISP)" >&2
        return 1
    fi
    # A leftover distro copy could also be installed by the desktop test glob.
    if compgen -G "packages/$ARCH/armsom/armsom-overlay_*.deb" >/dev/null; then
        echo "Remove the obsolete distro copy of armsom-overlay in packages/$ARCH/armsom/" >&2
        return 1
    fi
    overlay_deb=$(bash "$ROOTFS_DATA/armsom-rootfs/overlay-package.sh") || return 1
    platform_debs=("${gpu[@]}" "${camera[@]}")
}

rootfs_extract() {
    if [[ $# != 1 || ! -s $1 ]]; then
        echo "Expected one base archive for $TARGET/$ARCH, found: $*" >&2
        return 1
    fi
    rootfs_check_staging || return 1
    sudo rm -rf --one-file-system -- "$TARGET_ROOTFS_DIR" || return 1
    sudo tar -xpf "$1" || return 1
    rootfs_check_staging || return 1
    [[ -d $TARGET_ROOTFS_DIR/etc && -x $TARGET_ROOTFS_DIR/bin/bash ]] || {
        echo "Invalid base rootfs in $1" >&2
        return 1
    }
}

rootfs_stage_packages() {
    local path=$TARGET_ROOTFS_DIR/var/lib/armsom/kernel-packages
    local -a headers=(../linux-headers-*.deb)
    local image
    sudo mkdir -p "$TARGET_ROOTFS_DIR/packages"
    sudo cp -rpf packages/"$ARCH"/* "$TARGET_ROOTFS_DIR/packages/"
    sudo mkdir -p "$TARGET_ROOTFS_DIR/packages/install_packages"
    sudo cp -pf -- "${platform_debs[@]}" "$TARGET_ROOTFS_DIR/packages/install_packages/"
    sudo install -m 0644 -- "$overlay_deb" "$TARGET_ROOTFS_DIR/packages/armsom-overlay.deb" || return 1
    # Building a standalone rootfs without any kernel package is supported.
    if [[ -f ${headers[0]} ]]; then
        image=${headers[0]/linux-headers-/linux-image-}
        if [[ ${#headers[@]} != 1 || ! -f $image ]]; then
            echo 'Expected one kernel headers DEB with matching kernel image DEB' >&2
            return 1
        fi
        sudo mkdir -p -- "$path" "$TARGET_ROOTFS_DIR/boot"
        sudo touch "$TARGET_ROOTFS_DIR/boot/build-host"
        sudo cp -pf -- "${headers[0]}" "$image" "$path/"
    fi
}

# Keep target commands in the target shell. Never expand target variables on the host.
rootfs_chroot() {
    local owner rc=0
    owner=$(stat -c %u -- "$TARGET_ROOTFS_DIR") || return 1
    sudo install -m 0600 -- "$ROOTFS_DATA/armsom-rootfs/target.sh" "$TARGET_ROOTFS_DIR/packages/target.sh" || return 1
    sudo install -m 0600 -- ./rootfs-chroot.sh "$TARGET_ROOTFS_DIR/packages/rootfs-chroot.sh" || return 1
    sudo chroot "$TARGET_ROOTFS_DIR" /bin/bash /packages/rootfs-chroot.sh \
        "$owner" "$SOC" "$ARCH" "$TARGET" "$VERSION" "$ISP" "$MIRROR" "$@" || rc=$?
    if [[ $rc != 0 ]]; then
        echo "Image setup failed in $SOC/$TARGET chroot ($rc)" >&2
        return "$rc"
    fi
    # finish_rootfs removes all staging files before a successful exit.
    if [[ -e $TARGET_ROOTFS_DIR/packages ]]; then
        echo 'Incomplete rootfs setup: package staging directory still present' >&2
        return 1
    fi
}
