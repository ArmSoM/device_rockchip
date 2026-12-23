#!/bin/bash
# Small shared helpers; failed initialization must remain retryable.
first_boot_error()
{
    printf '[first-boot] %s\n' "$*" >&2
}

# /proc/uptime is monotonic across clock corrections during early boot.
first_boot_clock()
{
    local seconds fraction rest
    IFS='. ' read -r seconds fraction rest < /proc/uptime || return 1
    printf '%d\n' "$((10#$seconds * 100 + 10#$fraction))"
}

# Call as a normal command, never as an if/|| condition. A failure must still
# reach the caller's ERR trap with the original nonzero exit status.
first_boot_timed()
{
    local label=$1 start stop
    shift
    start=$(first_boot_clock)
    printf '[first-boot] %s: starting\n' "$label"
    "$@"
    stop=$(first_boot_clock)
    printf '[first-boot] %s: %d ms\n' "$label" "$(((stop - start) * 10))"
}

# Device tree compatibles are ordered, NUL-separated strings. Never join them
# into one string or select a different carrier based on an SoC substring.
first_boot_board_info()
{
    local tree=${1:-/proc/device-tree/compatible} boards=${2:-/usr/share/armsom/boards.tsv}
    local dts soc menu policy id extra entry legacy_soc=''
    local -a ids
    mapfile -d '' -t ids < "$tree" || return 1
    [ -n "${ids[0]:-}" ] && [ -s "$boards" ] || {
        first_boot_error "Missing device tree compatible or board list: $boards"
        return 1
    }
    BOARD_DTB='' BOARD_UENV='' BOARD_LAYOUT=auto BOARD_SOC=''
    while IFS=$'\t' read -r dts soc menu policy id extra; do
        [[ "$dts" =~ ^rk[0-9]+[a-z]?-armsom-[a-z0-9-]+$ && "$soc" =~ ^rk[0-9]+[a-z]?$ &&
           "$menu" = "uEnv${dts#*-}.txt" && "$id" =~ ^[a-z0-9.-]+, && "${id#*,}" = "$dts" &&
           ( "$policy" = extboot || "$policy" = auto ) && -z "$extra" ]] || {
            first_boot_error "Malformed board descriptor in $boards: $dts"
            return 1
        }
        [ "$id" = "${ids[0]}" ] || continue
        [ -z "$BOARD_DTB" ] || {
            first_boot_error "Ambiguous board compatible: $id"
            return 1
        }
        BOARD_DTB="$dts.dtb"
        # Consumed by boot_init.sh after successful lookup.
        # shellcheck disable=SC2034
        BOARD_UENV=$menu
        BOARD_LAYOUT=$policy
        BOARD_SOC=$soc
    done < "$boards"
    if [ -n "$BOARD_DTB" ]; then
        # Reject an explicit conflicting SoC. Some carrier trees publish
        # intermediate board compatibles before the generic Rockchip one.
        for entry in "${ids[@]:1}"; do
            [[ "$entry" =~ ^rockchip,rk[0-9]+[a-z]?$ ]] || continue
            case "$entry" in
                "rockchip,$BOARD_SOC"|"rockchip,${BOARD_DTB%%-*}") break ;;
                rockchip,rk3528a) [ "$BOARD_SOC" != rk3528 ] || break ;;
            esac
            first_boot_error "Unexpected SoC $entry for $BOARD_DTB"
            return 1
        done
        return 0
    fi
    case "${ids[0]}" in
        *armsom*) first_boot_error "Unknown ArmSoM board: ${ids[0]}"; return 1 ;;
    esac

    # Legacy non-ArmSoM boards may already have an initialized boot partition
    # or a separate userdata layout. Never select an ArmSoM DTB for them.
    for entry in "${ids[@]}"; do
        legacy_soc=${entry#rockchip,}
        case "$legacy_soc" in
            rk3288|rk3328|rk3399pro|rk3399|rk3326|px30|rk3128|rk3528|rk3562|rk3566|rk3568|rk3576|rk3588|rk3588s|rk3036|rk3308|rv1126|rv1109)
                BOARD_SOC=$legacy_soc
                return 0
                ;;
        esac
    done
    first_boot_error "Unsupported device tree: ${ids[*]}"
    return 1
}

first_boot_mark()
{
    local tmp value
    value=${2:-$(cat /proc/sys/kernel/random/boot_id)}
    [ -n "$value" ] || { first_boot_error "Empty state for $1"; return 1; }
    tmp=$(mktemp "${1}.XXXXXX") || return 1
    printf '%s\n' "$value" > "$tmp" || return 1
    sync -f "$tmp" || return 1
    mv -f -- "$tmp" "$1" || return 1
    sync -f "$(dirname "$1")" || return 1
}

first_boot_request_reboot()
{
    first_boot_mark /var/lib/armsom/first-boot-reboot
}

# Return a single action, with an older pending boot taking precedence over
# userspace completion. Never replace its boot_id when resuming after a reset.
first_boot_next_action()
{
    local current=$1 state=${2:-/var/lib/armsom} pending
    [[ -n $current ]] || return 1
    if [[ -e $state/first-boot-reboot ]]; then
        pending=$(cat "$state/first-boot-reboot") || return 1
        [[ -n $pending ]] || return 1
        if [[ $pending == "$current" ]]; then
            echo reboot
        else
            echo confirm
        fi
    elif [[ -f $state/first-boot-in-place ]]; then
        echo finalize
    else
        echo continue
    fi
}

first_boot_record_kernel()
{
    local release=$1 version=$2 digest
    digest=$(sha256sum "/boot/Image-$release") || return 1
    first_boot_mark /var/lib/armsom/first-boot-kernel-release "$release" || return 1
    first_boot_mark /var/lib/armsom/first-boot-kernel-image "$version ${digest%% *}" || return 1
}

# The release can stay constant across SDK builds. Compare the build token
# when this is an uncompressed Image with a Linux banner. No binutils needed.
first_boot_check_banner()
{
    local image=$1 release=$2 build=$3 banners line rc
    [[ "$build" =~ ^#[0-9]+$ ]] || return 0
    banners=$(LC_ALL=C grep -ao 'Linux version [[:print:]]*' "$image") || {
        rc=$?
        [ "$rc" = 1 ] || return "$rc"
        return 0
    }
    while IFS= read -r line; do
        [[ "$line" = "Linux version $release "* ]] || continue
        if [[ "$line" =~ [[:space:]](#[0-9]+)([[:space:]]|$) ]]; then
            [ "${BASH_REMATCH[1]}" = "$build" ] || {
                first_boot_error "Kernel build mismatch: expected ${BASH_REMATCH[1]}, running $build"
                return 1
            }
            return 0
        fi
    done <<< "$banners"
}

# The desired state changes from install to hold after apt-mark. Both are
# valid, but half-configured, removed, wrong-version or broken packages fail.
first_boot_package_matches()
{
    local status
    status=$(dpkg-query -W -f='${Status} ${Version}' "$1") || return 1
    [[ $status == "install ok installed $2" || $status == "hold ok installed $2" ]]
}

first_boot_verify_kernel()
{
    local release version expected digest running
    release=$(cat /var/lib/armsom/first-boot-kernel-release) || return 1
    [ "$(uname -r)" = "$release" ] || return 1
    # Older pending installs recorded the kernel release only.
    [ -f /var/lib/armsom/first-boot-kernel-image ] || return 0
    read -r version expected < /var/lib/armsom/first-boot-kernel-image || return 1
    first_boot_package_matches "linux-image-$release" "$version" || return 1
    digest=$(sha256sum "/boot/Image-$release") || return 1
    [ "${digest%% *}" = "$expected" ] || return 1
    running=$(uname -v) || return 1
    first_boot_check_banner "/boot/Image-$release" "$release" "${running%% *}"
}

# After in-place setup or a confirmed later boot, clean only committed
# transactions for this partition. Keep any pending or foreign journal.
first_boot_clean_committed()
(
    local backup state
    compgen -G '/var/lib/armsom/kernel-backup.*' >/dev/null || return 0
    exec 8>/run/lock/armsom-boot-init.lock || return 1
    flock -n 8 || return 1
    [ ! -e /var/lib/armsom/kernel-install-backup ] || return 1
    first_boot_validate_mounted_boot || return 1
    for backup in /var/lib/armsom/kernel-backup.*; do
        [[ "$backup" =~ ^/var/lib/armsom/kernel-backup\.[[:alnum:]]+$ ]] || continue
        [ -d "$backup" ] && [ ! -L "$backup" ] &&
            [ -f "$backup/committed" ] || continue
        first_boot_validate_backup_identity "$backup" || continue
        for state in first-boot-kernel-release first-boot-kernel-image first-boot-reboot; do
            rm -f -- "$backup/$state" "$backup/$state.absent" || return 1
        done
        rm -f -- "$backup"/{boot.tar,modules.tar,map.release,map.saved,map.absent,committed,boot.identity} || return 1
        rmdir -- "$backup" || return 1
    done
)

# Read-only validation: recovery must never mount, fsck or edit fstab.
first_boot_validate_mounted_boot()
{
    local expected source options
    expected=$(first_boot_boot_device) || return 1
    mountpoint -q /boot || {
        first_boot_error "Recovery requires a mounted /boot; journal retained"
        return 1
    }
    source=$(findmnt -nro SOURCE -M /boot) || return 1
    source=$(readlink -f "$source") || return 1
    [ "$source" = "$expected" ] || {
        first_boot_error "Wrong /boot source: $source; expected $expected; journal retained"
        return 1
    }
    first_boot_check_filesystem "$source" || return 1
    options=$(findmnt -nro OPTIONS -M /boot) || return 1
    case ",$options," in
        *,rw,*) ;;
        *) first_boot_error "Read-only /boot; journal retained"; return 1 ;;
    esac
}

# The disk is selected relative to the running root, not by a global UUID lookup.
# PARTUUID/UUID bind a new recovery journal to that partition across reboots.
first_boot_boot_identity()
{
    local device identity
    device=$(first_boot_boot_device) || return 1
    identity=$(lsblk -dnro PARTUUID,UUID "$device") || return 1
    [ -n "${identity//[[:space:]]/}" ] || {
        first_boot_error "Cannot identify boot partition $device"
        return 1
    }
    printf '%s\n' "$identity"
}

first_boot_read_backup()
{
    local backup
    backup=$(cat /var/lib/armsom/kernel-install-backup) || return 1
    [[ "$backup" =~ ^/var/lib/armsom/kernel-backup\.[[:alnum:]]+$ ]] &&
        [ -d "$backup" ] && [ ! -L "$backup" ] || {
        first_boot_error "Invalid recovery journal; no files restored"
        return 1
    }
    printf '%s\n' "$backup"
}

first_boot_validate_backup_identity()
{
    local backup=$1 identity saved
    # Old journals have no partition identity. Do not guess their destination.
    [ -f "$backup/boot.identity" ] || {
        first_boot_error "Legacy recovery journal lacks boot.identity; manual recovery required: $backup"
        return 1
    }
    identity=$(first_boot_boot_identity) || return 1
    saved=$(cat "$backup/boot.identity") || return 1
    [ "$identity" = "$saved" ] || {
        first_boot_error "Recovery partition identity mismatch; journal retained"
        return 1
    }
}

# The package owns a real System.map under /usr/lib. Its /boot compatibility
# link is covered by boot.tar, which must not follow symlinks during backup.
first_boot_map_path()
{
    local release=$1
    [[ "$release" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || return 1
    [ ! -L "/usr/lib/linux-image-$release" ] || return 1
    printf '/usr/lib/linux-image-%s/System.map\n' "$release"
}

first_boot_recover_kernel()
(
    # A subshell releases this lock even when a recovery operation fails.
    [ -f /var/lib/armsom/kernel-install-backup ] || return 0
    if [ "${FIRST_BOOT_INIT_LOCK_HELD:-0}" != 1 ]; then
        exec 8>/run/lock/armsom-boot-init.lock || return 1
        flock -n 8 || {
            first_boot_error "Boot initialization is busy; recovery deferred"
            return 1
        }
    fi
    local backup state release map
    local states=(first-boot-kernel-release first-boot-reboot)
    backup=$(first_boot_read_backup) || return 1
    first_boot_validate_mounted_boot || return 1
    first_boot_validate_backup_identity "$backup" || return 1
    if [ -f "$backup/committed" ]; then
        # Commit is durable before journal removal. Never undo a committed boot.
        [ -e /boot/boot_init ] || {
            first_boot_error "Committed boot marker missing; journal retained"
            return 1
        }
        rm -f /var/lib/armsom/kernel-install-backup || return 1
        sync -f /var/lib/armsom || return 1
        return 0
    fi
    # Validate all archives and state snapshots before the first restore write.
    tar -tf "$backup/boot.tar" >/dev/null || return 1
    tar -tf "$backup/modules.tar" >/dev/null || return 1
    # Journals created before the map migration have no map.release.
    if [ -f "$backup/map.release" ]; then
        release=$(cat "$backup/map.release") || return 1
        map=$(first_boot_map_path "$release") || return 1
        [ -f "$backup/map.saved" ] || [ -L "$backup/map.saved" ] ||
            [ -f "$backup/map.absent" ] || return 1
        states+=(first-boot-kernel-image)
    fi
    for state in "${states[@]}"; do
        [ -f "$backup/$state" ] || [ -f "$backup/$state.absent" ] || {
            first_boot_error "Incomplete recovery state: $state"
            return 1
        }
    done
    echo "Restoring interrupted kernel installation from $backup" >&2
    tar -xpf "$backup/boot.tar" -C /boot || return 1
    tar -xpf "$backup/modules.tar" -C / || return 1
    if [ -n "${map:-}" ]; then
        if [ -f "$backup/map.absent" ]; then
            rm -f -- "$map" || return 1
        else
            mkdir -p -- "${map%/*}" || return 1
            cp -aT --remove-destination -- "$backup/map.saved" "$map" || return 1
        fi
    fi
    # The transaction starts before boot_init exists. A partial commit must retry.
    rm -f /boot/build-host /boot/boot_init /var/lib/armsom/first-boot-in-place || return 1
    for state in "${states[@]}"; do
        if [ -f "$backup/$state.absent" ]; then
            rm -f "/var/lib/armsom/$state" || return 1
        else
            cp -p -- "$backup/$state" "/var/lib/armsom/$state" || return 1
        fi
    done
    # Recovery restores boot files, but dpkg itself may have been interrupted.
    # Persist the need to reinstall even if power fails before the next try.
    first_boot_mark /var/lib/armsom/first-boot-needs-install || return 1
    sync || return 1
    rm -f /var/lib/armsom/kernel-install-backup || return 1
    sync -f /var/lib/armsom || return 1
)

first_boot_commit_kernel()
{
    local backup
    [ -f /var/lib/armsom/kernel-install-backup ] || return 0
    backup=$(first_boot_read_backup) || return 1
    first_boot_validate_mounted_boot || return 1
    first_boot_validate_backup_identity "$backup" || return 1
    [ -e /boot/boot_init ] || {
        first_boot_error "Cannot commit an incomplete boot stage"
        return 1
    }
    sync || return 1
    rm -f -- /var/lib/armsom/first-boot-needs-install || return 1
    first_boot_mark "$backup/committed" || return 1
    rm -f /var/lib/armsom/kernel-install-backup || return 1
    sync -f /var/lib/armsom || return 1
}

first_boot_cache_debs()
{
    local source destination version previous='' package
    local incoming=() cached=()
    mkdir -p /var/lib/armsom/kernel-packages
    shopt -s nullglob
    incoming=(/boot/kerneldeb/linux-image-*.deb /boot/kerneldeb/linux-headers-*.deb)
    [ "${#incoming[@]}" -gt 0 ] || return 0
    version=$(dpkg-deb -f "${incoming[0]}" Version)
    for source in "${incoming[@]}"; do
        [ "$(dpkg-deb -f "$source" Version)" = "$version" ] || return 1
    done
    # A rebuilt boot image takes precedence over packages in a cached rootfs.
    # Retain superseded packages for recovery rather than mixing generations.
    cached=(/var/lib/armsom/kernel-packages/linux-image-*.deb /var/lib/armsom/kernel-packages/linux-headers-*.deb)
    for package in "${cached[@]}"; do
        if [ "$(dpkg-deb -f "$package" Version)" != "$version" ]; then
            [ -n "$previous" ] || previous=$(mktemp -d /var/lib/armsom/kernel-packages/previous.XXXXXX)
            mv -- "$package" "$previous/"
        fi
    done
    for source in "${incoming[@]}"; do
        destination=/var/lib/armsom/kernel-packages/${source##*/}
        [[ -f $source && ! -L $source && ! -L $destination ]] || return 1
        # The rootfs normally has both packages already. Reuse matching
        # files even after a power loss between moving the two packages.
        if [[ ! -f $destination ]] || ! cmp -s -- "$source" "$destination"; then
            local tmp
            tmp=$(mktemp /var/lib/armsom/kernel-packages/.incoming.XXXXXXXX) || return 1
            if ! cp -- "$source" "$tmp" || ! cmp -- "$source" "$tmp" ||
               ! sync -f "$tmp" || ! mv -fT -- "$tmp" "$destination"; then
                rm -f -- "$tmp"
                return 1
            fi
        fi
        sync -f /var/lib/armsom/kernel-packages || return 1
        rm -- "$source" || return 1
    done
}

# Once first_boot_cache_debs has dealt with a partially moved pair, the
# boot manifest still identifies the intended pair, independently of rootfs.
first_boot_can_reuse()
{
    local release=$1 version=$2
    [[ -s /boot/kerneldeb/armsom.sha256 &&
       -s /usr/share/armsom/kernel-pair.sha256 &&
       ! -e /var/lib/armsom/first-boot-reboot &&
       ! -e /var/lib/armsom/first-boot-needs-install ]] || return 1
    cmp -s /boot/kerneldeb/armsom.sha256 /usr/share/armsom/kernel-pair.sha256 || return 1
    first_boot_package_matches "linux-image-$release" "$version" || return 1
    first_boot_package_matches "linux-headers-$release" "$version" || return 1
    first_boot_payload_matches "$release"
}

# Only an initialized system with a verified new boot partition is eligible.
# First installs, incomplete transactions and recovery keep the reboot path.
first_boot_before_update()
(
    local release=$1 root=${2:-/} state=var/lib/armsom
    cd -- "$root" || return 1
    [[ -f usr/local/first_boot_flag && -s boot/kerneldeb/armsom.sha256 &&
       ! -e $state/first-boot-needs-install && ! -e $state/first-boot-reboot &&
       ! -e $state/first-boot-in-place && ! -e $state/kernel-install-backup ]] || return 1
    first_boot_runtime_digest "$release" .
)

first_boot_can_continue()
{
    local release=$1 before=$2 root=${3:-/} after
    [[ -n $before ]] || return 1
    after=$(first_boot_runtime_digest "$release" "$root") || return 1
    [[ $after == "$before" ]] || return 1
    first_boot_active_matches "$release" || return 1
    first_boot_payload_matches "$release" "$root"
}

first_boot_prepare_debs()
{
    local package name version image='' release backup needed available state size sizes space i rc=0
    local map arch native module_dir before
    local names=() versions=() images=() headers=()
    [ "$#" -eq 2 ] || { first_boot_error "Expected one image and one headers package"; return 1; }
    [ ! -e /var/lib/armsom/kernel-install-backup ] || {
        first_boot_error "Pending kernel recovery must finish before installation"
        return 1
    }
    native=$(dpkg --print-architecture) || return 1
    for package in "$@"; do
        name=$(dpkg-deb -f "$package" Package) || return 1
        version=$(dpkg-deb -f "$package" Version) || return 1
        arch=$(dpkg-deb -f "$package" Architecture) || return 1
        [ -n "$version" ] && [ -n "$native" ] && [ "$arch" = "$native" ] || {
            first_boot_error "Package version missing or architecture mismatch: $package"
            return 1
        }
        names+=("$name"); versions+=("$version")
        case "$name" in
            linux-image-*) images+=("$package"); image=$package; release=${name#linux-image-} ;;
            linux-headers-*) headers+=("$package") ;;
            *) echo "Unexpected initialization package: $name" >&2; return 1 ;;
        esac
    done
    [ "${#images[@]}" -eq 1 ] && [ "${#headers[@]}" -eq 1 ] || {
        first_boot_error "Expected exactly one kernel image and one headers package"
        return 1
    }
    [ "${versions[0]}" = "${versions[1]}" ] || {
        first_boot_error "Kernel image and headers versions differ"
        return 1
    }
    [ "$(dpkg-deb -f "${headers[0]}" Package)" = "linux-headers-$release" ] || {
        first_boot_error "Kernel image and headers releases differ"
        return 1
    }
    first_boot_validate_mounted_boot || return 1
    [ ! -e /boot/boot_init ] || {
        first_boot_error "Refusing to initialize an already committed boot stage"
        return 1
    }
    [ ! -e /boot/build-host ] || { first_boot_error "Unexpected build-host marker"; return 1; }
    [[ $release =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || return 1
    if [[ -e /boot/kerneldeb/armsom.sha256 || -L /boot/kerneldeb/armsom.sha256 ]]; then
        [[ -f /boot/kerneldeb/armsom.sha256 && ! -L /boot/kerneldeb/armsom.sha256 ]] || return 1
        local pair
        pair=$(first_boot_pair_digest /var/lib/armsom/kernel-packages) || return 1
        if ! cmp -s /boot/kerneldeb/armsom.sha256 - <<< "$pair"; then
            first_boot_error "Boot kernel packages do not match the shipped pair; refusing installation"
            return 1
        fi
    fi
    if first_boot_can_reuse "$release" "${versions[0]}"; then
        printf '[first-boot] Verified preinstalled image and headers %s; skipping dpkg\n' "${versions[0]}"
        # Decide before replacing the selectors. Never infer the active DTB
        # from a symlink we just created ourselves.
        if first_boot_active_matches "$release"; then
            reboot_reason=''
        else
            reboot_reason='running kernel or boot selection not confirmed'
            first_boot_record_kernel "$release" "${versions[0]}" || return 1
        fi
        apt-mark hold "${names[@]}" || return 1
        return 0
    fi
    reboot_reason='kernel package installation or recovery'
    echo "[first-boot] Preinstalled pair not confirmed; using the checked installation path"
    # Check dependencies without network access or changing the package database.
    dpkg --no-act --install "$@" || return 1
    first_boot_check_space "$image" || return 1
    # Missing evidence must never suppress the installation or the reboot.
    before=$(first_boot_before_update "$release") || before=''
    map=$(first_boot_map_path "$release") || return 1
    # Save the directory that the incoming package will modify. A standalone
    # rootfs may not have that release at all. There is then no old module
    # tree to overwrite on recovery; a failed install must be retried.
    module_dir="lib/modules/$release"
    [[ ! -L /$module_dir ]] || return 1
    local -a backup_paths=(/boot)
    if [[ -d /$module_dir ]]; then
        backup_paths+=("/$module_dir")
    elif [[ -e /$module_dir ]]; then
        first_boot_error "Invalid module directory /$module_dir"
        return 1
    fi
    sizes=$(du -sk -- "${backup_paths[@]}") || return 1
    needed=$(printf '%s\n' "$sizes" | awk '{s+=$1} END {print s}') || return 1
    if [ -f "$map" ] || [ -L "$map" ]; then
        size=$(du -sk -- "$map") || return 1
        needed=$((needed + ${size%%[[:space:]]*}))
    fi
    for package in "$@"; do
        size=$(dpkg-deb -f "$package" Installed-Size) || return 1
        [[ "$size" =~ ^[0-9]+$ ]] || { first_boot_error "Invalid package size: $package"; return 1; }
        needed=$((needed + size))
    done
    space=$(df -Pk /var/lib/armsom) || return 1
    available=$(printf '%s\n' "$space" | awk 'END {print $4}') || return 1
    [ "$available" -gt "$((needed + 65536))" ] || { echo "Insufficient root space for installation and recovery" >&2; return 1; }
    backup=$(mktemp -d /var/lib/armsom/kernel-backup.XXXXXX) || return 1
    tar -cpf "$backup/boot.tar" -C /boot . || return 1
    if [[ -d /$module_dir ]]; then
        tar -cpf "$backup/modules.tar" -C / "$module_dir" || return 1
    else
        tar -cpf "$backup/modules.tar" --files-from /dev/null || return 1
    fi
    printf '%s\n' "$release" > "$backup/map.release" || return 1
    if [ -f "$map" ] || [ -L "$map" ]; then
        cp -a -- "$map" "$backup/map.saved" || return 1
    else
        touch "$backup/map.absent" || return 1
    fi
    sync -f /var/lib/armsom || return 1
    first_boot_boot_identity > "$backup/boot.identity" || return 1
    for state in first-boot-kernel-release first-boot-kernel-image first-boot-reboot; do
        if [ -e "/var/lib/armsom/$state" ]; then
            cp -p -- "/var/lib/armsom/$state" "$backup/$state" || return 1
        else
            touch "$backup/$state.absent" || return 1
        fi
    done
    sync -f /var/lib/armsom || return 1
    # Suppress the package's board-selection hook; this caller owns boot links.
    first_boot_mark /var/lib/armsom/kernel-install-backup "$backup" || return 1
    touch /boot/build-host || return 1
    DEBIAN_FRONTEND=noninteractive SYSTEMD_OFFLINE=1 dpkg --force-confold --install "$@" || rc=$?
    rm -f /boot/build-host || return 1
    for ((i=0; i<${#names[@]}; i++)); do
        first_boot_package_matches "${names[i]}" "${versions[i]}" || rc=1
    done
    if [[ ! -s /boot/Image-$release || ! -s /$module_dir/modules.dep ||
          ! -s /usr/src/linux-headers-$release/Makefile ]]; then
        first_boot_error "Incomplete kernel, module index or headers for $release"
        rc=1
    fi
    if [ "$rc" != 0 ]; then
        echo "Kernel installation failed; restoring boot files/modules from $backup. DEBs retained for repair." >&2
        first_boot_recover_kernel || first_boot_error "Recovery deferred; journal retained"
        return "$rc"
    fi
    first_boot_record_kernel "$release" "${versions[0]}" || return 1
    apt-mark hold "${names[@]}" || return 1
    # Decide before boot_init.sh repairs the selectors. Keep the journal
    # until both selectors and the boot marker have been committed.
    if first_boot_can_continue "$release" "$before"; then
        echo "[first-boot] Boot files and kernel modules unchanged by package installation"
        # Consumed by boot_init.sh.
        # shellcheck disable=SC2034
        reboot_reason=''
    fi
    # boot_init.sh commits after links, reboot request and boot marker are durable.
    sync -f /var/lib/armsom || return 1
}

first_boot_link()
{
    local temporary
    if [[ -L $2 && $(readlink -- "$2") == "$1" ]]; then
        return 0
    fi
    temporary=$(mktemp -d "$(dirname "$2")/.armsom-link.XXXXXX") || return 1
    ln -s "$1" "$temporary/link" || return 1
    mv -Tf "$temporary/link" "$2" || return 1
    rmdir "$temporary" || return 1
    sync -f "$(dirname "$2")" || return 1
}

first_boot_fstab_add()
{
    local temporary
    temporary=$(mktemp /etc/fstab.XXXXXX) || return 1
    cp -p /etc/fstab "$temporary" || return 1
    printf '%s\n' "$1" >> "$temporary" || return 1
    sync -f "$temporary" || return 1
    mv -f "$temporary" /etc/fstab || return 1
    sync -f /etc || return 1
}

# Selection is read-only and shared with the recovery guard.
first_boot_boot_device()
(
    set -o pipefail
    local root_device root_disk boot_device boot_disk boot_number="" arg cmdline
    local candidates
    root_device=$(findmnt -nro SOURCE -T /) || return 1
    root_device=$(readlink -f "$root_device") || return 1
    [ -b "$root_device" ] || { echo "Cannot resolve running root block device: $root_device" >&2; return 1; }
    [ "$(lsblk -ndo TYPE "$root_device")" = part ] || {
        echo "Unsupported root layout: expected a physical disk partition" >&2; return 1;
    }
    root_disk=$(lsblk -ndo PKNAME "$root_device") || return 1
    [ -n "$root_disk" ] && [ -b "/dev/$root_disk" ] || {
        echo "Cannot identify running root disk" >&2; return 1;
    }
    cmdline=$(cat /proc/cmdline) || return 1
    for arg in $cmdline; do
        case "$arg" in
            boot_part=*)
                [ -z "$boot_number" ] || { echo "Duplicate boot_part arguments" >&2; return 1; }
                boot_number=${arg#boot_part=}
                [[ "$boot_number" =~ ^[1-9][0-9]{0,2}$ ]] || {
                    echo "Invalid boot_part: $boot_number" >&2; return 1;
                }
                ;;
        esac
    done
    if [ -n "$boot_number" ]; then
        case "$root_disk" in
            *[0-9]) boot_device="/dev/${root_disk}p${boot_number}" ;;
            *) boot_device="/dev/${root_disk}${boot_number}" ;;
        esac
    else
        candidates=$(lsblk -nrpo NAME,PARTLABEL "/dev/$root_disk" | awk '$2 == "boot" { print $1 }') || return 1
        [ -n "$candidates" ] && [ "$(printf '%s\n' "$candidates" | wc -l)" -eq 1 ] || {
            echo "Expected exactly one boot partition on /dev/$root_disk" >&2; return 1;
        }
        boot_device=$candidates
    fi
    boot_device=$(readlink -f "$boot_device") || return 1
    [ -b "$boot_device" ] && [ "$boot_device" != "$root_device" ] || {
        echo "Invalid boot partition: $boot_device" >&2; return 1;
    }
    boot_disk=$(lsblk -ndo PKNAME "$boot_device") || return 1
    [ "$boot_disk" = "$root_disk" ] && [ "$(lsblk -ndo TYPE "$boot_device")" = part ] || {
        echo "Boot partition must belong to the running root disk" >&2; return 1;
    }

    if [ "${BOARD_LAYOUT:-auto}" = extboot ] && [ "$(lsblk -dnro PARTLABEL "$boot_device")" != boot ]; then
        first_boot_error "Unexpected partition label for $boot_device, expected boot"
        return 1
    fi
    printf '%s\n' "$boot_device"
)

# extboot uses symlinks for both active selectors. Check even when the
# partition is already mounted, before rewriting fstab or invoking fsck.
first_boot_check_filesystem()
{
    case "$(lsblk -ndo FSTYPE "$1")" in
        ext2|ext3|ext4) return 0 ;;
        vfat) [ "${BOARD_LAYOUT:-extboot}" = auto ] && return 0 ;;
    esac
    first_boot_error "Unsupported or missing boot filesystem: $1"
    return 1
}

# /boot is selected from the running root filesystem, never by a global UUID.
first_boot_mount_boot()
{
    local boot_device mounted_source mounted_options temporary check_status
    udevadm settle --timeout=30 || return 1
    boot_device=$(first_boot_boot_device) || return 1
    first_boot_check_filesystem "$boot_device" || return 1

    # Retire legacy fstab entries: cloned filesystems have identical UUIDs.
    # The platform initializer mounts /boot explicitly on every boot, before
    # any kernel package installation or inspection of /boot/boot_init.
    if awk '$1 !~ /^#/ && $2 == "/boot" { found=1 } END { exit !found }' /etc/fstab; then
        [ -e /etc/fstab.armsom-before-boot-mount ] || cp -p /etc/fstab /etc/fstab.armsom-before-boot-mount
        temporary=$(mktemp /etc/fstab.XXXXXX)
        cp -p /etc/fstab "$temporary"
        awk '!($1 !~ /^#/ && $2 == "/boot")' /etc/fstab > "$temporary"
        sync -f "$temporary"
        mv -f "$temporary" /etc/fstab
        sync -f /etc
        echo "[boot-mount] Removed legacy /boot fstab entry; original saved in /etc/fstab.armsom-before-boot-mount"
    fi

    if mountpoint -q /boot; then
        mounted_source=$(findmnt -nro SOURCE -M /boot)
        mounted_source=$(readlink -f "$mounted_source")
        [ "$mounted_source" = "$boot_device" ] || {
            echo "Wrong /boot mount: $mounted_source; expected $boot_device. No boot files modified. Reboot after fstab migration to select the correct partition." >&2
            return 1
        }
    else
        # Never check/repair a filesystem already mounted at another target.
        if findmnt -rn -S "$boot_device" >/dev/null; then
            echo "Boot device $boot_device is already mounted elsewhere" >&2; return 1
        fi
        check_status=0
        fsck -a "$boot_device" || check_status=$?
        [ "$check_status" -le 1 ] || {
            echo "Boot filesystem check failed (status $check_status); mount cancelled" >&2; return 1;
        }
        mkdir -p /boot
        mount "$boot_device" /boot
    fi
    mounted_source=$(readlink -f "$(findmnt -nro SOURCE -M /boot)")
    [ "$mounted_source" = "$boot_device" ] || {
        echo "Boot source changed during validation; refusing initialization" >&2; return 1;
    }
    mounted_options=$(findmnt -nro OPTIONS -M /boot)
    case ",$mounted_options," in
        *,rw,*) ;;
        *) echo "Boot filesystem is not writable" >&2; return 1 ;;
    esac
    echo "[boot-mount] Verified same-disk boot=$boot_device"
}

# Older SDK packages lack the embedded budget. Preserve their former
# growth + largest replacement check for the initial same-image install.
first_boot_legacy_space()
(
    set -o pipefail
    export LC_ALL=C
    local listing size path old
    local growth=0 largest=0 count=0
    listing=$(dpkg-deb --fsys-tarfile "$1" |
        tar --numeric-owner --quoting-style=escape -tvf - |
        awk '$1 ~ /^-/ && $6 ~ /^(\.\/)?boot\// {print}') || return 1
    while read -r _ _ size _ _ path; do
        path=${path#./}
        [[ "$path" =~ ^boot/[A-Za-z0-9_./+-]+$ && "/$path/" != */../* &&
           "$size" =~ ^[0-9]+$ ]] || return 1
        old=0
        if [ -f "/$path" ] && [ ! -L "/$path" ]; then
            old=$(stat -c '%s' -- "/$path") || return 1
        fi
        if ((size > old)); then growth=$((growth + size - old)); fi
        if ((size > largest)); then largest=$size; fi
        count=$((count + 1))
    done <<< "$listing"
    ((largest > 0)) || return 1
    printf '%s %s\n' "$((growth + largest + 8 * 1024 * 1024))" "$count"
)

first_boot_check_space()
{
    local bytes inodes budget stats blocks blocksize free_files
    bytes=$(dpkg-deb -f "$1" Armsom-Boot-Bytes) || return 1
    inodes=$(dpkg-deb -f "$1" Armsom-Boot-Inodes) || return 1
    if [ -z "$bytes" ] && [ -z "$inodes" ]; then
        budget=$(first_boot_legacy_space "$1") || return 1
        read -r bytes inodes <<< "$budget" || return 1
    fi
    [[ "$bytes" =~ ^[1-9][0-9]{0,17}$ && "$inodes" =~ ^[1-9][0-9]{0,17}$ ]] || {
        first_boot_error "Invalid boot budget in $1"
        return 1
    }
    stats=$(stat -f -c '%a %S %d' /boot) || return 1
    read -r blocks blocksize free_files <<< "$stats" || return 1
    if ((blocks * blocksize < bytes || free_files < inodes)); then
        first_boot_error "Insufficient /boot space: need $bytes bytes and $inodes inodes; available $((blocks * blocksize)) bytes and $free_files inodes"
        return 1
    fi
}
