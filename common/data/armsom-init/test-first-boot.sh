#!/bin/bash
# Fixture-only tests. Do not invoke the coordinator, mounts or dpkg.
set -euo pipefail
here=$(dirname "$(realpath "$0")")
. "$here/first-boot-common.sh"
tmp=$(mktemp -d)
trap 'rm -f -- "$tmp"/{boards,tree,Image}; rmdir "$tmp"' EXIT
board()
{
    first_boot_board_info "$tmp/tree" "$tmp/boards"
}

reject()
{
    if "$@" 2>/dev/null; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
}

(
    dpkg-query() { printf '%s' "$mock_status"; }
    mock_status='install ok installed 6.1-333'
    first_boot_package_matches linux-image-test 6.1-333
    mock_status='hold ok installed 6.1-333'
    first_boot_package_matches linux-image-test 6.1-333
    reject first_boot_package_matches linux-image-test 6.1-331
    mock_status='hold ok half-configured 6.1-333'
    reject first_boot_package_matches linux-image-test 6.1-333
)

printf 'rk3588s-armsom-sige7s\trk3588\tuEnvarmsom-sige7s.txt\textboot\trockchip,rk3588s-armsom-sige7s\n' > "$tmp/boards"
printf 'rk3576-armsom-cm5-cm4-nano-b-io\trk3576\tuEnvarmsom-cm5-cm4-nano-b-io.txt\textboot\tarmsom,rk3576-armsom-cm5-cm4-nano-b-io\n' >> "$tmp/boards"
printf 'rockchip,rk3588s-armsom-sige7s\0rockchip,rk3588\0' > "$tmp/tree"
board
[[ "$BOARD_SOC" = rk3588 && "$BOARD_DTB" = rk3588s-armsom-sige7s.dtb ]]
[[ "$BOARD_UENV" = uEnvarmsom-sige7s.txt && "$BOARD_LAYOUT" = extboot ]]
printf 'armsom,rk3576-armsom-cm5-cm4-nano-b-io\0example,carrier\0rockchip,rk3576\0' > "$tmp/tree"
board
[[ "$BOARD_SOC" = rk3576 && "$BOARD_DTB" = rk3576-armsom-cm5-cm4-nano-b-io.dtb ]]
printf 'rockchip,rk3588s-armsom-sige7s\0rockchip,rk3576\0' > "$tmp/tree"
reject board
printf 'rockchip,rk3588s-armsom-unknown\0rockchip,rk3588\0' > "$tmp/tree"
reject board
printf 'rockchip,rk3588s-armsom-sige7s\0rockchip,rk3588\0' > "$tmp/tree"
printf 'rk3588s-armsom-sige7s\trk3588\tuEnvarmsom-sige7s.txt\textboot\trockchip,rk3588s-armsom-sige7s\n' >> "$tmp/boards"
reject board

printf '\0Linux version 6.1.118-rk3588 (build) #333 SMP PREEMPT\0' > "$tmp/Image"
first_boot_check_banner "$tmp/Image" 6.1.118-rk3588 '#333'
reject first_boot_check_banner "$tmp/Image" 6.1.118-rk3588 '#331'
reject first_boot_map_path '../../escape'

(
    dpkg-deb() {
        case "$3" in
            Armsom-Boot-Bytes) printf '%s\n' "$bytes_required" ;;
            Armsom-Boot-Inodes) echo 128 ;;
            *) return 1 ;;
        esac
    }
    stat() { printf '4096 4096 %s\n' "$nodes"; }
    bytes_required=16777216 nodes=128
    first_boot_check_space fixture
    bytes_required=16777217
    reject first_boot_check_space fixture
    bytes_required=16777216 nodes=127
    reject first_boot_check_space fixture
    bytes_required=''
    reject first_boot_check_space fixture
)
echo "PASS: board selection, kernel build and first-boot capacity"
