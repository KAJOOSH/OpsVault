#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
umask 077

download_base=https://download.mikrotik.com/routeros
disk=
check_only=0
network=ask
address=
gateway=
workdir=
loop_device=
image_mounted=0

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: install-chr.sh [--disk /dev/vda] [--check]
                      [--dhcp | --static [--address IPv4/CIDR --gateway IPv4]]

Install the latest stable MikroTik CHR from a Linux rescue/live system.
  --disk      Select the whole system disk. Required when multiple disks exist.
  --check     Download and verify the image and check the target without writing it.
  --dhcp      Use the standard CHR DHCP client on ether1.
  --static    Prepare a static IPv4 configuration using the current rescue network.
  --address   Override the detected IPv4 address and prefix (requires --static).
  --gateway   Override the detected IPv4 gateway (requires --static).

The selected disk must be completely inactive. Installation erases its contents.
With neither --dhcp nor --static, the installer asks which network mode to use.
EOF
}

cleanup() {
    if (( image_mounted )); then
        umount "$workdir/image-mount" || return
    fi
    if [[ -n "$loop_device" ]]; then
        losetup -d "$loop_device" || return
    fi
    if [[ -n "$workdir" ]]; then
        rm -rf -- "$workdir"
    fi
}

fetch() {
    curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --connect-timeout 15 --max-time 300 --retry 3 "$@"
}

select_disk() {
    local listing
    local -a candidates

    if [[ -z "$disk" ]]; then
        listing=$(lsblk -dnpr -o NAME,TYPE,RO)
        mapfile -t candidates < <(awk '$2 == "disk" && $3 == 0 {print $1}' <<< "$listing")
        if (( ${#candidates[@]} != 1 )); then
            lsblk -o NAME,SIZE,TYPE,RO,MOUNTPOINT >&2
            die 'Select the intended system disk explicitly with --disk /dev/DEVICE.'
        fi
        disk=${candidates[0]}
    fi

    disk=$(readlink -f -- "$disk") || die 'Invalid disk path.'
    [[ -b "$disk" && "$disk" == /dev/* ]] || die "Not a block device: $disk"
    [[ $(lsblk -dnro TYPE "$disk") == disk ]] || die 'Select a whole disk, not a partition or mapped device.'
}

check_inactive_disk() {
    local listing name type mountpoint

    [[ $(blockdev --getro "$disk") == 0 ]] || die "$disk is read-only."
    [[ $(blockdev --getss "$disk") == 512 ]] || \
        die 'CHR raw images use 512-byte logical sectors. Ask the VPS provider to change the disk sector size.'

    listing=$(lsblk -nrpo NAME,TYPE,MOUNTPOINT "$disk")
    [[ -n "$listing" ]] || die "Cannot inspect $disk."
    while read -r name type mountpoint; do
        case "$type" in
            disk|part) ;;
            *) die "$name is an active mapped/RAID device. Deactivate it in Rescue Mode." ;;
        esac
        [[ -z "$mountpoint" ]] || die "$name is in use ($mountpoint). Boot Rescue Mode and unmount the target."
        if compgen -G "/sys/class/block/${name##*/}/holders/*" >/dev/null; then
            die "$name has active block-device holders. Deactivate them in Rescue Mode."
        fi
    done <<< "$listing"
}

check_platform() {
    local secure_boot_file hypervisor

    [[ $(uname -s) == Linux ]] || die 'Run this script in a Linux rescue/live system.'
    (( EUID == 0 )) || die 'Run as root.'
    if [[ -e /.dockerenv || -e /run/.containerenv || ( -d /proc/vz && ! -d /proc/bc ) ]] || \
        { command -v systemd-detect-virt >/dev/null && systemd-detect-virt --quiet --container; }; then
        die 'CHR needs a full virtual machine (KVM, VMware, etc.); containers such as LXC and OpenVZ cannot boot it.'
    fi
    if [[ -r /sys/hypervisor/guest_type && $(cat /sys/hypervisor/guest_type) == PV* ]]; then
        die 'CHR does not support Xen PV/PVH guests. Use a full hardware-virtualized VPS.'
    fi
    if command -v systemd-detect-virt >/dev/null; then
        hypervisor=$(systemd-detect-virt --vm) || hypervisor=unknown
        [[ "$hypervisor" != bhyve ]] || die 'The bhyve hypervisor is not supported by CHR.'
    fi

    case "$(uname -m)" in
        x86_64) image_suffix= ;;
        aarch64|arm64) image_suffix=-arm64 ;;
        *) die 'Unsupported CPU architecture. CHR requires x86_64 or ARM64.' ;;
    esac

    firmware=BIOS
    if [[ -d /sys/firmware/efi ]]; then
        firmware=UEFI
        for secure_boot_file in /sys/firmware/efi/efivars/SecureBoot-*; do
            [[ -f "$secure_boot_file" ]] || continue
            if [[ $(od -An -tu1 -j4 -N1 "$secure_boot_file" | tr -d '[:space:]') == 1 ]]; then
                die 'Secure Boot is enabled. Disable it in the VPS firmware before installing CHR.'
            fi
        done
    fi

    if [[ -n "$image_suffix" && "$firmware" != UEFI ]]; then
        die 'ARM64 CHR needs UEFI firmware. Boot the rescue system in UEFI mode.'
    fi
    if [[ -z "$image_suffix" && "$firmware" == UEFI ]]; then
        die 'The official x86_64 CHR raw image uses an ext filesystem for boot and is not reliably bootable by standard UEFI firmware. Select Legacy BIOS/SeaBIOS in the VPS panel and restart Rescue Mode.'
    fi
}

ipv4_number() {
    local octet result=0
    local -a octets

    [[ "$1" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$1"
    for octet in "${octets[@]}"; do
        (( octet <= 255 )) || return 1
        result=$(( (result << 8) | octet ))
    done
    printf '%s\n' "$result"
}

detect_network() {
    local route source_ip detected_address detected_gateway resolver nameserver
    local -a resolvers=()

    route=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n 1) || route=
    linux_interface=$(awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}' <<< "$route")
    source_ip=$(awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}' <<< "$route")
    detected_gateway=$(awk '{for (i=1;i<NF;i++) if ($i=="via") {print $(i+1); exit}}' <<< "$route")
    detected_address=
    mac=
    if [[ -n "$linux_interface" ]]; then
        detected_address=$(ip -o -4 addr show dev "$linux_interface" scope global | \
            awk -v source="$source_ip" '{split($4, a, "/"); if (a[1]==source) {print $4; exit}}')
        if [[ -r "/sys/class/net/$linux_interface/address" ]]; then
            read -r mac < "/sys/class/net/$linux_interface/address"
        fi
    fi

    printf '\nCurrent rescue network:\n  Interface: %s\n  MAC:       %s\n  IPv4:      %s\n  Gateway:   %s\n' \
        "${linux_interface:-unknown}" "${mac:-unknown}" "${detected_address:-unknown}" "${detected_gateway:-unknown}"

    address=${address:-$detected_address}
    gateway=${gateway:-$detected_gateway}
    dns_servers=
    for resolver in /run/systemd/resolve/resolv.conf /etc/resolv.conf; do
        [[ -r "$resolver" ]] || continue
        while read -r nameserver; do
            case "$nameserver" in
                127.*|0.*) continue ;;
            esac
            if ipv4_number "$nameserver" >/dev/null; then
                resolvers+=("$nameserver")
            fi
        done < <(awk '$1 == "nameserver" {print $2}' "$resolver")
        (( ${#resolvers[@]} == 0 )) || break
    done
    if (( ${#resolvers[@]} )); then
        dns_servers=$(IFS=,; printf '%s' "${resolvers[*]}")
    fi
}

write_static_config() {
    local ip prefix ip_number gateway_number mask address_options gateway_route= dns_command=

    [[ "$address" =~ ^([^/]+)/([1-9]|[12][0-9]|3[0-2])$ ]] || die 'Static mode needs a valid IPv4/CIDR address.'
    ip=${BASH_REMATCH[1]}
    prefix=${BASH_REMATCH[2]}
    ip_number=$(ipv4_number "$ip") || die 'Invalid static IPv4 address.'
    gateway_number=$(ipv4_number "$gateway") || die 'Static mode needs a valid IPv4 gateway.'
    (( (ip_number >> 24) > 0 && (ip_number >> 24) != 127 && ip_number < 0xe0000000 )) || die 'Static IP must be a unicast IPv4 address.'
    (( (gateway_number >> 24) > 0 && (gateway_number >> 24) != 127 && gateway_number < 0xe0000000 )) || die 'Gateway must be a unicast IPv4 address.'
    [[ "$ip" != "$gateway" ]] || die 'IP and gateway must be different.'
    [[ "$mac" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || die 'Cannot identify the MAC of the VPS network adapter.'

    mask=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
    address_options="address=$address"
    if (( prefix == 32 )); then
        address_options+=" network=$gateway"
    elif (( (ip_number & mask) != (gateway_number & mask) )); then
        gateway_route=$(cat <<EOF
    :if ([:len [/ip/route/find where dst-address="$gateway/32" gateway=\$wan dynamic=no]] = 0) do={
        /ip/route/add dst-address=$gateway/32 gateway=\$wan scope=10
    }
EOF
)
    fi
    if [[ -n "${dns_servers:-}" ]]; then
        dns_command="    /ip/dns/set servers=$dns_servers"
    fi

    cat > "$workdir/network.rsc" <<EOF
{
    :local wanIds [/interface/ethernet/find where mac-address="${mac^^}"]
    :if ([:len \$wanIds] != 1) do={ :error "WAN MAC not found; check /interface/ethernet/print" }
    :local wan [/interface/ethernet/get \$wanIds name]
    :if ([:len [/ip/address/find where interface=\$wan address="$address" dynamic=no]] = 0) do={
        /ip/address/add $address_options interface=\$wan
    }
$gateway_route
    :if ([:len [/ip/route/find where dst-address="0.0.0.0/0" gateway="$gateway" dynamic=no]] = 0) do={
        /ip/route/add dst-address=0.0.0.0/0 gateway=$gateway
    }
$dns_command
    /ip/dhcp-client/disable [find]
}
EOF
    printf '\nStatic RouterOS configuration. Copy this block before reboot (confirm IP/Gateway with your provider):\n\n'
    cat "$workdir/network.rsc"
}

download_image() {
    local release archive_name checksum expected reported actual

    release=$(fetch "$download_base/NEWESTa7.stable") || die 'Cannot resolve the current stable RouterOS release.'
    read -r version _ <<< "$release"
    [[ "$version" =~ ^7\.[0-9]+(\.[0-9]+)?$ ]] || die 'Unexpected stable version response from MikroTik.'

    image_name="chr-$version$image_suffix.img"
    archive_name="$image_name.zip"
    archive="$workdir/$archive_name"
    image="$workdir/$image_name"

    printf '\nDownloading official CHR %s (%s, stable)...\n' "$version" "$(uname -m)"
    fetch "$download_base/$version/$archive_name" -o "$archive" || die 'CHR image download failed.'
    checksum=$(fetch "$download_base/$version/$archive_name.sha256") || die 'Cannot download the official SHA-256 checksum.'
    read -r expected reported _ <<< "$checksum"
    [[ "$expected" =~ ^[[:xdigit:]]{64}$ && "${reported#\*}" == "$archive_name" ]] || die 'Invalid official checksum response.'
    actual=$(sha256sum "$archive")
    [[ "${actual%% *}" == "${expected,,}" ]] || die 'SHA-256 mismatch; the target disk has not been changed.'

    unzip -tq "$archive" >/dev/null || die 'The ZIP archive is damaged.'
    unzip -p "$archive" "$image_name" > "$image" || die 'Cannot extract the CHR raw image.'
    image_size=$(stat -c %s "$image")
    (( image_size >= 128 * 1024 * 1024 && image_size % 512 == 0 )) || die 'Unexpected CHR raw image size.'
    [[ $(od -An -tx1 -j510 -N2 "$image" | tr -d '[:space:]') == 55aa ]] || die 'CHR image has no valid boot-sector signature.'
    (( $(blockdev --getsize64 "$disk") >= image_size )) || die 'Target disk is smaller than the CHR image.'
    printf 'Official SHA-256, ZIP and raw image verified.\n'
}

prepare_static_image() {
    local mountpoint="$workdir/image-mount" autorun attempt content

    # Current x86 CHR images contain a writable first-boot script. ARM64 images
    # may not have it. Always provide the console configuration as a fallback.
    if [[ -n "$image_suffix" ]]; then
        printf '\nARM64: apply the saved network configuration in the VPS console after boot.\n'
        return
    fi

    mkdir "$mountpoint"
    loop_device=$(losetup --find --show --partscan "$image") || die 'Cannot attach the temporary CHR image.'
    for attempt in {1..10}; do
        [[ -b "${loop_device}p2" ]] && break
        sleep 1
    done
    [[ -b "${loop_device}p2" ]] || die 'CHR data partition was not detected.'
    mount -o ro,nosuid,nodev,noexec "${loop_device}p2" "$mountpoint" || die 'Cannot mount the CHR data partition.'
    image_mounted=1
    autorun="$mountpoint/rw/autorun.scr"

    if [[ -f "$autorun" && ! -L "$autorun" ]] && content=$(cat "$autorun") && [[ "$content" =~ ^[[:space:]]*$ ]]; then
        mount -o remount,rw,nosuid,nodev,noexec "$mountpoint"
        cat "$workdir/network.rsc" > "$autorun"
        cmp "$workdir/network.rsc" "$autorun" || die 'Static configuration could not be saved.'
        printf '\nStatic IPv4 configuration saved in the image first-boot script.\n'
    else
        printf '\nNo empty first-boot script found. Apply the saved configuration from the VPS console after boot.\n'
    fi

    umount "$mountpoint"
    image_mounted=0
    losetup -d "$loop_device"
    loop_device=
}

main() {
    local cmd confirmation choice

    while (( $# )); do
        case "$1" in
            --disk) [[ $# -ge 2 ]] || die '--disk requires a device.'; disk=$2; shift 2 ;;
            --address) [[ $# -ge 2 ]] || die '--address requires IPv4/CIDR.'; address=$2; shift 2 ;;
            --gateway) [[ $# -ge 2 ]] || die '--gateway requires IPv4.'; gateway=$2; shift 2 ;;
            --dhcp) network=dhcp; shift ;;
            --static) network=static; shift ;;
            --check) check_only=1; shift ;;
            -h|--help) usage; return ;;
            *) die "Unknown option: $1" ;;
        esac
    done
    if [[ -n "$address" || -n "$gateway" ]]; then
        [[ "$network" == static && -n "$address" && -n "$gateway" ]] || die 'Specify --static, --address and --gateway together.'
    fi

    check_platform
    for cmd in curl unzip sha256sum lsblk blockdev wipefs ip cmp dd stat awk od readlink; do
        command -v "$cmd" >/dev/null || die "Missing command: $cmd. Install curl, unzip, util-linux, iproute2 and coreutils in Rescue Mode."
    done
    select_disk
    check_inactive_disk
    workdir=$(mktemp -d "${TMPDIR:-/tmp}/opsvault-chr.XXXXXXXX")
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    printf 'Target disk: %s | Firmware: %s | Architecture: %s\n' "$disk" "$firmware" "$(uname -m)"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT "$disk"
    detect_network
    if [[ "$network" == ask ]]; then
        if (( check_only )); then
            network=dhcp
        else
            printf '\nWhich IPv4 mode does your VPS provider require (d=DHCP, s=static)? ' >&2
            read -r choice < /dev/tty || die 'Specify --dhcp or --static, or run interactively.'
            case "$choice" in
                d|D) network=dhcp ;;
                s|S) network=static ;;
                *) die 'Choose d (DHCP) or s (static IPv4).' ;;
            esac
        fi
    fi
    if [[ "$network" == static ]]; then
        if [[ -z "$image_suffix" ]]; then
            for cmd in losetup mount umount; do
                command -v "$cmd" >/dev/null || die "Missing command: $cmd (util-linux)."
            done
        fi
        write_static_config
    else
        printf '\nNetwork mode: DHCP on ether1. If your provider requires static IPv4, use --static instead.\n'
    fi

    download_image
    if [[ "$network" == static ]]; then
        prepare_static_image
    fi
    check_inactive_disk

    if (( check_only )); then
        printf '\nCheck complete. No target disk data was changed.\n'
        return
    fi

    printf '\nALL DATA on %s will be erased. Verify you have a snapshot and working VPS console.\n' "$disk"
    printf 'Type the full target disk path (%s) to install: ' "$disk" >&2
    read -r confirmation < /dev/tty || die 'Interactive disk confirmation is required.'
    [[ "$confirmation" == "$disk" ]] || die 'Installation cancelled.'

    check_inactive_disk
    printf '\nRemoving old disk signatures and writing CHR %s...\n' "$version"
    wipefs --all "$disk"
    dd if="$image" of="$disk" bs=4M conv=fsync status=progress
    blockdev --flushbufs "$disk"
    cmp -n "$image_size" "$image" "$disk" || die 'Disk read-back verification failed. Stay in Rescue Mode and do not reboot.'
    sync

    printf '\nCHR %s was written and verified byte-for-byte on %s.\n' "$version" "$disk"
    printf 'Disable Rescue Mode / detach the live ISO in the VPS panel, select the CHR disk as the boot disk, then run: reboot\n'
    printf 'Open the VPS console, log in as admin (initially no password), and set a strong password immediately.\n'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
