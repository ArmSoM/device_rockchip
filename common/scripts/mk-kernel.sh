#!/bin/bash -e

KERNELS=$(
	for tree in kernel-[0-9]*; do
		if [ -d "$tree" ]; then
			printf '%s\n' "$tree"
		fi
	done
)

do_make_kernel_config()
{
	KERNEL_CONFIGS_DIR="$RK_SDK_DIR/kernel/arch/$RK_KERNEL_ARCH/configs"
	KERNEL_CFG="$1"
	shift
	KERNEL_CFG_FRAGMENTS="$*"

	if [ "$RK_CHIP" = "$RK_CHIP_FAMILY" ]; then
		POSSIBLE_FRAGMENTS="$RK_CHIP"
	elif echo "$RK_CHIP" | grep -qE "[0-9][a-z]$"; then
		POSSIBLE_FRAGMENTS="$RK_CHIP_FAMILY ${RK_CHIP%[a-z]} $RK_CHIP"
	else
		POSSIBLE_FRAGMENTS="$RK_CHIP_FAMILY $RK_CHIP"
	fi

	POSSIBLE_FRAGMENTS="$(echo "$POSSIBLE_FRAGMENTS" | xargs -n 1 | uniq | \
		sed "s/\(.*\)/\1.config \1_linux.config/")"

	unset BASIC_CFG_FRAGMENTS
	for cfg in $POSSIBLE_FRAGMENTS; do
		[ -r "$KERNEL_CONFIGS_DIR/$cfg" ] || continue

		message "# Found kernel's basic config fragment: $cfg"
		BASIC_CFG_FRAGMENTS="$BASIC_CFG_FRAGMENTS $cfg"
	done

	if [ -z "$RK_KERNEL_CFG_FRAGMENTS_BASIC" ]; then
		unset BASIC_CFG_FRAGMENTS
	fi

	run_command $KMAKE $KERNEL_CFG $BASIC_CFG_FRAGMENTS $KERNEL_CFG_FRAGMENTS
}

# The two maintained distros share the same desktop and server defaults.
sdk_console_supported()
{
	case "${RK_ROOTFS_SYSTEM:-}" in
		debian) [ "${RK_DEBIAN_NUMBER:-}" = debian12 ] ;;
		ubuntu) [ "${RK_UBUNTU_NUMBER:-}" = ubuntu22.04 ] ;;
		*) return 1 ;;
	esac
}

server_console_required()
{
	[[ ${RK_ROOTFS_TARGET:-} == server ]] && sdk_console_supported
}

check_server_console_config()
{
	local config=$1 option
	for option in VT VT_CONSOLE FB DRM_FBDEV_EMULATION FRAMEBUFFER_CONSOLE; do
		grep -qx "CONFIG_${option}=y" <<< "$config" || {
			fatal "Server HDMI console requires CONFIG_${option}=y; rebuild the kernel DEB"
			return 1
		}
	done
}

make_kernel_config()
{
	do_make_kernel_config "$RK_KERNEL_CFG" "$RK_KERNEL_CFG_FRAGMENTS" || return 1
	if server_console_required; then
		run_command "$RK_SDK_DIR/kernel/scripts/config" \
			--file "$RK_SDK_DIR/kernel/.config" \
			--enable VT --enable VT_CONSOLE --enable FB \
			--enable DRM_FBDEV_EMULATION --enable FRAMEBUFFER_CONSOLE \
			--disable FRAMEBUFFER_CONSOLE_DEFERRED_TAKEOVER || return 1
		run_command $KMAKE olddefconfig || return 1
		if [ -z "$DRY_RUN" ]; then
			check_server_console_config "$(cat "$RK_SDK_DIR/kernel/.config")" || return 1
		fi
	fi
}

make_recovery_kernel_config()
{
	do_make_kernel_config "${RK_KERNEL_RECOVERY_CFG:-$RK_KERNEL_CFG}" \
		"${RK_KERNEL_RECOVERY_CFG_FRAGMENTS:-$RK_KERNEL_CFG_FRAGMENTS}"
}

do_build_kerneldeb()
{
	[[ -n $RK_SDK_DIR && $PWD == "$RK_SDK_DIR" ]] || return 1
	[[ -z $DRY_RUN ]] || { notice "Would generate kernel packages"; return 0; }
	local -a kmake
	read -r -a kmake <<< "${KMAKE:?}" || return 1
	rm -f -- linux-*.buildinfo linux-*.changes || return 1
	rm -f -- linux-headers-*.deb linux-image-*.deb linux-libc-dev*.deb || return 1
	run_command "${kmake[@]}" "ARMSOM_LOG_ARGS=$1" bindeb-pkg
}

# Only SDK rootfs images with the matching boot_init.sh support shared logos.
extboot_uses_sdk_init()
{
	local prefix soc=${RK_ROOTFS_SOC:-$RK_CHIP}
	case "$RK_ROOTFS_SYSTEM" in
		debian) [ "$RK_DEBIAN_NUMBER" = debian12 ] || return 1; prefix=linaro ;;
		ubuntu) [ "$RK_UBUNTU_NUMBER" = ubuntu22.04 ] || return 1; prefix=ubuntu ;;
		*) return 1 ;;
	esac
	# Match the RK3588S alias accepted by mk-rootfs.sh.
	[ "${RK_ROOTFS_IMAGE/-rk3588s-/-rk3588-}" = "$prefix-${soc/rk3588s/rk3588}-$RK_ROOTFS_TARGET-rootfs.img" ]
}

# boot_init.sh moves both DEBs off /boot before installing the same payload
# that was extracted here. New packages declare their full unpacking budget.
check_extboot_space()
{
	local image=$1 largest=$2 kernel=$3 headers=$4 available required inodes free_inodes
	required=$(dpkg-deb -f "$kernel" Armsom-Boot-Bytes) || return 1
	inodes=$(dpkg-deb -f "$kernel" Armsom-Boot-Inodes) || return 1
	if [[ -z $required && -z $inodes ]]; then
		# Legacy packages lack generated control fields.
		required=$((largest + 8 * 1024 * 1024))
		inodes=1
	elif [[ ! $required =~ ^[1-9][0-9]*$ || ! $inodes =~ ^[1-9][0-9]*$ ]]; then
		fatal "Invalid kernel package boot budget"
		return 1
	fi
	# ext2 reports free space in filesystem blocks, inode Blockcount in sectors.
	local space
	space=$(set -o pipefail
		printf 'stats\nstat /kerneldeb/%s\nstat /kerneldeb/%s\n' "${kernel##*/}" "${headers##*/}" |
			LC_ALL=C debugfs -f - "$image" |
			awk '
				/^Free blocks:/           { free = $3 }
				/^Free inodes:/           { inodes = $3 }
				/^Reserved block count:/  { reserved = $4 }
				/^Block size:/            { size = $3 }
				$1 == "Links:" && $2 == 1 && $3 == "Blockcount:" { sectors += $4; packages++ }
				END {
					if (free == "" || reserved == "" || !size || !inodes || packages != 2)
						exit 1
					printf "%.0f %d\n", (free - reserved) * size + sectors * 512, inodes
				}') || {
		fatal "Cannot read extboot filesystem or kernel package allocation"
		return 1
	}
	read -r available free_inodes <<< "$space"
	if (( free_inodes < inodes )); then
		fatal "Insufficient boot inodes: $free_inodes available, $inodes required"
		return 1
	fi
	if [ "$available" -lt "$required" ]; then
		fatal "Insufficient /boot space after moving kernel packages: $available bytes available, $required required"
		return 1
	fi
}

check_kernel_debs()
{
	local version arch name headers_version headers_arch
	[[ -s $1 && -s $2 ]] || return 1
	name=$(dpkg-deb -f "$1" Package) || return 1
	[[ $name == "linux-image-$3" ]] || return 1
	name=$(dpkg-deb -f "$2" Package) || return 1
	[[ $name == "linux-headers-$3" ]] || return 1
	version=$(dpkg-deb -f "$1" Version) || return 1
	headers_version=$(dpkg-deb -f "$2" Version) || return 1
	arch=$(dpkg-deb -f "$1" Architecture) || return 1
	headers_arch=$(dpkg-deb -f "$2" Architecture) || return 1
	[[ -n $version && $version == "$headers_version" && -n $arch && $arch == "$headers_arch" ]] || return 1
	[[ $RK_KERNEL_ARCH != arm64 || $arch == arm64 ]]
}

do_build_extboot()
{
	local packaged_kernel="" headers layout rootdev=/dev/mmcblk0p3 initrd_policy=optional
	local log_args=$1 menu console_args='earlyprintk console=ttyFIQ0 console=tty1 consoleblank=0 loglevel=7'
	if [[ -n $log_args ]]; then
		console_args="console=ttyFIQ0 console=tty1 consoleblank=0 $log_args"
	fi
	[[ -z $DRY_RUN ]] || { notice "Would stage and check extboot.img"; return 0; }
	if [[ $RK_KERNEL_DTS_NAME == rk*-armsom-* ]]; then
		layout=$(bash "$RK_DATA_DIR/armsom-init/boards.sh" layout "$RK_KERNEL_DTS_NAME") || return 1
		read -r rootdev initrd_policy <<< "$layout"
		# Follow the boot device only where MMC aliases match U-Boot.
		if [[ $RK_CHIP_FAMILY == rk3576 || $RK_CHIP_FAMILY == rk3588 ]]; then
			rootdev="/dev/mmcblk\${devnum}p${rootdev##*p}"
		fi
	fi
	if [ "$RK_ROOTFS_SYSTEM" = ubuntu ] || [ "$RK_ROOTFS_SYSTEM" = debian ]; then
		local release
		release=$(cat "$RK_SDK_DIR/kernel/include/config/kernel.release") || return 1
		[[ -n $release ]] || return 1
		local packages=("$RK_SDK_DIR"/linux-image-"$release"_*.deb)
		local header_packages=("$RK_SDK_DIR"/linux-headers-"$release"_*.deb)
		if [[ ${#packages[@]} != 1 || ${#header_packages[@]} != 1 ]]; then
			fatal "Expected a unique image and headers package for $release"
			return 1
		fi
		packaged_kernel=${packages[0]}
		headers=${header_packages[0]}
		check_kernel_debs "$packaged_kernel" "$headers" "$release" || {
			fatal "Missing or mismatched kernel image/headers for $release"
			return 1
		}
	else
		run_command $KMAKE "$RK_KERNEL_DTS_NAME.img"
		run_command $KMAKE dtbs
	fi

	KERNEL_VER=$(cat $RK_SDK_DIR/kernel/include/config/kernel.release)
	KERNEL_MAIN_VER=$(echo "${KERNEL_VER}" | cut -d'.' -f1,2)
	if server_console_required; then
		# A cached desktop DEB must not silently undo the server kernel config.
		local packaged_config
		packaged_config=$(set -o pipefail; dpkg-deb --fsys-tarfile "$packaged_kernel" |
			tar -xOf - "./boot/config-$KERNEL_VER") || {
			fatal "Cannot read server kernel package config; rebuild the kernel DEB"
			return 1
		}
		check_server_console_config "$packaged_config" || return 1
	fi
	EXTBOOT_IMG=${RK_SDK_DIR}/kernel/extboot.img
	EXTBOOT_DIR=${RK_SDK_DIR}/kernel/extboot
	EXTBOOT_DTB_DIR=${EXTBOOT_DIR}/dtb/

	UENV_DIR=$RK_CHIP_FAMILY

	local kernel_dir
	kernel_dir=$(realpath -e "$RK_SDK_DIR/kernel") || return 1
	[[ $kernel_dir == "$RK_SDK_DIR"/kernel-* || $kernel_dir == "$RK_SDK_DIR/kernel" ]] || return 1
	rm -rf -- "$EXTBOOT_DIR"
	mkdir -p "$EXTBOOT_DTB_DIR"
	mkdir -p $EXTBOOT_DIR/{uEnv,kerneldeb,extlinux}

	echo -e "label kernel-$KERNEL_VER" >> $EXTBOOT_DIR/extlinux/extlinux.conf
	echo -e "\tkernel /Image-$KERNEL_VER" >> $EXTBOOT_DIR/extlinux/extlinux.conf
	echo -e "\tdevicetreedir /" >> $EXTBOOT_DIR/extlinux/extlinux.conf
	echo -e "\tappend  root=$rootdev $console_args rootwait rw rootfstype=ext4 cgroup_enable=cpuset cgroup_memory=1 cgroup_enable=memory swapaccount=1 switolb=1 coherent_pool=1m" >> "$EXTBOOT_DIR/extlinux/extlinux.conf"

	if [ -n "$packaged_kernel" ]; then
		# Use the package as the sole source of its kernel, DTBs and menus.
		(set -o pipefail; dpkg-deb --fsys-tarfile "$packaged_kernel" |
			tar -xf - -C "$EXTBOOT_DIR" --strip-components=2 ./boot) || {
			fatal "Cannot extract boot files from $packaged_kernel"
			return 1
		}
		# A cached DEB must match. Editing extracted menus breaks first-boot checksums.
		if [[ -n $log_args ]]; then
			for menu in "$EXTBOOT_DIR"/uEnv/uEnv*.txt; do
				awk -F '[ "]+' -v want="$log_args" '
					/^cmdline=/ {
						n++
						for (i = 2; i <= NF; i++)
							if ($i ~ /^(earlyprintk|quiet|debug|ignore_loglevel|loglevel)(=|$)/)
								args = args " " $i
					}
					END { exit !(n == 1 && args == " " want) }
				' "$menu" || { fatal "Expected $log_args in $menu, rebuild the kernel DEB"; return 1; }
			done
		fi
		if [[ ! -s $EXTBOOT_DIR/Image-$KERNEL_VER ]]; then
			fatal "Kernel DEB has no expected boot image"
			return 1
		fi
	else
		cp "$RK_SDK_DIR/$RK_KERNEL_IMG" "$EXTBOOT_DIR/Image-$KERNEL_VER"
		run_command $KMAKE dtbs_install "INSTALL_DTBS_PATH=$EXTBOOT_DTB_DIR"
		if [ -d "$EXTBOOT_DTB_DIR/rockchip" ]; then
			mv "$EXTBOOT_DTB_DIR"/rockchip/* "$EXTBOOT_DTB_DIR/"
			rmdir "$EXTBOOT_DTB_DIR/rockchip"
		fi
		cp "${RK_SDK_DIR}/${RK_KERNEL_DTS_DIR}/uEnv/"uEnv*.txt "$EXTBOOT_DIR/uEnv"
		cp "${RK_SDK_DIR}/${RK_KERNEL_DTS_DIR}/uEnv/$UENV_DIR/"*.txt "$EXTBOOT_DIR/uEnv"
		sed -i "s/^uname_r=.*/uname_r=${KERNEL_VER}/" "$EXTBOOT_DIR/uEnv/"uEnv*.txt
		sed -i "/^uname_r=.*/a initrd=initrd-${KERNEL_MAIN_VER}" "$EXTBOOT_DIR/uEnv/"uEnv*.txt
		if [ "$RK_ROOTFS_SYSTEM" = buildroot ]; then
			sed -i '/^cmdline=/s/console=tty1 *//g' "$EXTBOOT_DIR/uEnv/"uEnv*.txt
		fi
		cp "${RK_SDK_DIR}/${RK_KERNEL_DTS_DIR}/uEnv/boot.cmd" "$EXTBOOT_DIR/"
	fi

	# The package serves the whole platform. Select the carrier for this image.
	if [[ "$RK_KERNEL_DTS_NAME" = rk*-armsom-* ]]; then
		local board_menu="uEnv${RK_KERNEL_DTS_NAME#*-}.txt"
		if [ -f "$EXTBOOT_DIR/uEnv/$board_menu" ]; then
			ln -sfn "$board_menu" "$EXTBOOT_DIR/uEnv/uEnv.txt"
		else
			fatal "Missing board menu $board_menu in boot files for $RK_KERNEL_DTS_NAME"
			return 1
		fi
	fi
	# A shared package leaves the active selector to the image or the machine.
	if [ ! -e "$EXTBOOT_DIR/uEnv/uEnv.txt" ] && [ -f "$EXTBOOT_DIR/uEnv/uEnvArmsom.txt" ]; then
		ln -sfn uEnvArmsom.txt "$EXTBOOT_DIR/uEnv/uEnv.txt"
	fi
	cp "$EXTBOOT_DTB_DIR/${RK_KERNEL_DTS_NAME}.dtb" "$EXTBOOT_DIR/rk-kernel.dtb" || return 1
	if [[ $RK_KERNEL_DTS_NAME == rk*-armsom-* ]] && extboot_uses_sdk_init; then
		bash "$RK_SCRIPTS_DIR/armsom-check-overlays" --boot "$EXTBOOT_DIR" || return 1
	fi

	local initrd="$RK_SDK_DIR/armsom-initrd/$RK_KERNEL_ARCH/initrd-$KERNEL_MAIN_VER"
	if [[ $initrd_policy == required ]]; then
		[[ -s $initrd ]] || { fatal "Missing required $initrd"; return 1; }
		cp -- "$initrd" "$EXTBOOT_DIR/initrd-$KERNEL_MAIN_VER" || return 1
		printf '\ninitrd_file=initrd-%s\ninitrd_required=1\n' "$KERNEL_MAIN_VER" >> "$EXTBOOT_DIR/uEnv/uEnv.txt"
	elif [[ $initrd_policy == optional && -s $initrd ]]; then
		# Preserve current optional payload and boot behavior. This is a legacy
		# uImage, not a raw ramdisk to force into booti without board testing.
		cp -- "$initrd" "$EXTBOOT_DIR/initrd-$KERNEL_MAIN_VER" || return 1
	fi

	# Keep the DEB's script byte-identical. Repacking it changes the
	# mkimage timestamp and CRC even if boot.cmd has not changed.
	if [[ -e $EXTBOOT_DIR/boot.cmd && ( -z $packaged_kernel || ! -s $EXTBOOT_DIR/boot.scr ) ]]; then
		mkimage -T script -C none -d $EXTBOOT_DIR/boot.cmd $EXTBOOT_DIR/boot.scr
	fi

	if [ -z "$packaged_kernel" ]; then
		cp "$RK_SDK_DIR/kernel/.config" "$EXTBOOT_DIR/config-$KERNEL_VER"
		cp "$RK_SDK_DIR/kernel/System.map" "$EXTBOOT_DIR/System.map-$KERNEL_VER"
	fi
	local largest="" mkfs_opts=()
	if extboot_uses_sdk_init; then
		mkfs_opts=(-m 1)
		largest=$(set -o pipefail; find "$EXTBOOT_DIR" -type f -printf '%s\n' |
			awk '$1 > max { max = $1 } END { if (!max) exit 1; print max }') || return 1
	fi

	# Link only the staged copies. Keep both filenames for U-Boot.
	cp "$RK_SDK_DIR/kernel/logo_kernel.bmp" "$EXTBOOT_DIR/" || return 1
	if [ -n "$largest" ] && cmp -s "$RK_SDK_DIR/kernel/logo.bmp" "$EXTBOOT_DIR/logo_kernel.bmp"; then
		ln -f "$EXTBOOT_DIR/logo_kernel.bmp" "$EXTBOOT_DIR/logo.bmp" || return 1
	else
		cp "$RK_SDK_DIR/kernel/logo.bmp" "$EXTBOOT_DIR/" || return 1
	fi

	if [ -n "$packaged_kernel" ]; then
		cp -- "$packaged_kernel" "$headers" "$EXTBOOT_DIR/kerneldeb/" || return 1
		if extboot_uses_sdk_init; then
			(
				. "$RK_DATA_DIR/armsom-init/first-boot-match.sh" || exit 1
				first_boot_pair_digest "$EXTBOOT_DIR/kerneldeb"
			) > "$EXTBOOT_DIR/kerneldeb/armsom.sha256" || return 1
		fi
	fi

	# Only publish a boot image that passed the first-boot space check.
	(
		tmp=$(mktemp "$EXTBOOT_IMG.tmp.XXXXXX") || exit 1
		trap 'rm -f -- "$tmp"' EXIT
		truncate -s 128M "$tmp" || exit 1
		fakeroot mkfs.ext2 -F -L boot "${mkfs_opts[@]}" -d "$EXTBOOT_DIR" "$tmp" || exit 1
		if [ -n "$largest" ]; then
			check_extboot_space "$tmp" "$largest" "$packaged_kernel" "$headers" || exit 1
		fi
		chmod 0644 "$tmp" && mv -fT -- "$tmp" "$EXTBOOT_IMG"
	) || return 1

	run_command ln -rsf "$RK_SDK_DIR/kernel/extboot.img" \
		"$RK_FIRMWARE_DIR/boot.img" || return 1
	bash "$RK_SCRIPTS_DIR/armsom-artifacts" record kernel
}

do_build()
{
	check_config RK_KERNEL RK_KERNEL_CFG || false

	if [ "$DRY_RUN" ]; then
		notice "Commands of building $1:"
	else
		message "=========================================="
		message "          Start building $1"
		message "=========================================="
	fi

	local log_args=""
	if [[ $RK_KERNEL_EXTBOOT == y && $RK_KERNEL_DTS_NAME == rk*-armsom-* &&
		$RK_KERNEL_VERSION == 6.1 ]] && sdk_console_supported; then
		case "$RK_ROOTFS_TARGET" in
			gnome | xfce) log_args='quiet loglevel=4' ;;
			server) log_args='loglevel=5' ;;
			*) fatal "Unknown rootfs target: $RK_ROOTFS_TARGET"; return 1 ;;
		esac
	fi

	make_kernel_config

	if [ -z "$DRY_RUN" ]; then
		"$RK_SCRIPTS_DIR/check-kernel.sh"
	fi

	case "$1" in
		kernel-config | kconfig)
			KERNEL_CONFIG_DIR="kernel/arch/$RK_KERNEL_ARCH/configs"
			run_command $KMAKE menuconfig
			run_command $KMAKE savedefconfig
			run_command mv kernel/defconfig \
				"$KERNEL_CONFIG_DIR/$RK_KERNEL_CFG"
			;;
		kernel-modules | modules)
			MOD_DIR="${2:-$RK_OUTDIR/kernel-modules}"
			run_command $KMAKE modules
			run_command $KMAKE modules_install \
				INSTALL_MOD_PATH="$MOD_DIR"
			run_command find "$MOD_DIR/lib/modules/" -type l -delete
			;;
		kerneldeb)
			do_build_kerneldeb "$log_args"
			;;
		extboot)
			do_build_extboot "$log_args"
			;;
		kernel*)
			if [ "$RK_KERNEL_EXTBOOT" = "y" ]; then
				notice "build kerneldeb and extboot"
				if [ "${RK_ROOTFS_SYSTEM:-}" = "ubuntu" ] || [ "${RK_ROOTFS_SYSTEM:-}" = "debian" ]; then
					[ "${KERNELDEB_NO_BUILD:-}" = "y" ] || do_build_kerneldeb "$log_args" || return 1
				fi
				do_build_extboot "$log_args"
			else
				run_command $KMAKE "$RK_KERNEL_DTS_NAME.img"

				# The FIT image for initrd would be packed in rootfs stage
				if [ -n "$RK_BOOT_FIT_ITS" ] && \
					[ -z "$RK_ROOTFS_INITRD" ]; then
					run_command "$RK_SCRIPTS_DIR/mk-fitimage.sh" \
						"kernel/$RK_BOOT_IMG" \
						"$RK_BOOT_FIT_ITS" \
						"$RK_KERNEL_IMG" "$RK_KERNEL_DTB" \
						"kernel/resource.img"
				fi

				if [ "$RK_SECURITY" ] && [ -z "$RK_SECURITY_REMOTE_SIGN" ]; then
					if [ "$RK_SECURITY_CHECK_BASE" ]; then
						run_command \
							"$RK_SCRIPTS_DIR/mk-security.sh" \
							sign boot "kernel/$RK_BOOT_IMG" \
							$RK_FIRMWARE_DIR/
					fi
				else
					run_command ln -rsf "kernel/$RK_BOOT_IMG" \
						"$RK_FIRMWARE_DIR/boot.img"
				fi

				[ -z "$DRY_RUN" ] || return 0

				"$RK_SCRIPTS_DIR/check-kernel-dtb.sh"
				"$RK_SCRIPTS_DIR/check-power-domain.sh"
				"$RK_SCRIPTS_DIR/check-security.sh" kernel dts
			
			fi		
				;;
	esac
}

build_recovery_kernel()
{
	check_config RK_KERNEL || false

	if [ "$DRY_RUN" ]; then
		notice "Commands of building $1:"
	else
		message "=========================================="
		message "          Start building $1"
		message "=========================================="
	fi

	KERNEL_DIR="$RK_SDK_DIR/kernel"
	RECOVERY_KERNEL_DIR="$RK_OUTDIR/recovery-kernel"
	RECOVERY_KERNEL_IMG="${RK_KERNEL_IMG#kernel/}"
	RECOVERY_KERNEL_DTB="${RK_KERNEL_DTS_DIR#kernel/}/${RK_KERNEL_RECOVERY_DTS_NAME:-$RK_KERNEL_DTS_NAME}.dtb"
	RECOVERY_KERNEL_DTB_TARGET="${RECOVERY_KERNEL_DTB##*/boot/dts/}"

	if [ -z "$RK_KERNEL_RECOVERY_CFG" ] && \
		[ -z "$RK_KERNEL_RECOVERY_CFG_FRAGMENTS" ] && \
		[ -z "$RK_KERNEL_RECOVERY_DTS_NAME" ] && \
		[ -z "$RK_KERNEL_RECOVERY_LOGO" ] && \
		[ -z "$RK_KERNEL_RECOVERY_LOGO_KERNEL" ]; then
		run_command rm -rf "$RECOVERY_KERNEL_DIR"
		run_command ln -rsf "$KERNEL_DIR" "$RECOVERY_KERNEL_DIR"
		run_command cd "$RECOVERY_KERNEL_DIR"

		make_kernel_config
		run_command $KMAKE "$(basename "$RECOVERY_KERNEL_IMG")"
		run_command $KMAKE "$RECOVERY_KERNEL_DTB_TARGET"
	else
		if [ ! -d "$RECOVERY_KERNEL_DIR" ] || \
			[ -L "$RECOVERY_KERNEL_DIR" ]; then
			run_command rm -rf "$RECOVERY_KERNEL_DIR"
			run_command mkdir -p "$RECOVERY_KERNEL_DIR"
		fi

		LOADER_LOGO="${RK_KERNEL_RECOVERY_LOGO:-logo.bmp}"
		KERNEL_LOGO="${RK_KERNEL_RECOVERY_LOGO_KERNEL:-logo_kernel.bmp}"

		run_command cd "$RECOVERY_KERNEL_DIR"
		run_command ln -rsf "$KERNEL_DIR/.git" .
		run_command ln -rsf "$KERNEL_DIR/$LOADER_LOGO" logo.bmp
		run_command ln -rsf "$KERNEL_DIR/$KERNEL_LOGO" logo_kernel.bmp
		run_command mkdir -p scripts
		run_command ln -rsf "$KERNEL_DIR/scripts/resource_tool" scripts/

		# HACK: Based on kernel/Makefile's MRPROPER_FILES
		run_command tar cf "$RK_OUTDIR/kernel.tar" \
			--remove-files --ignore-failed-read \
			"$KERNEL_DIR/.config" "$KERNEL_DIR/.config.old" \
			"$KERNEL_DIR/include/config" \
			"$KERNEL_DIR/include/generated" \
			"$KERNEL_DIR/arch/$RK_KERNEL_ARCH/include/generated" \
			"$KERNEL_DIR/Module.symvers"


		KMAKE="$KMAKE O=$RECOVERY_KERNEL_DIR"
		make_recovery_kernel_config
		run_command $KMAKE "$(basename "$RECOVERY_KERNEL_IMG")"
		run_command $KMAKE "$RECOVERY_KERNEL_DTB_TARGET"

		run_command tar xf "$RK_OUTDIR/kernel.tar" -C /
		run_command rm -f "$RK_OUTDIR/kernel.tar"
	fi

	run_command ln -rsf "$RECOVERY_KERNEL_IMG" \
		"$RK_OUTDIR/recovery-kernel.img"
	run_command ln -rsf "$RECOVERY_KERNEL_DTB" \
		"$RK_OUTDIR/recovery-kernel.dtb"
	run_command scripts/resource_tool "$RECOVERY_KERNEL_DTB" \
		logo.bmp logo_kernel.bmp
	run_command ln -rsf resource.img "$RK_OUTDIR/recovery-resource.img"
}

pack_linux_headers()
{
	case "${1:-host}" in
		host)
			case "$(uname -m)" in
				x86_64) KBUILD_ARCH=amd64 ;;
				i686|i386) KBUILD_ARCH=i386 ;;
				arm64|aarch64) KBUILD_ARCH=aarch64 ;;
				arm32|armhf) KBUILD_ARCH=armhf ;;
				*)
					warning "Unknown host arch: $(uname -m)!"
					return 0 ;;
			esac

			KBUILD_DIR="$RK_SDK_DIR/kernel"
			;;
		aarch64|armhf)
			KBUILD_ARCH=$1
			KBUILD_DIR="$RK_KBUILD_DIR/$KBUILD_ARCH/linux-kbuild-$RK_KERNEL_VERSION_RAW"
			;;
		*) return 0 ;;
	esac
	HEADERS_OUTDIR="$RK_OUTDIR/linux-headers"
	HEADERS_TAR="$HEADERS_OUTDIR/linux-headers-$KBUILD_ARCH.tar"
	HEADERS_KBUILD_DIR="$HEADERS_OUTDIR/linux-kbuild-$KBUILD_ARCH"
	HEADERS_PACK_SCRIPT="$(mktemp)"

	if [ "$DRY_RUN" ]; then
		notice "Commands of packing linux-headers-$KBUILD_ARCH:"
	else
		message "=========================================="
		message "          Start packing linux-headers-$KBUILD_ARCH"
		message "=========================================="
	fi

	run_command mkdir -p "$HEADERS_OUTDIR"
	run_command rm -rf "$HEADERS_KBUILD_DIR" "$HEADERS_TAR"*
	run_command ln -rsf "$KBUILD_DIR" "$HEADERS_KBUILD_DIR"

	cat << EOF > "$HEADERS_PACK_SCRIPT"
	{
		# Based on kernel/scripts/package/builddeb (6.1)
		find . arch/$RK_KERNEL_ARCH -maxdepth 1 -name Makefile\*
		find include scripts -type f -o -type l
		find arch/$RK_KERNEL_ARCH -name module.lds -o -name Kbuild.platforms -o -name Platform
		find \$(find arch/$RK_KERNEL_ARCH -name include -o -name scripts -type d) -type f
		find arch/$RK_KERNEL_ARCH/include Module.symvers include scripts -type f
		echo .config
	} | tar --no-recursion --ignore-failed-read -T - -cf "$HEADERS_TAR"

	# Pack kbuild
	tar -rf "$HEADERS_TAR" -C "$HEADERS_KBUILD_DIR" scripts/ tools/
EOF

	run_command cd "$RK_SDK_DIR/kernel"
	cat "$HEADERS_PACK_SCRIPT"
	if [ -z "$DRY_RUN" ]; then
		. "$HEADERS_PACK_SCRIPT"
	fi
	run_command cd "$RK_SDK_DIR"
	rm -f "$HEADERS_PACK_SCRIPT"

	[ -z "$DRY_RUN" ] || return 0

	# Packing .deb package
	KERNELRELEASE="$($KMAKE --no-print-directory kernelrelease)"
	TEMP_DIR="$(mktemp -d)"
	DEBIAN_ARCH="${KBUILD_ARCH/aarch64/arm64}"
	DEBIAN_PKG="linux-headers-${RK_KERNEL_VERSION_RAW}-$RK_KERNEL_ARCH"
	KERNEL_HEADERS_DIR="/usr/src/linux-headers-$KERNELRELEASE"
	DEBIAN_DIR="$TEMP_DIR/${DEBIAN_PKG}_$DEBIAN_ARCH"
	DEBIAN_HEADERS_DIR="$DEBIAN_DIR/$KERNEL_HEADERS_DIR"
	DEBIAN_DEB="$DEBIAN_DIR.deb"
	DEBIAN_CONTROL="$DEBIAN_DIR/DEBIAN/control"

	message "Unpacking $HEADERS_TAR ..."

	mkdir -p "$DEBIAN_HEADERS_DIR"
	tar xf "$HEADERS_TAR" -C "$DEBIAN_HEADERS_DIR"

	KERNEL_MODULES_DIR="/lib/modules/$KERNELRELEASE"

	mkdir -p "$DEBIAN_DIR/$KERNEL_MODULES_DIR"
	ln -sf "$KERNEL_HEADERS_DIR" "$DEBIAN_DIR/$KERNEL_MODULES_DIR/build"
	ln -sf "$KERNEL_HEADERS_DIR" "$DEBIAN_DIR/$KERNEL_MODULES_DIR/source"

	mkdir -p "$(dirname "$DEBIAN_CONTROL")"
	cat << EOF > "$DEBIAN_CONTROL"
Package: $DEBIAN_PKG
Source: linux-rockchip ($RK_KERNEL_VERSION_RAW)
Version: $RK_KERNEL_VERSION_RAW-rockchip
Architecture: $DEBIAN_ARCH
Section: kernel
Priority: optional
Multi-Arch: foreign
Maintainer: Tao Huang <huangtao@rock-chips.com>
Homepage: https://www.kernel.org/
Description: Kbuild and headers for Rockchip Linux $RK_KERNEL_VERSION_RAW $RK_KERNEL_ARCH configuration
EOF

	message "Debian control file:"
	cat "$DEBIAN_CONTROL"

	message "Packing $(basename "$DEBIAN_DEB")..."
	dpkg-deb -b "$DEBIAN_DIR"
	mv "$DEBIAN_DEB" "$HEADERS_OUTDIR"

	rm -rf "$TEMP_DIR"

	gzip "$HEADERS_TAR"

	finish_build linux-headers-$KBUILD_ARCH
}

# Hooks

usage_hook()
{
	for k in $KERNELS; do
		usage_oneline "${k}[:dry-run]" "build kernel ${k#kernel-}"
	done

	usage_oneline "kernel[:dry-run]" "build kernel"
	usage_oneline "kerneldeb" "tbuild kernel debian package"
	usage_oneline "extboot" "tbuild kernel extboot image"
	usage_oneline "recovery-kernel[:dry-run]" "build kernel for recovery"
	usage_oneline "kernel-modules[:<dst dir>:dry-run]" "build kernel modules"
	usage_oneline "modules[:<dst dir>:dry-run]" "alias of kernel-modules"
	usage_oneline "linux-headers[:<arch>:dry-run]" "build linux-headers"
	usage_oneline "kernel-config[:dry-run]" "modify kernel defconfig"
	usage_oneline "kconfig[:dry-run]" "alias of kernel-config"
	usage_oneline "kernel-make[:<arg1>:<arg2>]" "run kernel make"
	usage_oneline "kmake[:<arg1>:<arg2>]" "alias of kernel-make"
}

clean_hook()
{
	local dir
	dir=$(realpath -e "$RK_SDK_DIR/kernel") || return 1
	[[ -n $RK_SDK_DIR && $PWD == "$RK_SDK_DIR" && ( $dir == "$RK_SDK_DIR"/kernel-* || $dir == "$RK_SDK_DIR/kernel" ) ]] || return 1
	make -C "$dir" distclean

	rm -f -- "$RK_SDK_DIR"/{linux-*.buildinfo,linux-*.changes}
	rm -f -- "$RK_SDK_DIR"/{linux-headers-*.deb,linux-image-*.deb,linux-libc-dev*.deb}
	rm -rf -- "$dir/extboot.img" "$dir/extboot"
	rm -f -- "$dir"/linux-*.deb
	rm -rf "$RK_OUTDIR/recovery-*"
	rm -f "$RK_FIRMWARE_DIR/linux-headers.tar"
	rm -rf "$RK_FIRMWARE_DIR/boot.img"
}

INIT_CMDS="default $KERNELS"
init_hook()
{
	load_config RK_KERNEL_CFG
	check_config RK_KERNEL_CFG &>/dev/null || return 0

	local KERNEL_LAST KERNEL_CURRENT
	KERNEL_LAST=$(cat "$RK_OUTDIR/.kernel" 2>/dev/null || true)
	KERNEL_CURRENT=$(kernel_version) || return 1

	load_config RK_KERNEL_PREFERRED

	# Priority: cmdline > env > last selected > preferred > current symlink
	if echo $1 | grep -q "^kernel-"; then
		export RK_KERNEL_VERSION=${1#kernel-}
		notice "Using kernel version($RK_KERNEL_VERSION) from cmdline"
	elif [ "$RK_KERNEL_VERSION" ]; then
		export RK_KERNEL_VERSION=${RK_KERNEL_VERSION//\"/}
		notice "Using kernel version($RK_KERNEL_VERSION) from environment"
	elif [ "$KERNEL_LAST" ]; then
		export RK_KERNEL_VERSION=$KERNEL_LAST
		notice "Using last kernel version($RK_KERNEL_VERSION)"
	elif [ "$RK_KERNEL_PREFERRED" ]; then
		export RK_KERNEL_VERSION=$RK_KERNEL_PREFERRED
		notice "Using preferred kernel version($RK_KERNEL_VERSION)"
	elif [ "$KERNEL_CURRENT" ]; then
		RK_KERNEL_VERSION=$KERNEL_CURRENT
		notice "Using current kernel version($RK_KERNEL_VERSION)"
	else
		RK_KERNEL_VERSION=5.10
		notice "Fallback to kernel version($RK_KERNEL_VERSION)"
	fi

	# Save the selected version
	# echo "$RK_KERNEL_VERSION" > "$RK_OUTDIR/.kernel"

	[ "$RK_KERNEL_VERSION" != "$KERNEL_CURRENT" ] || return 0

	# Update kernel
	KERNEL_DIR=kernel-$RK_KERNEL_VERSION
	notice "\nSwitching to $KERNEL_DIR"
	if [ ! -d "$KERNEL_DIR" ]; then
		error "$KERNEL_DIR not exist!"
		exit 1
	fi

	[[ $KERNEL_DIR =~ ^kernel-[a-zA-Z0-9._-]+$ && ( ! -e kernel || -L kernel ) ]] || {
		error "Refusing to replace an existing kernel directory"
		return 1
	}
	ln -rsfT -- "$KERNEL_DIR" kernel
}

PRE_BUILD_CMDS="kernel-config kconfig kernel-make kmake"
pre_build_hook()
{
	check_config RK_KERNEL RK_KERNEL_CFG || false
	source "$RK_SCRIPTS_DIR/kernel-helper"

	message "Toolchain for kernel:"
	message "${RK_KERNEL_TOOLCHAIN:-gcc}"
	echo

	case "$1" in
		kernel-make | kmake)
			if [ "$DRY_RUN" ]; then
				notice "Commands of building ${@:-stuff}:"
			else
				message "=========================================="
				message "          Start building $@"
				message "=========================================="
			fi

			shift

			if [ ! -r kernel/.config ]; then
				make_kernel_config
			fi
			run_command $KMAKE "$@"
			;;
		kernel-config | kconfig)
			do_build "$@"
			;;
	esac

	if [ -z "$DRY_RUN" ]; then
		finish_build "$@"
	fi
}

pre_build_hook_dry()
{
	DRY_RUN=1 pre_build_hook "$@"
}

BUILD_CMDS="$KERNELS kernel recovery-kernel kernel-modules modules kerneldeb extboot"
build_hook()
{
	check_config RK_KERNEL RK_KERNEL_CFG || false
	source "$RK_SCRIPTS_DIR/kernel-helper"

	message "Toolchain for kernel:"
	message "${RK_KERNEL_TOOLCHAIN:-gcc}"
	echo

	case "$1" in
		recovery-kernel) build_recovery_kernel "$@" ;;
		kernel-*)
			if [ "$RK_KERNEL_VERSION" != "${1#kernel-}" ] &&
				echo $KERNELS | grep -wq "$1"; then
				warning "Kernel version ${1#kernel-} ignored"
			fi
			;&
		*) do_build "$@" ;;
	esac

	finish_build build_$1
}

build_hook_dry()
{
	bash "$RK_SCRIPTS_DIR/armsom-plan" "$1:dry-run"
}

POST_BUILD_CMDS="linux-headers"
post_build_hook()
{
	[ "$1" = "linux-headers" ] || return 0
	shift

	check_config RK_KERNEL RK_KERNEL_CFG || false
	source "$RK_SCRIPTS_DIR/kernel-helper"

	if [ "$DRY_RUN" ]; then
		notice "Commands of building linux-headers:"
	else
		message "=========================================="
		message "          Start building linux-headers"
		message "=========================================="
	fi

	# Preparing kernel for linux-headers
	make_kernel_config
	run_command $KMAKE Image modules_prepare

	if [ -z "$DRY_RUN" ]; then
		"$RK_SCRIPTS_DIR/check-kernel-headers.sh"
	fi

	if [ "$1" ]; then
		pack_linux_headers "$1"
	else
		pack_linux_headers host
		pack_linux_headers armhf
		[ "$RK_CHIP_ARM32" ] || pack_linux_headers aarch64
	fi

	finish_build linux-headers
}

post_build_hook_dry()
{
	DRY_RUN=1 post_build_hook "$@"
}

source "${RK_BUILD_HELPER:-$(dirname "$(realpath "$0")")/build-helper}"

case "${1:-kernel}" in
	kernel-config | kconfig | kernel-make | kmake) pre_build_hook "$@" ;;
	kernel* | recovery-kernel | modules | extboot)
		init_hook "$@"
		build_hook "${@:-kernel}"
		;;
	linux-headers) post_build_hook "$@" ;;
	*) usage ;;
esac
