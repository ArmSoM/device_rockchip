#!/bin/bash
# Run from the distro directory, both when staging and when checking a cache.
set -euo pipefail
export LC_ALL=C
data=../device/rockchip/common/data
soc=${1:?need SoC}
arch=${2:?need architecture}
desktop=${3:?need desktop}
variant=${4:?need debug selection}
case "$soc" in rk3588s) soc=rk3588 ;; esac
[[ $soc =~ ^rk[0-9][a-z0-9]+$ && $arch =~ ^[a-z0-9]+$ && $desktop =~ ^[a-z0-9-]+$ ]]
shopt -s nullglob
case "${PWD##*/}" in
	debian12) base=(linaro-bookworm-"$desktop"-"$arch"-alip-*.tar.gz) ;;
	ubuntu22.04) base=(ubuntu-base-"$desktop"-"$arch"-*.tar.gz) ;;
	*) echo 'Unknown SDK rootfs directory' >&2; exit 1 ;;
esac
# Reuse requires the same input manifest, including the selected archive if present.
inputs=(*.sh overlay overlay-* "packages/$arch" "$data"/armsom-{audio,init,rootfs} "${base[@]}")
inputs+=("$data/../packages/armsom-overlay")
if [[ $desktop != server ]]; then
	inputs+=("$data/armsom-wallpaper")
fi
if [[ $desktop == gnome || $desktop == gnome-full ]]; then
	inputs+=("$data/armsom-gnome")
fi
{
	printf '%s\n' "armsom-rootfs-v1" "${PWD##*/}" "$soc" "$arch" "$desktop" "$variant"
	bash "$data/armsom-init/boards.sh" list
	# Include link destinations and modes, never follow links into the host.
	find "${inputs[@]}" -printf '%m %y %p %l\0' | sort -z
	find "${inputs[@]}" -type f -print0 | sort -z | xargs -0 -r sha256sum --
} | sha256sum | cut -d' ' -f1
