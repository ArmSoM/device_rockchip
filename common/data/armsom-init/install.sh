#!/bin/bash
# Called from the distro top level after overlays have been installed.
set -euo pipefail
here=$(dirname "$(realpath "$0")")
root=$(realpath -e -- "${1:?need staging directory}")
shift
[[ $root == "$(pwd -P)/binary" && -d $root/etc && $root != / ]] || exit 1
for sub in etc/init.d usr/lib/armsom usr/bin usr/lib/systemd/system usr/share/armsom; do
	[[ $(realpath -m "$root/$sub") == "$root/"* ]] || exit 1
	install -d -m 0755 "$root/$sub"
done
install -m 0755 "$here/boot_init.sh" "$root/etc/init.d/"
install -m 0755 "$here/rockchip.sh" "$root/usr/lib/armsom/"
install -m 0644 "$here/first-boot-common.sh" "$here/first-boot-match.sh" "$root/usr/lib/armsom/"
install -m 0755 "$here/wifibt-init.sh" "$root/usr/bin/"
install -m 0644 "$here/rockchip.service" "$root/usr/lib/systemd/system/"
dest=$root/usr/share/armsom
tmp=$(mktemp -d)
trap 'rm -f -- "$tmp/boards.tsv" "$tmp/rootfs.sha256"; rmdir "$tmp"' EXIT
bash "$here/boards.sh" list > "$tmp/boards.tsv"
test -s "$tmp/boards.tsv"
bash "$here/rootfs-key.sh" "$@" > "$tmp/rootfs.sha256"
install -m 0644 "$tmp/boards.tsv" "$tmp/rootfs.sha256" "$dest/"
