#!/bin/bash
# The kernel DTB list also includes carriers without their own SDK defconfig.
# Derive runtime identities from those DTS files, not from product names.
set -euo pipefail
export LC_ALL=C
here=$(dirname "$(realpath "$0")")
sdk=$(realpath "$here/../../../../..")
chips=$sdk/device/rockchip/.chips
dt=$sdk/kernel/arch/arm64/boot/dts/rockchip
fail() { echo "ArmSoM boards: $*" >&2; exit 1; }

declare -A family=() mode=() rootdev=() initrd=() rows=() seen=()
while read -r soc prefixes policy root ramdisk mali variant isp suite extra; do
	[[ -n $soc && $soc != \#* ]] || continue
	[[ $soc =~ ^rk[0-9]+[a-z]?$ && -z $extra && ! -v mode[$soc] ]] || fail "invalid/duplicate family $soc"
	[[ $policy == extboot && $root =~ ^/dev/mmcblk[0-9]+p[0-9]+$ ]] || fail "$soc needs a verified boot layout"
	[[ $ramdisk == optional || $ramdisk == required || $ramdisk == none ]] || fail "$soc: bad initrd policy"
	[[ $mali =~ ^[a-z0-9-]+$ && $variant =~ ^[a-z0-9-]+$ && $isp =~ ^rk[a-z0-9_]+$ && $suite =~ ^[a-z0-9-]+$ ]] ||
		fail "$soc: missing or invalid userspace package selectors"
	mode[$soc]=$policy
	rootdev[$soc]=$root
	initrd[$soc]=$ramdisk
	IFS=, read -ra aliases <<< "$prefixes"
	for prefix in "${aliases[@]}"; do
		[[ $prefix =~ ^rk[0-9]+[a-z]?$ && ! -v family[$prefix] ]] || fail "invalid/duplicate prefix $prefix"
		family[$prefix]=$soc
	done
done < "$here/platforms.tsv"

scan_boards() {
	local name soc menu compat
	local -a names
	# Only direct dtb entries, never execute Makefile or DTS content.
	mapfile -t names < <(sed -nE 's/^[[:space:]]*dtb-[^ ]+[[:space:]]*\+=[[:space:]]*(rk[0-9]+[a-z]?-armsom-[a-z0-9-]+)\.dtb[[:space:]]*(#.*)?$/\1/p' "$dt/Makefile")
	(( ${#names[@]} )) || fail "no ArmSoM DTB found in $dt/Makefile"
	for name in "${names[@]}"; do
		soc=${family[${name%%-*}]:-}
		[[ -n $soc ]] || fail "$name: declare its SoC in platforms.tsv"
		[[ -z ${2:-} || $soc == "$2" ]] || continue
		menu=uEnv${name#*-}.txt
		[[ -s $dt/$name.dts && -s $dt/uEnv/$soc/$menu ]] || fail "missing $name.dts or uEnv/$soc/$menu"
		compat=$(sed -nE 's/^[[:space:]]*compatible[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$dt/$name.dts" | sed -n '1p')
		[[ $compat =~ ^[a-z0-9.-]+, && ${compat#*,} == "$name" ]] || fail "$name: check root compatible ($compat)"
		[[ ! -v seen[$compat] && ! -v rows[$name] ]] || fail "duplicate entry $name / $compat"
		seen[$compat]=1
		rows[$name]=$soc
		if [[ $1 == list ]]; then
			printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$soc" "$menu" "${mode[$soc]}" "$compat"
		fi
	done
}

check_target() {
	local name=$1 soc userspace=${RK_ROOTFS_SOC:-}
	soc=${rows[$name]:-}
	[[ -n $soc ]] || fail "no DTB entry for $name"
	[[ -z ${RK_CHIP_FAMILY:-} || $soc == "$RK_CHIP_FAMILY" ]] || fail "$name: selected family $RK_CHIP_FAMILY should be $soc"
	if [[ -n $userspace ]]; then
		[[ $userspace =~ ^rk[0-9]+[a-z]?$ && $soc == "${family[$userspace]:-$userspace}" ]] ||
			fail "$name: verify rootfs family $userspace"
	fi
}

case "${1:-}" in
	list) scan_boards list "${2:-}" ;;
	check|layout)
		name=${2:?missing DTS name}
		[[ $name =~ ^rk[0-9]+[a-z]?-armsom-[a-z0-9-]+$ ]] || fail "invalid DTS name"
		soc=${family[${name%%-*}]:-}
		[[ -n $soc ]] || fail "$name: register new platform in platforms.tsv"
		scan_boards check "$soc"
		check_target "$name"
		if [[ $1 == layout ]]; then
			printf '%s %s\n' "${rootdev[$soc]}" "${initrd[$soc]}"
		fi ;;
	audit)
		scan_boards check
		count=0
		for cfg in "$chips"/rk*/armsom*defconfig; do
			name=$(sed -n 's/^RK_KERNEL_DTS_NAME="\(.*\)"/\1/p' "$cfg")
			[[ $name =~ ^rk[0-9]+[a-z]?-armsom-[a-z0-9-]+$ ]] || fail "$cfg: invalid DTS name"
			[[ ${rows[$name]:-} == "$(basename "$(dirname "$cfg")")" ]] || fail "$cfg: wrong family or missing $name"
			grep -qx 'RK_KERNEL_EXTBOOT=y' "$cfg" || fail "$cfg: check boot layout"
			for key in RK_PARAMETER RK_PACKAGE_FILE; do
				file=$(sed -n "s/^$key=\"\\([a-zA-Z0-9._-]*\\)\"$/\\1/p" "$cfg")
				[[ -n $file && -s ${cfg%/*}/$file ]] || fail "$cfg: missing $key"
				if [[ $key == RK_PARAMETER ]]; then
					grep -Eq '0x00040000@0x[0-9a-fA-F]+\(boot:bootable\)' "${cfg%/*}/$file" || fail "$cfg: expected 128 MiB boot"
				fi
			done
			((++count))
		done
		printf 'Validated %d defconfigs, %d board identities\n' "$count" "${#rows[@]}" ;;
	*) fail "usage: $0 audit | list [family] | check DTS | layout DTS" ;;
esac
