#!/bin/bash
# Offline checks. Never source a live build hook or install a package.
set -euo pipefail
sdk=$(realpath "$(dirname "$0")/../../../../..")
cd "$sdk"
common=device/rockchip/common
scripts=$common/scripts
init=$common/data/armsom-init
pkg=kernel-6.1/scripts/package
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

for script in "$scripts"/{build.sh,build-helper,armsom-*,mk-{all,config,firmware,updateimg,kernel,rootfs,loader}.sh} \
	"$common"/data/armsom-{rootfs,init}/*.sh "$pkg"/armsom-boot-preinst "$pkg"/postinst_patch \
	{debian12,ubuntu22.04}/{rootfs-chroot.sh,mk-image.sh,overlay/etc/init.d/rockchip.sh} \
	debian12/mk-{bookworm-rootfs,rootfs}.sh ubuntu22.04/mk-ubuntu-rootfs.sh; do
	bash -n "$script"
done
dash -n "$pkg/builddeb"
dash -n "$pkg/armsom-boot-budget.sh"
dash -n "$init/wifibt-init.sh"
bash "$init/boards.sh" audit
bash "$scripts/armsom-check-overlays" --sources
bash "$common/tests/armsom/overlay-package.sh"
bash "$common/tests/armsom/kernel-pair.sh"
bash "$init/test-first-boot.sh"
bash "$init/test-first-boot-policy.sh"
bash "$pkg/tests/armsom-boot.sh"
bash "$init/boards.sh" list > "$tmp/boards"
(
	source "$init/first-boot-common.sh"
	while IFS=$'\t' read -r name family menu policy compatible; do
		printf '%s\0rockchip,%s\0' "$compatible" "$family" > "$tmp/dt"
		first_boot_board_info "$tmp/dt" "$tmp/boards"
		[[ $BOARD_DTB == "$name.dtb" && $BOARD_UENV == "$menu" && $BOARD_SOC == "$family" && $BOARD_LAYOUT == "$policy" ]]
	done < "$tmp/boards"
)
reject() {
	if "$@" > "$tmp/error" 2>&1; then
		echo "Unexpected success: $*" >&2
		exit 1
	fi
}
reject bash "$init/boards.sh" check rk3576-armsom-missing

# Exercise the same installer as both rootfs builds without entering a chroot.
wallpaper=$sdk/$common/data/armsom-wallpaper
dash -n "$wallpaper/xfce-wallpaper"
(
	cd "$tmp"
	mkdir -p binary/etc
	bash "$wallpaper/install.sh" binary server
	[[ ! -e binary/usr ]]
	reject bash "$wallpaper/install.sh" binary unknown
	bash "$wallpaper/install.sh" binary gnome
	base=binary/usr/share/backgrounds/armsom
	for file in landscape.png portrait.png wallpaper.xml; do
		cmp "$wallpaper/$file" "$base/$file"
	done
	test -s binary/usr/share/glib-2.0/schemas/90_armsom-wallpaper.gschema.override
	[[ ! -e binary/etc/xdg/autostart/armsom-wallpaper.desktop ]]
	mkdir -p xfce/binary/etc
	cd xfce
	bash "$wallpaper/install.sh" binary xfce
	test -x binary/usr/lib/armsom/xfce-wallpaper
	test -s binary/etc/xdg/autostart/armsom-wallpaper.desktop
	cmp "$wallpaper/portrait.png" "$base/portrait.png"
	cmp "$wallpaper/landscape.png" "$base/landscape.png"
	[[ ! -e $base/wallpaper.xml ]]
)

# Preview with a sentinel package, isolated from the developer's output tree.
mkdir -p "$tmp/$scripts" "$tmp/output/firmware"
cp -- "$scripts"/{build.sh,armsom-plan} "$tmp/$scripts/"
ln -s "$scripts/build.sh" "$tmp/build.sh"
printf '%s\n' RK_KERNEL_EXTBOOT=y > "$tmp/output/.config"
touch "$tmp/linux-image-sentinel.deb"
(
	cd "$tmp"
	bash build.sh kernel:dry-run | grep -q 'extboot.img'
	[[ -f linux-image-sentinel.deb && ! -e output/sessions ]]
)
reject bash "$tmp/build.sh" kernel:dry-run all

# Deliberately use small fake image files. No partitions are mounted.
export RK_KERNEL_EXTBOOT=y RK_KERNEL_DTS_NAME=rk3588s-armsom-sige7s
export RK_FIRMWARE_DIR=$tmp/output/firmware RK_CHIP_DIR=$tmp/chip
export RK_ROOTFS_SYSTEM=ubuntu RK_UBUNTU_NUMBER=ubuntu22.04 RK_ROOTFS_TARGET=gnome
export RK_KERNEL_CFG=fixture RK_UBOOT_CFG=fixture RK_CHIP_FAMILY=rk3588
export RK_PARAMETER=parameter-extboot.txt RK_PACKAGE_FILE=package-file-extboot RK_UPDATE=y
mkdir "$RK_CHIP_DIR"
cp "$sdk/device/rockchip/.chips/rk3588/"{parameter-extboot.txt,package-file-extboot} "$RK_CHIP_DIR/"
cp "$RK_CHIP_DIR/$RK_PARAMETER" "$RK_FIRMWARE_DIR/parameter.txt"
for image in uboot.img MiniLoaderAll.bin boot.img rootfs.img update.img; do
	printf 'test\n' > "$RK_FIRMWARE_DIR/$image"
done
check=(bash "$scripts/armsom-artifacts")
for stage in loader kernel rootfs update; do
	"${check[@]}" record "$stage"
done
"${check[@]}" verify release
RK_ROOTFS_TARGET=server reject "${check[@]}" verify
RK_KERNEL_DTS_NAME=rk3588-armsom-sige7 reject "${check[@]}" verify
printf 'changed\n' > "$RK_FIRMWARE_DIR/boot.img"
reject "${check[@]}" verify
"${check[@]}" record kernel
reject "${check[@]}" verify release
truncate -s 134217729 "$RK_FIRMWARE_DIR/boot.img"
reject "${check[@]}" verify
grep -q 'exceeds its partition by 1 bytes' "$tmp/error"
echo 'PASS: syntax, board table, overlays, wallpapers, preview, partition bounds and stale images'
