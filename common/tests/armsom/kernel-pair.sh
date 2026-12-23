#!/bin/bash
# Small ext2 fixtures only. Never mount an image or invoke the real installer.
set -euo pipefail
common=$(realpath "$(dirname "$0")/../..")
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
scripts=$tmp/device/rockchip/common/scripts
fw=$tmp/output/firmware
mkdir -p "$scripts" "$fw" "$tmp"/{debian12,ubuntu22.04,boot/kerneldeb,bin}
cp "$common/scripts"/{armsom-artifacts,armsom-sync-kernel,mk-kernel.sh} "$scripts/"
ln -s "$common/data" "$scripts/../data"
cp "$common/../../.."/ubuntu22.04/rootfs-chroot.sh "$tmp/ubuntu22.04/"
export RK_FIRMWARE_DIR=$fw RK_KERNEL_EXTBOOT=y RK_KERNEL_DTS_NAME=rk3588s-armsom-sige7s
export RK_CHIP_FAMILY=rk3588 RK_ROOTFS_SOC=rk3588s RK_CHIP_DIR=$common/../.chips/rk3588
export RK_PARAMETER=parameter-extboot.txt RK_PACKAGE_FILE=package-file-extboot RK_UPDATE=y
export RK_DEBIAN_NUMBER=debian12 RK_UBUNTU_NUMBER=ubuntu22.04 RK_DEBIAN_ARCH=arm64 RK_UBUNTU_ARCH=arm64
export RK_ROOTFS_TARGET=gnome RK_KERNEL_CFG=test RK_UBOOT_CFG=test
cp "$RK_CHIP_DIR/$RK_PARAMETER" "$fw/parameter.txt"
for name in MiniLoaderAll.bin uboot.img update.img; do echo test > "$fw/$name"; done

# Use the real digest, debugfs and dpkg-query. Stub just the DEB metadata and
# the privileged operation. The real rootfs installer isn't in this fixture.
export PATH="$tmp/bin:$PATH" FIXTURE=$tmp
cat > "$tmp/bin/dpkg-deb" <<'STUB'
#!/bin/bash
[[ $1 == --show ]] || exit 1
basename "$3"
STUB
cat > "$tmp/bin/sudo" <<'STUB'
#!/bin/bash
set -eu
echo invoked >> "$FIXTURE/calls"
[[ $1 == unshare && $9 == "$FIXTURE/output/$RK_ROOTFS_SYSTEM/images/.kernel-sync."* ]]
case ${SIMULATE:-} in
	failure) exit 1 ;;
	incomplete) exit 0 ;;
	success) cp "$FIXTURE/current.img" "$9/rootfs.img" ;;
	*) exit 2 ;;
esac
STUB
chmod +x "$tmp/bin/"*
make_fixture() {
	truncate -s 4M "$2"
	mkfs.ext2 -q -F -d "$1" "$2"
}
reject() {
	if "$@" > "$tmp/error" 2>&1; then echo "Unexpected success: $*" >&2; exit 1; fi
}
check=(bash "$scripts/armsom-artifacts")
pair=$tmp/boot/kerneldeb
mkdir -p "$tmp/root"/{usr/lib/armsom,usr/share/armsom,var/lib/dpkg}
cp "$common/data/armsom-init/first-boot-match.sh" "$tmp/root/usr/lib/armsom/"
for name in linux-image-6.1 linux-headers-6.1; do
	printf '%s\n' "$name" > "$pair/${name}_6.1-2_arm64.deb"
	printf 'Package: %s\nStatus: install ok installed\nArchitecture: arm64\nVersion: 6.1-2\nMaintainer: Test <test@example.org>\nDescription: test\n\n' \
		"$name" >> "$tmp/root/var/lib/dpkg/status"
done
(cd "$pair" && sha256sum linux-image*.deb linux-headers*.deb > armsom.sha256)
make_fixture "$tmp/boot" "$fw/boot.img"
proof=$tmp/root/usr/share/armsom/kernel-pair.sha256
cp "$pair/armsom.sha256" "$proof"
make_fixture "$tmp/root" "$tmp/current.img"

for system in debian ubuntu; do
	export RK_ROOTFS_SYSTEM=$system
	mkdir -p "$tmp/output/$system/images"
	if [[ $system == debian ]]; then
		export RK_ROOTFS_IMAGE=linaro-rk3588s-gnome-rootfs.img
		base=$tmp/debian12/linaro-rk3588-gnome-rootfs.img
		# Same package version, different bytes.
		echo stale > "$proof"
	else
		export RK_ROOTFS_IMAGE=ubuntu-rk3588-gnome-rootfs.img
		base=$tmp/ubuntu22.04/$RK_ROOTFS_IMAGE
		# A matching proof cannot vouch for a partially configured package.
		cp "$pair/armsom.sha256" "$proof"
		sed -i 's/ok installed/ok unpacked/' "$tmp/root/var/lib/dpkg/status"
	fi
	make_fixture "$tmp/root" "$base"
	sha256sum "$base" > "$tmp/base.sha256"
	ln -sfn "$base" "$fw/rootfs.img"
	for name in loader kernel rootfs update; do "${check[@]}" record "$name"; done
	: > "$tmp/calls"
	RK_ROOTFS_IMAGE=custom.img "${check[@]}" prepare
	RK_DEBIAN_ARCH=armhf RK_UBUNTU_ARCH=armhf reject "${check[@]}" prepare
	[[ ! -s $tmp/calls ]]
	SIMULATE=failure reject "${check[@]}" prepare
	SIMULATE=incomplete reject "${check[@]}" prepare
	"${check[@]}" verify release
	[[ $fw/rootfs.img -ef $base ]]
	SIMULATE=success "${check[@]}" prepare
	[[ $fw/rootfs.img -ef $tmp/output/$system/images/rootfs-kernel.ext4 ]]
	sha256sum -c --status "$tmp/base.sha256"
	reject "${check[@]}" verify release
	"${check[@]}" record update
	"${check[@]}" prepare
	"${check[@]}" verify release
	[[ $(wc -l < "$tmp/calls") == 3 ]]
done
echo damaged >> "$pair/linux-image-6.1_6.1-2_arm64.deb"
echo stale > "$proof"
make_fixture "$tmp/root" "$base"
ln -sfn "$base" "$fw/rootfs.img"
"${check[@]}" record rootfs
make_fixture "$tmp/boot" "$fw/boot.img"
"${check[@]}" record kernel
reject "${check[@]}" prepare
grep -q 'invalid boot kernel packages' "$tmp/error"
echo 'PASS: kernel pair, stale cache, failed install, retry and reuse on both distributions'
