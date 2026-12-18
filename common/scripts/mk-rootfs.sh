#!/bin/bash -e

build_buildroot()
{
	check_config RK_BUILDROOT || false

	IMAGE_DIR="${1:-$RK_OUTDIR/buildroot}"

	BUILDROOT_VERSION=$(grep "export BR2_VERSION := " \
		"$RK_SDK_DIR/buildroot/Makefile" | xargs -n 1 | tail -n 1)

	message "=========================================="
	message "          Start building buildroot($BUILDROOT_VERSION)"
	message "=========================================="

	"$RK_SCRIPTS_DIR/mk-buildroot.sh" $RK_BUILDROOT_CFG "$IMAGE_DIR"

	if [ -r "$RK_LOG_DIR/post-rootfs.log" ]; then
		cat "$RK_LOG_DIR/post-rootfs.log"
	else
		warning "Building without post-rootfs stage!"
	fi

	if [ "$RK_SECURITY" ]; then
		if [ "$RK_ROOTFS_TYPE" == "ubi" ]; then
			# UBIFS DOES NOT support R/W block device,
			# so it only support RO encrypted image.
			SUFFIX=squashfs
		else
			SUFFIX=$RK_ROOTFS_TYPE
		fi

		"$RK_SCRIPTS_DIR/mk-security.sh" system \
			$RK_SECURITY_CHECK_METHOD $IMAGE_DIR/rootfs.$SUFFIX

		if [ "$RK_ROOTFS_TYPE" == "ubi" ]; then
			# Force to using dynamic to faster bootup.
			sed -e "s;BR2_ROOTFS_UBI_PATH;${IMAGE_DIR}/security_system.img;" \
			    -e "s;UBI_VOL_TYPE;dynamic;" \
			    ${RK_SDK_DIR}/buildroot/fs/ubi/ubinize.cfg > \
				${RK_OUTDIR}/security/ubinize.cfg

			# Repack ubifs, source variables from buildroot configuration
			(
				eval $(cat "$RK_SDK_DIR/buildroot/output/$RK_BUILDROOT_CFG/.config" | \
				       grep ^BR2_TARGET_ROOTFS_UBI_)
				ubinize -o ${RK_OUTDIR}/security/security-system.ubi \
					-m ${BR2_TARGET_ROOTFS_UBI_MINIOSIZE} \
					-p ${BR2_TARGET_ROOTFS_UBI_PEBSIZE} \
					-s ${BR2_TARGET_ROOTFS_UBI_SUBSIZE} \
					${RK_OUTDIR}/security/ubinize.cfg
			)
		fi
	fi

	finish_build build_buildroot "$@"
}

gen_yocto_conf()
{
	echo "include include/common.conf"
	echo "include include/debug.conf"
	echo "include include/audio.conf"

	if [ "$RK_YOCTO_MULTIMEDIA" ]; then
		echo "include include/multimedia.conf"
	fi

	if [ "$RK_WIFIBT" ]; then
		echo "include include/wifibt.conf"
	fi

	echo
	echo "MACHINE = \"$RK_YOCTO_MACHINE\""

	if [ "$RK_YOCTO_DISPLAY_PLATFORM_NONE" ]; then
		return 0
	fi

	echo
	echo "include include/display.conf"

	if [ "$RK_CHIP_HAS_GPU" ]; then
		echo "include include/glmark2.conf"

		if [ "$RK_YOCTO_CHROMIUM" ]; then
			echo "include include/browser.conf"
		fi
	elif [ "$RK_YOCTO_DISPLAY_PLATFORM_WAYLAND" ]; then
		echo "PACKAGECONFIG:append:pn-weston-init = \" use-pixman\""
	fi

	echo
	echo "DISPLAY_PLATFORM := \"$RK_YOCTO_DISPLAY_PLATFORM\""
}

build_yocto()
{
	check_config RK_YOCTO || false

	IMAGE_DIR="${1:-$RK_OUTDIR/yocto}"

	"$RK_SCRIPTS_DIR/check-yocto.sh"

	cd yocto

	# Overrided configs for Rockchip SDK
	{
		echo "include include/rksdk.conf"

		echo "include include/rksdk/kernel.conf"
		echo "include include/rksdk/rkbin.conf"
		echo "include include/rksdk/u-boot.conf"

		[ ! -d "$RK_SDK_DIR/external/alsa-config" ] || \
			echo "include include/rksdk/alsa-config.conf"
		[ ! -d "$RK_SDK_DIR/external/gstreamer-rockchip" ] || \
			echo "include include/rksdk/gstreamer-rockchip.conf"
		[ ! -d "$RK_SDK_DIR/external/libmali" ] || \
			echo "include include/rksdk/libmali.conf"
		[ ! -d "$RK_SDK_DIR/external/linux-rga" ] || \
			echo "include include/rksdk/librga.conf"
		[ ! -d "$RK_SDK_DIR/external/mpp" ] || \
			echo "include include/rksdk/mpp.conf"
		[ ! -d "$RK_SDK_DIR/external/camera_engine_rkaiq" ] || \
			echo "include include/rksdk/rkaiq.conf"
		[ ! -d "$RK_SDK_DIR/external/camera_engine_rkisp" ] || \
			echo "include include/rksdk/rkisp.conf"
		[ ! -d "$RK_SDK_DIR/external/rknpu-fw" ] || \
			echo "include include/rksdk/rknpu.conf"
		[ ! -d "$RK_SDK_DIR/external/rkwifibt" ] || \
			echo "include include/rksdk/rkwifibt.conf"

		echo

		echo "PREFERRED_PROVIDER_virtual/bootloader = \"u-boot-dummy\""
		echo "PREFERRED_PROVIDER_u-boot = \"u-boot-dummy\""
		echo "PREFERRED_PROVIDER_virtual/kernel := \"linux-dummy\""
		echo "LINUXLIBCVERSION := \"$RK_KERNEL_VERSION_RAW-custom%\""
		echo "OLDEST_KERNEL := \"$RK_KERNEL_VERSION_RAW\""
		echo "USE_DEPMOD := \"0\""
		case "$RK_CHIP_FAMILY" in
			px30|rk3326|rk3562|rk3566_rk3568|rk3576|rk3588)
				echo "MALI_VERSION := \"g24p0\"" ;;
		esac
	} > build/conf/rksdk_override.conf

	rm -f build/conf/local.conf

	if [ "$RK_YOCTO_CFG_CUSTOM" ]; then
		if [ ! -r "$RK_CHIP_DIR/$RK_YOCTO_CFG" ]; then
			error "$RK_CHIP_DIR/$RK_YOCTO_CFG not exist!"
			return 1
		fi

		ln -rsf "$RK_CHIP_DIR/$RK_YOCTO_CFG" build/conf/custom.conf
		echo "include custom.conf" > build/conf/local.conf

		message "=========================================="
		message "          Start building for custom $RK_YOCTO_CFG"
		message "=========================================="
	else
		gen_yocto_conf > build/conf/local.conf

		message "=========================================="
		message "          Start building for machine($RK_YOCTO_MACHINE)"
		message "=========================================="
	fi

	{
		echo
		echo "include rksdk_override.conf"
	} >> build/conf/local.conf

	if [ "$RK_YOCTO_EXTRA_CFG" ]; then
		message "=========================================="
		message "          With extra config:($RK_YOCTO_EXTRA_CFG)"
		message "=========================================="

		if [ ! -r "$RK_CHIP_DIR/$RK_YOCTO_EXTRA_CFG" ]; then
			error "$RK_CHIP_DIR/$RK_YOCTO_EXTRA_CFG not exist!"
			return 1
		fi

		ln -rsf "$RK_CHIP_DIR/$RK_YOCTO_EXTRA_CFG" build/conf/extra.conf
		echo "include extra.conf" >> build/conf/local.conf
	fi


	source oe-init-build-env build

	LANG=en_US.UTF-8 LANGUAGE=en_US.en LC_ALL=en_US.UTF-8 \
		bitbake core-image-minimal -C rootfs

	ln -rsf "$PWD/latest/rootfs.img" "$IMAGE_DIR/rootfs.ext4"

	if [ -r "$RK_LOG_DIR/post-rootfs.log" ]; then
		cat "$RK_LOG_DIR/post-rootfs.log"
	else
		warning "Building without post-rootfs stage!"
	fi

	finish_build build_yocto "$@"
}

# Use the userspace SoC independently of the selected board/defconfig name.
rootfs_soc()
{
	case "${RK_ROOTFS_SOC:-$RK_CHIP}" in
		rk3588s) echo rk3588 ;;
		*) echo "${RK_ROOTFS_SOC:-$RK_CHIP}" ;;
	esac
}

# Compare the Ubuntu 22.04 resize files and their boot-time activation.
ubuntu_resize_cache_matches()
{
	local image=$1 file target
	local unit=usr/lib/systemd/system/resize-all.service
	local enable_link=etc/systemd/system/sysinit.target.wants/resize-all.service
	local -x LC_ALL=C

	for file in usr/bin/resize-helper usr/bin/disk-helper "$unit"; do
		cmp -s "overlay/$file" <(debugfs -R "cat /$file" "$image" 2>/dev/null) || return 1
	done

	target=$(readlink "overlay/$enable_link") || return 1
	debugfs -R "stat /$enable_link" "$image" 2>/dev/null |
		grep -Fx "Fast link dest: \"$target\"" >/dev/null || return 1
	cmp -s "overlay/$unit" <(debugfs -R "cat $target" "$image" 2>/dev/null) || return 1

	if debugfs -R 'stat /etc/systemd/system/resize-all.service' "$image" 2>/dev/null |
		grep '^Inode:' >/dev/null; then
		return 1
	fi

	for file in usr/bin/resize-helper usr/sbin/resize2fs; do
		debugfs -R "stat /$file" "$image" 2>/dev/null | awk '
			$3 == "Type:" && $4 == "regular" && $5 == "Mode:" &&
				$6 ~ /^[0-7]?[1357][0-7][0-7]$/ { executable = 1 }
			END { exit !executable }
		' || return 1
	done
}

# XFCE images must contain the backport used by the current SDK.
ubuntu_xfce_cache_matches()
{
	local image=$1 expected installed
	local -a settings_debs=(packages/arm64/xfce-xsettings/xfce4-settings_*_arm64.deb)

	case "$ARCH/$RK_ROOTFS_TARGET" in
		arm64/xfce|arm64/xfce-full) ;;
		*) return 0 ;;
	esac

	[[ ${#settings_debs[@]} = 1 && -f ${settings_debs[0]} ]] || return 1
	expected=$(sha256sum -- "${settings_debs[0]}") || return 1
	installed=$(debugfs -R 'cat /var/lib/armsom/xfce-xsettings.sha256' "$image" 2>/dev/null) || return 1
	[ "${expected%% *}" = "$installed" ]
}

# Jammy desktop and Server share the same SoC-specific CLI package.
ubuntu_camera_cache_matches()
{
	local image=$1 expected installed
	case "$ROOTFS_SOC/$ARCH" in
		rk3576/arm64|rk3588/arm64) ;;
		*) return 0 ;;
	esac

	local -a debs=(packages/arm64/camera/"${ROOTFS_SOC^^}"/armsom-camera_*_arm64.deb)
	[[ ${#debs[@]} = 1 && -f ${debs[0]} ]] || return 1
	expected=$(sha256sum -- "${debs[0]}") || return 1
	installed=$(debugfs -R 'cat /var/lib/armsom/camera-packages.sha256' "$image" 2>/dev/null) || return 1
	[ "${expected%% *}" = "$installed" ]
}

# The RK3576 and RK3588 IQ packages keep the same name and version across calibrations.
# Compare its payload manifest even on images without the desktop camera app.
rkaiq_cache_matches()
{
	local image=$1 expected installed
	local deb

	case "$ROOTFS_SOC/$ARCH" in
		rk3576/arm64|rk3588/arm64) deb="packages/arm64/rkaiq/camera_engine_rkaiq_${ROOTFS_SOC}_arm64.deb" ;;
		*) return 0 ;;
	esac
	expected=$(dpkg-deb -I "$deb" md5sums) || return 1
	[ -n "$expected" ] || return 1
	installed=$(debugfs -R 'cat /var/lib/dpkg/info/camera-engine-rkaiq.md5sums' \
		"$image" 2>/dev/null) || return 1
	[ "$expected" = "$installed" ]
}

# Validate the contents of SDK-managed images before reusing either cache name.
rootfs_cache_matches()
{
	local image=$1 distro=$2 file
	[ -f "$image" ] || return 1
	if [ "$RK_ROOTFS_IMAGE" != "$standard_image" ]; then
		# An explicitly supplied image is never a match for a generic fallback.
		[ "$image" = "$RK_ROOTFS_IMAGE" ] || return 1
		warning "Using explicit rootfs $image; skipping SDK cache checks" >&2
		return 0
	fi

	case "$distro" in
		debian11|ubuntu24.04)
			file=usr/bin/wifibt-init.sh
			cmp -s "overlay/$file" <(debugfs -R "cat /$file" "$image" 2>/dev/null) || return 1
			;;
	esac

	case "$distro" in
		ubuntu22.04|debian12)
			local key stored
			key=$(bash "$RK_DATA_DIR/armsom-init/rootfs-key.sh" "$ROOTFS_SOC" "$ARCH" \
				"$RK_ROOTFS_TARGET" "${RK_ROOTFS_DEBUG:-release}") || return 1
			stored=$(debugfs -R 'cat /usr/share/armsom/rootfs.sha256' "$image" 2>/dev/null) || return 1
			[[ -n $key && $stored == "$key" ]] || return 1
			for file in etc/init.d/boot_init.sh usr/lib/armsom/first-boot-common.sh \
				usr/lib/armsom/first-boot-match.sh \
				usr/lib/armsom/rockchip.sh usr/lib/systemd/system/rockchip.service usr/bin/wifibt-init.sh; do
				cmp -s "$RK_DATA_DIR/armsom-init/${file##*/}" \
					<(debugfs -R "cat /$file" "$image" 2>/dev/null) || return 1
			done
			rkaiq_cache_matches "$image" || return 1
			case "$RK_ROOTFS_TARGET" in
				gnome|gnome-full)
					file=90_armsom-power.gschema.override
					cmp -s "../device/rockchip/common/data/armsom-gnome/$file" \
						<(debugfs -R "cat /usr/share/glib-2.0/schemas/$file" "$image" 2>/dev/null) || return 1
					;;
			esac
			file=etc/profile.d/gst.sh
			[ -s "overlay/$file" ] || return 1
			cmp -s <(sed -z 's/\r\n/\n/g' "overlay/$file") \
				<(debugfs -R "cat /$file" "$image" 2>/dev/null | sed -z 's/\r\n/\n/g') || return 1
			if [ "${RK_ROOTFS_DEBUG:-}" = debug ]; then
				file=rockchip-test/camera/camera_usb_test.sh
				[ -s "overlay-debug/$file" ] || return 1
				cmp -s <(sed -z 's/\r\n/\n/g' "overlay-debug/$file") \
					<(debugfs -R "cat /$file" "$image" 2>/dev/null | sed -z 's/\r\n/\n/g') || return 1
			fi
			bash ../device/rockchip/common/data/armsom-audio/cache-matches.sh \
				overlay/usr/share/alsa/ucm2/ucm.conf "$image" || return 1
			;;
	esac

	if [ "$distro" = ubuntu22.04 ]; then
		ubuntu_camera_cache_matches "$image" || return 1
		ubuntu_xfce_cache_matches "$image" && ubuntu_resize_cache_matches "$image"
		return $?
	fi

	[ "$distro" = debian12 ] || return 0
	# Rebuild older images with the loose script, and images made with a different deb.
	local -a overlay_debs=(packages/arm64/armsom/armsom-overlay_*_arm64.deb)
	local expected installed
	[[ ${#overlay_debs[@]} = 1 && -f ${overlay_debs[0]} ]] || return 1
	expected=$(sha256sum -- "${overlay_debs[0]}") || return 1
	installed=$(debugfs -R 'cat /var/lib/armsom/overlay-package.sha256' "$image" 2>/dev/null) || return 1
	[[ ${expected%% *} = "$installed" ]] || return 1

	case "$RK_ROOTFS_TARGET" in
		gnome|xfce|lxde)
			file=etc/wireplumber/bluetooth.lua.d/80-pulseaudio-bluetooth.lua
			cmp -s "overlay-desktop/$file" <(debugfs -R "cat /$file" "$image" 2>/dev/null) || return 1
			debugfs -R 'cat /var/lib/dpkg/status' "$image" 2>/dev/null |
				awk -v RS='' '
					/(^|\n)Package: pulseaudio-module-bluetooth(\n|$)/ &&
					/(^|\n)Status: (install|hold) ok installed(\n|$)/ { installed = 1 }
					END { exit !installed }
				' || return 1
			;;
	esac
	[ -z "$camera_key" ] || camera_cache_matches "$image" || return 1
	[ -n "$display_overlay" ] || return 0

	[ -d "$display_overlay" ] || return 1
	while IFS= read -r -d '' file; do
		cmp -s "$file" <(debugfs -R "cat /${file#"$display_overlay"/}" "$image" 2>/dev/null) || return 1
	done < <(find "$display_overlay" -type f -print0)
}

build_debian()
{
	check_config RK_DEBIAN || false

	IMAGE_DIR="${1:-$RK_OUTDIR/debian}"
	ARCH=${RK_DEBIAN_ARCH:-armhf}
	local ROOTFS_SOC
	ROOTFS_SOC=$(rootfs_soc) || return 1
	local RK_ROOTFS_IMAGE="$RK_ROOTFS_IMAGE"

	# Also handle existing .config files with the old default image name.
	if [ "$ROOTFS_SOC" = rk3588 ] &&
		[ "$RK_ROOTFS_IMAGE" = "linaro-rk3588s-$RK_ROOTFS_TARGET-rootfs.img" ]; then
		RK_ROOTFS_IMAGE="linaro-rk3588-$RK_ROOTFS_TARGET-rootfs.img"
	fi

	"$RK_SCRIPTS_DIR/check-debian.sh"

	message "=========================================="
	message "          Start building $RK_DEBIAN_VERSION($ARCH)"
	message "=========================================="

	cd "$RK_DEBIAN_NUMBER"

	local standard_image="linaro-$ROOTFS_SOC-$RK_ROOTFS_TARGET-rootfs.img"
	local camera_key="" display_overlay=""
	local -a camera_debs
	if [ "$RK_DEBIAN_NUMBER" = debian12 ] && [ "$RK_ROOTFS_IMAGE" = "$standard_image" ]; then
		source ./camera-packages.sh
		select_camera_packages "$ROOTFS_SOC" "$ARCH" "$RK_ROOTFS_TARGET" || return 1
		if [ "$ROOTFS_SOC/$ARCH/$RK_ROOTFS_TARGET" = rk3528/arm64/xfce ]; then
			display_overlay=overlay-rk3528-utgard-450-xfce
		fi
	fi

	## Not always using full build
	if rootfs_cache_matches "$RK_ROOTFS_IMAGE" "$RK_DEBIAN_NUMBER"; then
	# image build with SDK
		notice "[    Already Exists IMG,  Skip Make Debian Scripts    ]"
		notice "[ Delate $RK_ROOTFS_IMAGE To Rebuild Debian IMG ]"
		ln -rsf "$PWD/$RK_ROOTFS_IMAGE" "$IMAGE_DIR/rootfs.ext4"
	elif rootfs_cache_matches "linaro-$RK_ROOTFS_TARGET-rootfs.img" "$RK_DEBIAN_NUMBER"; then
	# image build with debian scripts
		notice Use linaro-$RK_ROOTFS_TARGET-rootfs.img to build update.img
		ln -rsf "$PWD/linaro-$RK_ROOTFS_TARGET-rootfs.img" \
			"$IMAGE_DIR/rootfs.ext4"
	else
	# building iamge
		notice "Building $RK_ROOTFS_IMAGE"
			local -a bases=(linaro-"$RK_DEBIAN_VERSION"-"$RK_ROOTFS_TARGET"-"$ARCH"-alip-*.tar.gz)
			if [[ ! -f ${bases[0]} ]]; then
				notice "build linaro-$RK_DEBIAN_VERSION-$RK_ROOTFS_TARGET-$ARCH-alip-*.tar.gz"
				RELEASE=$RK_DEBIAN_VERSION TARGET=$RK_ROOTFS_TARGET ARCH=$ARCH \
					./mk-base-debian.sh
			fi
		RELEASE=$RK_DEBIAN_VERSION TARGET=$RK_ROOTFS_TARGET VERSION=$RK_ROOTFS_DEBUG \
		RK_ROOTFS_IMAGE=$RK_ROOTFS_IMAGE SOC=$ROOTFS_SOC ARCH=$ARCH \
			./mk-rootfs.sh
		ln -rsf "$PWD/$RK_ROOTFS_IMAGE" "$IMAGE_DIR/rootfs.ext4"
	fi

	finish_build build_debian "$@"
}

build_ubuntu()
{
	check_config RK_UBUNTU || false

	IMAGE_DIR="${1:-$RK_OUTDIR/ubuntu}"
	ARCH=${RK_UBUNTU_ARCH:-armhf}
	local ROOTFS_SOC
	ROOTFS_SOC=$(rootfs_soc) || return 1
	local RK_ROOTFS_IMAGE="$RK_ROOTFS_IMAGE"

	# Also handle existing .config files with the old default image name.
	if [ "$ROOTFS_SOC" = rk3588 ] &&
		[ "$RK_ROOTFS_IMAGE" = "ubuntu-rk3588s-$RK_ROOTFS_TARGET-rootfs.img" ]; then
		RK_ROOTFS_IMAGE="ubuntu-rk3588-$RK_ROOTFS_TARGET-rootfs.img"
	fi

	# "$RK_SCRIPTS_DIR/check-ubuntu.sh"

	message "=========================================="
	message "          Start building $RK_UBUNTU_VERSION($ARCH)"
	message "=========================================="

	cd "$RK_UBUNTU_NUMBER"

	local standard_image="ubuntu-$ROOTFS_SOC-$RK_ROOTFS_TARGET-rootfs.img"
	## Not always using full build
	if rootfs_cache_matches "$RK_ROOTFS_IMAGE" "$RK_UBUNTU_NUMBER"; then
	# image build with SDK
		notice "[    Already Exists IMG,  Skip Make Ubuntu Scripts    ]"
		notice "[ Delate $RK_ROOTFS_IMAGE To Rebuild Ubuntu IMG ]"
		ln -rsf "$PWD/$RK_ROOTFS_IMAGE" "$IMAGE_DIR/rootfs.ext4"
	elif rootfs_cache_matches "ubuntu-$RK_ROOTFS_TARGET-rootfs.img" "$RK_UBUNTU_NUMBER"; then
	# image build with ubuntu scripts
		notice Use ubuntu-$RK_ROOTFS_TARGET-rootfs.img to build update.img
		ln -rsf "$PWD/ubuntu-$RK_ROOTFS_TARGET-rootfs.img" \
			"$IMAGE_DIR/rootfs.ext4"
	else
	# building iamge
		notice "No $RK_ROOTFS_IMAGE, Run Make Ubuntu Scripts"
			local -a bases=(ubuntu-base-"$RK_ROOTFS_TARGET"-"$ARCH"-*.tar.gz)
			if [[ ! -f ${bases[0]} ]]; then
				notice "build ubuntu-base-$RK_ROOTFS_TARGET-$ARCH-*.tar.gz"
				TARGET=$RK_ROOTFS_TARGET ARCH=$ARCH ./mk-base-ubuntu.sh
			fi
		TARGET=$RK_ROOTFS_TARGET VERSION=$RK_ROOTFS_DEBUG \
		RK_ROOTFS_IMAGE=$RK_ROOTFS_IMAGE SOC=$ROOTFS_SOC ARCH=$ARCH \
			./mk-ubuntu-rootfs.sh
		ln -rsf "$PWD/$RK_ROOTFS_IMAGE" "$IMAGE_DIR/rootfs.ext4"
	fi

	finish_build build_ubuntu "$@"
}


# Hooks

usage_hook()
{
	usage_oneline "buildroot-config[:<config>]" "modify buildroot defconfig"
	usage_oneline "bconfig[:<config>]" "alias of buildroot-config"
	usage_oneline "buildroot-make[:<arg1>:<arg2>]" "run buildroot make"
	usage_oneline "bmake[:<arg1>:<arg2>]" "alias of buildroot-make"
	usage_oneline "buildroot-sdk" "build the buildroot SDK tarball"
	usage_oneline "bsdk" "alias of buildroot-sdk"
	usage_oneline "rootfs[:<rootfs type>]" "build default rootfs"
	usage_oneline "buildroot" "build buildroot rootfs"
	usage_oneline "yocto" "build yocto rootfs"
	usage_oneline "debian" "build debian rootfs"
	usage_oneline "ubuntu" "build ubuntu rootfs"
}

clean_hook()
{
	rm -rf yocto/build/tmp yocto/build/*cache
	rm -rf debian/binary

	if check_config RK_BUILDROOT &>/dev/null; then
		rm -rf buildroot/output/$RK_BUILDROOT_CFG
	fi

	rm -rf "$RK_OUTDIR/buildroot"
	rm -rf "$RK_OUTDIR/yocto"
	rm -rf "$RK_OUTDIR/debian"
	rm -rf "$RK_OUTDIR/ubuntu"
	rm -rf "$RK_OUTDIR/rootfs"
	rm -rf "$RK_FIRMWARE_DIR/rootfs.img"
}

INIT_CMDS="default buildroot debian ubuntu yocto"
init_hook()
{
	load_config RK_ROOTFS
	check_config RK_ROOTFS &>/dev/null || return 0

	# Priority: cmdline > custom env
	if [ "$1" != default ]; then
		export RK_ROOTFS_SYSTEM=$1
		notice "Using rootfs system($RK_ROOTFS_SYSTEM) from cmdline"
	elif [ "$RK_ROOTFS_SYSTEM" ]; then
		export RK_ROOTFS_SYSTEM=${RK_ROOTFS_SYSTEM//\"/}
		notice "Using rootfs system($RK_ROOTFS_SYSTEM) from environment"
	else
		return 0
	fi

	ROOTFS_CONFIG="RK_ROOTFS_SYSTEM=\"$RK_ROOTFS_SYSTEM\""
	ROOTFS_UPPER=$(echo $RK_ROOTFS_SYSTEM | tr 'a-z' 'A-Z')
	ROOTFS_CHOICE="RK_ROOTFS_SYSTEM_$ROOTFS_UPPER"
	if ! grep -q "^$ROOTFS_CONFIG$" "$RK_CONFIG"; then
		if ! grep -wq "$ROOTFS_CHOICE" "$RK_CONFIG"; then
			error "$RK_ROOTFS_SYSTEM not supported!"
			return 1
		fi

		sed -i -e "/RK_ROOTFS_SYSTEM/d" "$RK_CONFIG"
		echo "$ROOTFS_CONFIG" >> "$RK_CONFIG"
		echo "$ROOTFS_CHOICE=y" >> "$RK_CONFIG"
		"$RK_SCRIPTS_DIR/mk-config.sh" olddefconfig &>/dev/null
	fi
}

PRE_BUILD_CMDS="buildroot-config bconfig buildroot-make bmake"
pre_build_hook()
{
	check_config RK_ROOTFS || false

	case "$1" in
		buildroot-make | bmake)
			check_config RK_BUILDROOT || false

			shift
			"$RK_SCRIPTS_DIR/mk-buildroot.sh" \
				$RK_BUILDROOT_CFG make "$@"
			finish_build buildroot-make "$@"
			;;
		buildroot-config | bconfig)
			BUILDROOT_BOARD="${2:-"$RK_BUILDROOT_CFG"}"
			[ "$BUILDROOT_BOARD" ] || return 0

			TEMP_DIR=$(mktemp -d)
			unset BUILDROOT_OUTPUT_DIR
			make -C "$RK_SDK_DIR/buildroot" O="$TEMP_DIR" \
				"${BUILDROOT_BOARD}_defconfig" menuconfig
			"$RK_SDK_DIR/buildroot/scripts/update_defconfig.sh" \
				"$BUILDROOT_BOARD" "$TEMP_DIR"
			rm -rf "$TEMP_DIR"

			finish_build "$@"
			;;
	esac
}

BUILD_CMDS="rootfs buildroot debian ubuntu yocto"
build_hook()
{
	check_config RK_ROOTFS || false

	if [ -z "$1" -o "$1" = rootfs ]; then
		ROOTFS=${RK_ROOTFS_SYSTEM:-buildroot}
	else
		ROOTFS=$1
	fi

	ROOTFS_IMG=rootfs.${RK_ROOTFS_TYPE}
	ROOTFS_DIR="$RK_OUTDIR/$ROOTFS"
	IMAGE_DIR="$ROOTFS_DIR/images"

	message "=========================================="
	message "          Start building rootfs($ROOTFS)"
	message "=========================================="

	case "$ROOTFS" in
		yocto | debian | ubuntu | buildroot) ;;
		*) usage ;;
	esac

	rm -rf "$ROOTFS_DIR" "$RK_OUTDIR/rootfs"
	mkdir -p "$IMAGE_DIR"
	ln -rsf "$ROOTFS_DIR" "$RK_OUTDIR/rootfs"

	touch "$ROOTFS_DIR/.stamp_build_start"
	case "$ROOTFS" in
		yocto) build_yocto "$IMAGE_DIR" ;;
		debian) build_debian "$IMAGE_DIR" ;;
		ubuntu) build_ubuntu "$IMAGE_DIR" ;;
		buildroot) build_buildroot "$IMAGE_DIR" ;;
	esac
	touch "$ROOTFS_DIR/.stamp_build_finish"

	if [ ! -f "$IMAGE_DIR/$ROOTFS_IMG" ]; then
		error "There's no $ROOTFS_IMG generated..."
		exit 1
	fi

	if [ "$RK_ROOTFS_INITRD" ]; then
		"$RK_SCRIPTS_DIR/mk-ramboot.sh" "$ROOTFS_DIR" \
			"$IMAGE_DIR/$ROOTFS_IMG" "$RK_BOOT_FIT_ITS"
		ln -rsf "$ROOTFS_DIR/ramboot.img" "$RK_FIRMWARE_DIR/boot.img"
	elif [ "$RK_SECURITY_CHECK_SYSTEM_ENCRYPTION" ] || \
	     [ "$RK_SECURITY_CHECK_SYSTEM_VERITY" ] || \
	     [ "$RK_SECURITY_CHECK_SYSTEM_ENCRYPTION_BY_OPENSSL" ]; then
		if [ "$RK_ROOTFS_TYPE" == "ubi" ]; then
			ln -rsf "${RK_OUTDIR}/security/security-system.ubi" \
				"$RK_FIRMWARE_DIR/rootfs.img"
		else
			ln -rsf "$IMAGE_DIR/security_system.img" \
				"$RK_FIRMWARE_DIR/rootfs.img"
		fi



	else
		ln -rsf "$IMAGE_DIR/$ROOTFS_IMG" "$RK_FIRMWARE_DIR/rootfs.img"
	fi

	bash "$RK_SCRIPTS_DIR/armsom-artifacts" record rootfs
	finish_build build_rootfs "$@"
}

POST_BUILD_CMDS="buildroot-sdk bsdk"
post_build_hook()
{
	check_config RK_ROOTFS || false

	build_hook buildroot
	pre_build_hook bmake sdk

	BUILDROOT_SDK_TARBALL="$RK_OUTDIR/buildroot/buildroot-sdk.tar.gz"
	ln -rsf "$RK_OUTDIR/buildroot/images/"*sdk-buildroot.tar.gz \
		"$BUILDROOT_SDK_TARBALL"

	message "Generated buildroot SDK tarball at: $BUILDROOT_SDK_TARBALL"

	finish_build "$@"
}

source "${RK_BUILD_HELPER:-$(dirname "$(realpath "$0")")/build-helper}"

case "${1:-rootfs}" in
	buildroot-config | bconfig | buildroot-make | bmake) pre_build_hook "$@" ;;
	buildroot-sdk | bsdk) post_build_hook "$@" ;;
	buildroot | debian | ubuntu | yocto) init_hook "$@" ;&
	*) build_hook "$@" ;;
esac
