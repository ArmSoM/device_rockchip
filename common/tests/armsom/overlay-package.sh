#!/bin/bash
# Exercise package selection, staging and cache rejection without sudo or a chroot.
set -euo pipefail
common=$(realpath "$(dirname "$0")/../..")
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
reject() {
	if "$@" > "$tmp/error" 2>&1; then
		echo "Unexpected success: $*" >&2
		exit 1
	fi
}

# Copy just the files under test. No SDK package or image is changed here.
mkdir -p "$tmp/data" "$tmp/packages"
cp -r "$common/data/armsom-rootfs" "$tmp/data/"
cp -r "$common/packages/armsom-overlay" "$tmp/packages/"
ln -s "$common/data/armsom-init" "$tmp/data/armsom-init"
check=$tmp/data/armsom-rootfs/overlay-package.sh
release=$tmp/packages/armsom-overlay
deb=$(bash "$check")
digest=$(sha256sum "$deb")
mkdir -p "$tmp/cache/var/lib/armsom"
marker=$tmp/cache/var/lib/armsom/overlay-package.sha256
printf '%s\n' "${digest%% *}" > "$marker"
truncate -s 2M "$tmp/rootfs.img"
mkfs.ext2 -q -F -d "$tmp/cache" "$tmp/rootfs.img"
bash "$check" "$tmp/rootfs.img"
printf 'stale\n' > "$marker"
mkfs.ext2 -q -F -d "$tmp/cache" "$tmp/rootfs.img"
reject bash "$check" "$tmp/rootfs.img"

# Only the offline fixture can be the staging destination.
(
	mkdir "$tmp/distro"
	cd "$tmp/distro"
	# shellcheck source=../../data/armsom-rootfs/host.sh
	source ../data/armsom-rootfs/host.sh
	export ARCH=arm64 SOC=rk3576 TARGET=server
	overlay_deb=
	TARGET_ROOTFS_DIR=binary
	mkdir -p packages/arm64/{libmali,rkaiq,armsom}
	touch packages/arm64/libmali/libmali-bifrost-g52-g13p0-x11-wayland-gbm.deb \
		packages/arm64/rkaiq/camera_engine_rkaiq_rk3576_arm64.deb
	sudo() {
		[[ $PWD == "$tmp/distro" && $TARGET_ROOTFS_DIR == binary ]] || exit 1
		"$@"
	}
	for distro in debian ubuntu; do
		rootfs_select_packages "$distro"
		[[ $overlay_deb == "$deb" ]]
		rootfs_stage_packages
		cmp "$deb" binary/packages/armsom-overlay.deb
	done
	touch packages/arm64/armsom/armsom-overlay_old_arm64.deb
	reject rootfs_select_packages debian
)

cp "$deb" "$release/duplicate.deb"
reject bash "$check"
mv "$release/duplicate.deb" "$tmp/pristine.deb"
printf 'corrupt\n' >> "$deb"
reject bash "$check"
mv "$tmp/pristine.deb" "$deb"
cp "$release/version.conf" "$tmp/saved"
printf '%s\n' "bad=\$(touch SHOULD_NOT_RUN)" >> "$release/version.conf"
(cd "$tmp" && reject bash "$check")
[[ ! -e $tmp/SHOULD_NOT_RUN ]]
mv "$tmp/saved" "$release/version.conf"
bash "$check" > /dev/null
echo 'PASS: overlay staging, cache, duplicate packages, checksum and manifest'
