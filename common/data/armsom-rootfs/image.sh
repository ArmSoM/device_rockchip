#!/bin/bash
# Build in the destination directory and publish only a complete filesystem.
set -e -o pipefail
TARGET_ROOTFS_DIR=./binary
source "$(dirname -- "$0")/host.sh"

image=${RK_ROOTFS_IMAGE:-$1-$SOC-$TARGET-rootfs.img}
rootfs_check_staging
[[ -d $TARGET_ROOTFS_DIR/etc ]] || { echo 'No staging rootfs' >&2; exit 1; }
output=$(realpath -m -- "$image")
staging=$(realpath -e -- "$TARGET_ROOTFS_DIR")
case "$output" in
    "$staging"|"$staging/"*)
        echo 'Refusing to create an image inside the rootfs' >&2
        exit 1
        ;;
esac
echo 'Making rootfs!'
sudo bash "$ROOTFS_DATA/armsom-audio/install.sh" "$TARGET_ROOTFS_DIR" overlay/usr/share/alsa/ucm2/ucm.conf
sudo ./add-build-info.sh "$TARGET_ROOTFS_DIR"

# Apparent size, block alignment, journal and 10% free space.
usage=$(sudo du -x --apparent-size -sm -- "$TARGET_ROOTFS_DIR")
count=$(sudo find "$TARGET_ROOTFS_DIR" -xdev -printf . | wc -c)
size_mb=$(( (${usage%%[[:space:]]*} + count * 4 / 1024 + 64) * 110 / 100 ))

rootfs_check_staging
temp_image=$(mktemp -- "$image.tmp.XXXXXXXX")
trap 'rm -f -- "$temp_image"' EXIT
sudo mkfs.ext4 -F -d "$TARGET_ROOTFS_DIR" "$temp_image" "${size_mb}M"
chmod 0644 -- "$temp_image"
mv -fT -- "$temp_image" "$image"
echo "Rootfs Image: $image"
