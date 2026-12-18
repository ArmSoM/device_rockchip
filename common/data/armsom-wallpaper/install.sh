#!/bin/bash
# Stage desktop defaults after the distribution overlays, before the chroot.
set -euo pipefail
desktop=${2:?need desktop}
case "${desktop%-full}" in
    server) exit 0 ;;
    gnome | xfce | lxde) ;;
    *)
        echo "Unknown desktop: $desktop" >&2
        exit 1
        ;;
esac
src=$(dirname "$(realpath "$0")")
root=$(realpath -e -- "${1:?need rootfs}")
[[ $root == "$(pwd -P)/binary" && -d $root/etc && $root != / ]] || exit 1

put() {
    local mode=$1 source=$2 dest=$root/$3
    if [[ ! -s $source || $(realpath -m -- "$dest") != "$dest" ]]; then
        echo "Missing asset or unsafe destination: $source -> $dest" >&2
        exit 1
    fi
    install -D -m "$mode" -- "$source" "$dest"
}

backgrounds=usr/share/backgrounds/armsom
put 0644 "$src/landscape.png" "$backgrounds/landscape.png"
case "${desktop%-full}" in
    gnome)
        put 0644 "$src/portrait.png" "$backgrounds/portrait.png"
        put 0644 "$src/wallpaper.xml" "$backgrounds/wallpaper.xml"
        for file in 90_armsom-power.gschema.override 90_armsom-wallpaper.gschema.override; do
            put 0644 "$src/../armsom-gnome/$file" "usr/share/glib-2.0/schemas/$file"
        done
        ;;
    xfce)
        put 0644 "$src/portrait.png" "$backgrounds/portrait.png"
        put 0644 "$src/xfce4-desktop.xml" etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml
        put 0755 "$src/xfce-wallpaper" usr/lib/armsom/xfce-wallpaper
        put 0644 "$src/armsom-wallpaper.desktop" etc/xdg/autostart/armsom-wallpaper.desktop
        ;;
esac
