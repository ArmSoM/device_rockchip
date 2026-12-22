#!/bin/bash
# Validate the offline release before extracting a base image or reusing a cache.
set -euo pipefail
export LC_ALL=C
dir=$(realpath -e "$(dirname "$0")/../../packages/armsom-overlay")
fail() {
	echo "armsom-overlay: $* ($dir)" >&2
	exit 1
}

# The manifest is data. Never source it as a shell script.
[[ -f $dir/version.conf && ! -L $dir/version.conf ]] || fail 'missing version.conf'
mapfile -t fields < "$dir/version.conf"
[[ ${#fields[@]} == 6 &&
	${fields[0]} == PACKAGE=armsom-overlay &&
	${fields[1]} =~ ^VERSION=[0-9][A-Za-z0-9.+~-]*$ &&
	${fields[2]} == ARCH=all &&
	${fields[3]} == SOURCE=https://github.com/ArmSoM/armsom-overlay.git &&
	${fields[4]} =~ ^COMMIT=[a-f0-9]{40}$ &&
	${fields[5]} =~ ^SHA256=[a-f0-9]{64}$ ]] || fail 'invalid version.conf'

version=${fields[1]#VERSION=}
expected=${fields[5]#SHA256=}
deb=$dir/armsom-overlay_${version}_all.deb
archives=("$dir"/*.deb)
[[ ${#archives[@]} == 1 && ${archives[0]} == "$deb" && -f $deb && ! -L $deb ]] ||
	fail "expected only $deb"
digest=$(sha256sum -- "$deb")
[[ ${digest%% *} == "$expected" ]] || fail 'package checksum mismatch'
[[ $(dpkg-deb -f "$deb" Package) == armsom-overlay &&
$(dpkg-deb -f "$deb" Version) == "$version" &&
$(dpkg-deb -f "$deb" Architecture) == all ]] || fail 'package metadata mismatch'

case $# in
	0) printf '%s\n' "$deb" ;;
	1)
		installed=$(debugfs -R 'cat /var/lib/armsom/overlay-package.sha256' "$1" 2> /dev/null)
		[[ $installed == "$expected" ]]
		;;
	*) fail 'usage: overlay-package.sh [rootfs.img]' ;;
esac
