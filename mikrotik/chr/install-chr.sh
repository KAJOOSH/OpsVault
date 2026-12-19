#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
umask 077

download_base=https://download.mikrotik.com/routeros
disk=
check_only=0
network=auto
install_mode=rescue
console_network=0
kexec_loaded_by_us=0
reboot_started=0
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
Usage: install-chr.sh [--rescue | --live] [--disk /dev/vda] [--check]
                      [--dhcp | --static [--address IPv4/CIDR --gateway IPv4]]
                      [--console-network]

Install the latest stable MikroTik CHR using either Rescue Mode or a RAM-only kexec installer.
  --rescue    Write an inactive disk from a rescue/live system (default).
  --live      Install directly from the running Linux system using kexec.
  --disk      Select the whole system disk. Live mode detects the root disk.
  --check     Download and verify the image and check the target without writing it.
  --dhcp      Force DHCP on the current uplink.
  --static    Force static IPv4 using the current Linux network.
  --address   Override the detected IPv4 address and prefix (requires --static).
  --gateway   Override the detected IPv4 gateway (requires --static).
  --console-network  Allow manual console setup if the image cannot be provisioned.

Installation starts automatically after preflight and erases the selected system disk.
DHCP or static IPv4 is detected automatically.
EOF
}

cleanup() {
    if (( kexec_loaded_by_us && !reboot_started )); then
        kexec -a --unload || printf 'WARNING: Could not unload staged kernel. Check kexec before rebooting.\n' >&2
    fi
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

check_disk_geometry() {
    [[ $(blockdev --getro "$disk") == 0 ]] || die "$disk is read-only."
    [[ $(blockdev --getss "$disk") == 512 ]] || \
        die 'CHR raw images use 512-byte logical sectors. Ask the VPS provider to change the disk sector size.'
}

check_inactive_disk() {
    local listing name type mountpoint
    check_disk_geometry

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

disk_for_mount() {
    local source listing filesystem
    local -a disks

    source=$(findmnt -nro SOURCE --target "$1") || die "Cannot determine the device for $1."
    filesystem=$(findmnt -nro FSTYPE --target "$1") || die "Cannot determine the filesystem for $1."
    source=${source%%\[*}
    [[ -b "$source" ]] || die "The Linux filesystem at $1 is not backed by a block device."
    if [[ "$filesystem" == btrfs ]]; then
        command -v btrfs >/dev/null || die 'Live installation on Btrfs needs the btrfs command to verify a single disk.'
        btrfs filesystem show "$1" | grep -Eq 'Total devices[[:space:]]+1([[:space:]]|$)' || die 'Live mode cannot replace a multi-device Btrfs filesystem.'
    fi
    listing=$(lsblk -snrpo NAME,TYPE "$source")
    mapfile -t disks < <(awk '$2 == "disk" {print $1}' <<< "$listing" | sort -u)
    (( ${#disks[@]} == 1 )) || die "Cannot identify a single physical disk for $1. Use Rescue Mode."
    readlink -f -- "${disks[0]}"
}

select_live_disk() {
    local root_disk boot_path boot_disk

    root_disk=$(disk_for_mount /) || die 'Live mode requires one identifiable Linux system disk.'
    disk=${disk:-$root_disk}
    select_disk
    [[ "$disk" == "$root_disk" ]] || die "Live mode must replace the current Linux root disk ($root_disk)."
    for boot_path in /boot /boot/efi; do
        [[ -d "$boot_path" ]] || continue
        boot_disk=$(disk_for_mount "$boot_path") || die "Cannot verify the boot disk for $boot_path."
        [[ "$boot_disk" == "$disk" ]] || die 'The Linux root and boot files are on different disks. Use Rescue Mode.'
    done
    check_disk_geometry
}

check_platform() {
    local secure_boot_file hypervisor

    [[ $(uname -s) == Linux ]] || die 'Run this script on a Linux VPS or in its rescue system.'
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
        die 'ARM64 CHR needs UEFI firmware.'
    fi
    if [[ -z "$image_suffix" && "$firmware" == UEFI ]]; then
        die 'The official x86_64 CHR raw image uses an ext filesystem for boot and is not reliably bootable by standard UEFI firmware. Select Legacy BIOS/SeaBIOS in the VPS panel.'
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

dhcp_from_ip_state() {
    [[ " $1 " == *' dynamic '* ]] || grep -Eq '(^|[[:space:]])proto dhcp([[:space:]]|$)' <<< "$2"
}

detect_network() {
    local route source_ip detected_address detected_gateway resolver nameserver addr_line default_routes ifindex lease nic single_nic= lease_id
    local -a resolvers=()

    route=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n 1) || route=
    linux_interface=$(awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}' <<< "$route")
    source_ip=$(awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}' <<< "$route")
    detected_gateway=$(awk '{for (i=1;i<NF;i++) if ($i=="via") {print $(i+1); exit}}' <<< "$route")
    detected_address=
    detected_dhcp=0
    dhcp_client_id=
    nic_count=0
    mac=
    if [[ -n "$linux_interface" ]]; then
        addr_line=$(ip -o -4 addr show dev "$linux_interface" scope global | \
            awk -v source="$source_ip" '{split($4, a, "/"); if (a[1]==source) {print; exit}}')
        detected_address=$(awk '{print $4}' <<< "$addr_line")
        default_routes=$(ip -4 route show default dev "$linux_interface" | \
            awk -v gateway="$detected_gateway" '{for (i=1;i<NF;i++) if ($i=="via" && $(i+1)==gateway) {print; break}}')
        if dhcp_from_ip_state "$addr_line" "$default_routes"; then
            detected_dhcp=1
        fi
        if [[ -r "/sys/class/net/$linux_interface/ifindex" ]]; then
            read -r ifindex < "/sys/class/net/$linux_interface/ifindex"
            lease="/run/systemd/netif/leases/$ifindex"
            if [[ -r "$lease" ]] && grep -Fxq "ADDRESS=$source_ip" "$lease"; then
                detected_dhcp=1
                lease_id=$(awk -F= '$1 == "CLIENTID" {print $2; exit}' "$lease")
                if [[ "$lease_id" =~ ^([[:xdigit:]]{2}){2,255}$ ]]; then
                    dhcp_client_id=${lease_id,,}
                fi
            fi
        fi
        if command -v nmcli >/dev/null && nmcli -g DHCP4.OPTION device show "$linux_interface" 2>/dev/null | awk -v ip="$source_ip" '$0 == "ip_address = " ip {found=1} END {exit !found}'; then
            detected_dhcp=1
        fi
        if [[ -r "/sys/class/net/$linux_interface/address" ]]; then
            read -r mac < "/sys/class/net/$linux_interface/address"
        fi
    fi
    for nic in /sys/class/net/*; do
        if [[ -e "$nic/device" && -r "$nic/type" && $(cat "$nic/type") == 1 ]]; then
            nic_count=$((nic_count + 1))
            single_nic=$nic
        fi
    done
    if [[ -z "$mac" && "$network" != auto && "$nic_count" == 1 ]]; then
        linux_interface=${single_nic##*/}
        read -r mac < "$single_nic/address"
    fi

    printf '\nCurrent Linux network:\n  Interface: %s\n  MAC:       %s\n  IPv4:      %s\n  Gateway:   %s\n' \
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
    if [[ "$network" == auto ]]; then
        [[ -n "$detected_address" && -n "$detected_gateway" && -n "$mac" ]] || die 'Cannot detect the primary IPv4 network. Supply --static --address and --gateway, or --dhcp if your provider uses DHCP.'
        [[ -e "/sys/class/net/$linux_interface/device" ]] || die 'The outgoing interface is not a direct Ethernet adapter. VLANs, bridges and bonds require a manual RouterOS network plan.'
        if (( detected_dhcp )); then
            network=dhcp
        else
            network=static
        fi
        printf 'Automatically detected network mode: %s\n' "$network"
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
        /ip/route/add dst-address=$gateway/32 gateway=\$wan scope=10;
    };
EOF
)
    fi
    if [[ -n "${dns_servers:-}" ]]; then
        dns_command="    /ip/dns/set servers=$dns_servers;"
    fi

    cat > "$workdir/network.rsc" <<EOF
{
    :local wanIds [/interface/ethernet/find where mac-address="${mac^^}"];
    :if ([:len \$wanIds] != 1) do={ :error "WAN MAC not found; check /interface/ethernet/print"; };
    :local wan [/interface/ethernet/get \$wanIds name];
    /ip/dhcp-client/disable [find];
    :if ([:len [/ip/address/find where interface=\$wan address="$address" dynamic=no]] = 0) do={
        /ip/address/add $address_options interface=\$wan;
    };
$gateway_route
    :if ([:len [/ip/route/find where dst-address="0.0.0.0/0" gateway="$gateway" dynamic=no]] = 0) do={
        /ip/route/add dst-address=0.0.0.0/0 gateway=$gateway;
    };
$dns_command
}
EOF
    printf '\nStatic RouterOS configuration. Copy this block before reboot (confirm IP/Gateway with your provider):\n\n'
    cat "$workdir/network.rsc"
}

write_dhcp_config() {
    local ip prefix ip_number gateway_number mask lease_script= client_id_config= dhcp_options=hostname,clientid default_client_id
    dhcp_needs_provisioning=0

    [[ "$mac" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || die 'Cannot identify the MAC of the DHCP uplink.'
    if (( nic_count != 1 )); then
        dhcp_needs_provisioning=1
    fi
    default_client_id="01${mac//:/}"
    if [[ -n "${dhcp_client_id:-}" && "$dhcp_client_id" != "${default_client_id,,}" ]]; then
        dhcp_needs_provisioning=1
        dhcp_options=hostname,opsvault-clientid
        client_id_config=$(cat <<EOF
    :if ([:len [/ip/dhcp-client/option/find where name="opsvault-clientid"]] = 0) do={
        /ip/dhcp-client/option/add name=opsvault-clientid code=61 value=0x$dhcp_client_id;
    } else={
        /ip/dhcp-client/option/set [find where name="opsvault-clientid"] value=0x$dhcp_client_id;
    };
EOF
)
    fi
    if [[ "$address" =~ ^([^/]+)/([1-9]|[12][0-9]|3[0-2])$ ]]; then
        ip=${BASH_REMATCH[1]}
        prefix=${BASH_REMATCH[2]}
        if ip_number=$(ipv4_number "$ip") && gateway_number=$(ipv4_number "$gateway"); then
            mask=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
            if (( prefix == 32 || (ip_number & mask) != (gateway_number & mask) )); then
                dhcp_needs_provisioning=1
                lease_script=$(cat <<'EOF'
 script={
        :local old [/ip/address/find where comment="OpsVault DHCP gateway"];
        :if ($bound = 1) do={
            :local leased ($"lease-address" . "/32");
            :if ([:len $old] = 1) do={
                /ip/address/set $old address=$leased network=$"gateway-address" interface=$interface;
            } else={
                :if ([:len $old] > 0) do={ /ip/address/remove $old; };
                /ip/address/add address=$leased network=$"gateway-address" interface=$interface comment="OpsVault DHCP gateway";
            };
        } else={
            :if ([:len $old] > 0) do={ /ip/address/remove $old; };
        };
    }
EOF
)
            fi
        fi
    fi

    cat > "$workdir/network.rsc" <<EOF
{
    :local wanIds [/interface/ethernet/find where mac-address="${mac^^}"];
    :if ([:len \$wanIds] != 1) do={ :error "WAN MAC not found; check /interface/ethernet/print"; };
    :local wan [/interface/ethernet/get \$wanIds name];
    /ip/dhcp-client/disable [find];
$client_id_config
    :if ([:len [/ip/dhcp-client/find where interface=\$wan]] = 0) do={
        /ip/dhcp-client/add interface=\$wan disabled=yes;
    };
    /ip/dhcp-client/set [find where interface=\$wan] add-default-route=yes use-peer-dns=yes dhcp-options=$dhcp_options disabled=no$lease_script;
}
EOF
    printf '\nDHCP RouterOS configuration for the detected uplink:\n\n'
    cat "$workdir/network.rsc"
}

remember_boot_area() {
    local offset start sectors active_count=0 hash
    local -a entry

    [[ $(od -An -tx1 -j510 -N2 "$image" | tr -d '[:space:]') == 55aa ]] || die 'CHR image has no valid boot-sector signature.'
    boot_area_bytes=4096

    if [[ "$firmware" == BIOS ]]; then
        if cmp -s -n 440 "$image" /dev/zero; then
            die 'CHR image has no BIOS bootstrap code.'
        fi
        for offset in 446 462 478 494; do
            read -r -a entry <<< "$(od -An -tu1 -j "$offset" -N16 "$image")"
            [[ ${#entry[@]} == 16 ]] || die 'Invalid BIOS partition table in the CHR image.'
            [[ ${entry[0]} == 128 ]] || continue
            start=$((entry[8] + (entry[9] << 8) + (entry[10] << 16) + (entry[11] << 24)))
            sectors=$((entry[12] + (entry[13] << 8) + (entry[14] << 16) + (entry[15] << 24)))
            (( entry[4] > 0 && entry[4] != 238 && start > 0 && sectors > 0 && (start + sectors) * 512 <= image_size )) || die 'Invalid active BIOS boot partition in the CHR image.'
            [[ $(od -An -tx1 -j "$((start * 512 + 510))" -N2 "$image" | tr -d '[:space:]') == 55aa ]] || die 'CHR BIOS boot partition has no boot-sector signature.'
            boot_area_bytes=$(((start + sectors) * 512))
            active_count=$((active_count + 1))
        done
        (( active_count == 1 )) || die 'CHR image must contain exactly one active BIOS boot partition.'
        printf 'Verified BIOS bootstrap, active boot partition and both boot signatures.\n'
    fi

    hash=$(head -c "$boot_area_bytes" "$image" | sha256sum)
    boot_area_hash=${hash%% *}
}

verify_prepared_boot_area() {
    local hash
    hash=$(head -c "$boot_area_bytes" "$image" | sha256sum)
    [[ "${hash%% *}" == "$boot_area_hash" ]] || die 'The official CHR boot area changed during image preparation. Installation stopped before writing a disk.'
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
    (( $(blockdev --getsize64 "$disk") >= image_size )) || die 'Target disk is smaller than the CHR image.'
    remember_boot_area
    printf 'Official SHA-256, ZIP and raw image verified.\n'
}

write_firstboot_config() {
    printf '/user/set [find where name="admin"] password="%s"\n' "$admin_password"
    printf '/ip/service/set [find where name="ssh"] disabled=no\n'
    printf '/ip/service/set [find where name="winbox"] disabled=no\n'
    # CHR autorun executes individual lines. Keep variables and every command
    # of the network block in one RouterOS script expression.
    tr '\n' ' ' < "$workdir/network.rsc"
    printf '\n'
}

prepare_network_image() {
    local mountpoint="$workdir/image-mount" autorun attempt content password_hex
    local provisioned=0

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
        password_hex=$(od -An -N16 -tx1 /dev/urandom | tr -d '[:space:]')
        [[ "$password_hex" =~ ^[[:xdigit:]]{32}$ ]] || die 'Could not generate an initial RouterOS password.'
        admin_password="A!$password_hex"
        write_firstboot_config > "$workdir/firstboot.rsc"
        mount -o remount,rw,nosuid,nodev,noexec "$mountpoint"
        cat "$workdir/firstboot.rsc" > "$autorun"
        cmp "$workdir/firstboot.rsc" "$autorun" || die 'Network configuration could not be saved.'
        provisioned=1
        printf '\nNetwork configuration saved in the image first-boot script.\n'
    fi

    umount "$mountpoint"
    image_mounted=0
    losetup -d "$loop_device"
    loop_device=

    if (( !provisioned )); then
        if [[ "$network" == dhcp ]] && (( !dhcp_needs_provisioning )); then
            printf '\nThis image will use its standard DHCP client on the single Ethernet adapter.\n'
        elif (( console_network )); then
            printf '\nApply the saved network configuration from the VPS console after boot.\n'
        else
            die 'This image has no available first-boot network script. Automatic WAN configuration is unavailable; use --console-network only if you can configure it via the VPS console.'
        fi
    fi
}

# Used by both Rescue Mode and the RAM installer. Its syntax is also valid in
# BusyBox sh, where the generated initramfs executes it.
write_verified_disk() {
    local source=$1 destination=$2 size=$3 destination_size=$4 scratch=$5
    local expected actual spare_sectors tail_sectors tail_start prefix=${disk_tool_prefix:-}

    [ "$destination_size" -ge "$size" ] || return 1
    expected=$("${prefix}sha256sum" "$source") || return 1
    expected=${expected%% *}

    # Keep sector zero intact until the image write itself replaces it. Wiping
    # the old partition table first leaves a non-bootable disk if interrupted.
    "${prefix}dd" if="$source" of="$destination" bs=4M oflag=direct conv=notrunc,fsync status=progress || return 1

    # Clear stale backup GPT/RAID signatures at the end of a larger disk,
    # without erasing any of the new image or its MBR.
    spare_sectors=$(((destination_size - size) / 512))
    if [ "$spare_sectors" -gt 0 ]; then
        tail_sectors=$spare_sectors
        if [ "$tail_sectors" -gt 2048 ]; then
            tail_sectors=2048
        fi
        tail_start=$((destination_size / 512 - tail_sectors))
        "${prefix}dd" if=/dev/zero of="$destination" bs=512 seek="$tail_start" count="$tail_sectors" conv=notrunc,fsync status=none || return 1
    fi

    "${prefix}blockdev" --flushbufs "$destination" || return 1
    "${prefix}dd" if="$destination" of="$scratch" bs=4096 count=1 iflag=direct status=none || return 1
    "${prefix}cmp" -n 4096 "$source" "$scratch" || { printf 'Uncached boot-block verification failed.\n' >&2; return 1; }
    actual=$("${prefix}dd" if="$destination" bs=4M iflag=direct,count_bytes count="$size" status=none | "${prefix}sha256sum") || return 1
    if [ "${actual%% *}" != "$expected" ]; then
        printf 'Uncached full-image SHA-256 verification failed.\n' >&2
        return 1
    fi
    printf 'Verified boot block and complete image using uncached disk reads.\n'
}

copy_ram_binary() {
    local name=$1 source dependencies library

    source=$(command -v "$name") || die "Missing command for the RAM installer: $name"
    install -m 755 "$(readlink -f "$source")" "$ramroot/bin/$name"
    if ! dependencies=$(ldd "$source" 2>&1); then
        [[ "$dependencies" == *'not a dynamic executable'* || "$dependencies" == *'statically linked'* ]] || die "Cannot inspect dependencies of $name."
        return
    fi
    [[ "$dependencies" != *'not found'* ]] || die "Missing shared library for $name."
    while read -r library; do
        [[ -n "$library" ]] || continue
        install -D -m 755 "$(readlink -f "$library")" "$ramroot$library"
    done < <(awk '{for (i=1;i<=NF;i++) if ($i ~ /^\//) {print $i; break}}' <<< "$dependencies")
}

copy_disk_modules() {
    local device_path module module_path dependencies relative metadata
    local module_dir="/lib/modules/$kernel_release"
    local -a modules=()

    mkdir -p "$ramroot$module_dir" "$ramroot/usr/lib"
    ln -s ../../lib/modules "$ramroot/usr/lib/modules"
    device_path=$(readlink -f "/sys/class/block/${disk##*/}")
    while [[ "$device_path" == /sys/devices/* ]]; do
        if [[ -L "$device_path/driver/module" ]]; then
            module=$(basename "$(readlink -f "$device_path/driver/module")")
            [[ "$module" =~ ^[[:alnum:]_-]+$ ]] || die 'Invalid storage driver name.'
            modules+=("$module")
        fi
        device_path=${device_path%/*}
    done

    : > "$ramroot/disk-modules"
    if (( ${#modules[@]} )); then
        printf '%s\n' "${modules[@]}" | sort -u > "$ramroot/disk-modules"
    fi
    while read -r module; do
        dependencies=$(modprobe --show-depends --ignore-install "$module") || die "Cannot resolve storage driver dependencies for $module."
        while read -r module_path; do
            [[ -f "$module_path" ]] || die "Missing kernel module: $module_path"
            relative=${module_path#*"/lib/modules/$kernel_release/"}
            [[ "$relative" != "$module_path" ]] || die "Unexpected kernel module path: $module_path"
            install -D -m 644 "$module_path" "$ramroot$module_dir/$relative"
        done < <(awk '$1 == "insmod" {print $2}' <<< "$dependencies")
    done < "$ramroot/disk-modules"

    for metadata in "$module_dir"/modules.builtin* "$module_dir"/modules.order; do
        [[ -f "$metadata" ]] || continue
        cp "$metadata" "$ramroot$module_dir/"
    done
    depmod -b "$ramroot" "$kernel_release" || die 'Could not build the RAM installer module index.'
}

write_ram_init() {
    cat <<'EOF'
#!/bin/busybox sh
set -euo pipefail
export PATH=/bin
export LC_ALL=C
bb=/bin/busybox
# BusyBox standalone shells can prefer built-in applets over PATH. Call the
# copied GNU/coreutils and util-linux binaries by absolute path in RAM.
disk_tool_prefix=/bin/
dirty=0

EOF
    declare -f write_verified_disk
    cat <<'EOF'

abort() {
    trap - EXIT
    set +e
    echo "RAM installer error: $*"
    if [ "$dirty" = 0 ]; then
        echo 'No disk writes were attempted. Rebooting into the previous Linux system in 10 seconds.'
        "$bb" sleep 10
        "$bb" sync
        "$bb" reboot -f
    else
        echo 'The disk may contain an incomplete image. Staying in RAM; use the VPS console and Rescue Mode.'
    fi
    while :; do "$bb" sleep 60; done
}

disk_fingerprint() {
    /bin/dd if="$1" of=/disk-header bs=512 count=34 status=none || return 1
    result=$(/bin/sha256sum /disk-header) || return 1
    printf '%s\n' "${result%% *}"
}

find_target() {
    target=
    matches=0
    for sysdisk in /sys/class/block/*; do
        [ -e "$sysdisk" ] || continue
        [ ! -e "$sysdisk/partition" ] || continue
        candidate="/dev/${sysdisk##*/}"
        [ -b "$candidate" ] || continue
        [ "$(/bin/blockdev --getsize64 "$candidate" 2>/dev/null)" = "$target_size" ] || continue
        [ "$(/bin/blockdev --getss "$candidate" 2>/dev/null)" = 512 ] || continue
        [ "$(/bin/blockdev --getro "$candidate" 2>/dev/null)" = 0 ] || continue
        [ "$(disk_fingerprint "$candidate" 2>/dev/null)" = "$target_hash" ] || continue
        target=$candidate
        matches=$((matches + 1))
    done
    [ "$matches" -eq 1 ]
}

main() {
    trap 'abort "Unexpected failure in the RAM installer"' EXIT
    "$bb" mount -t devtmpfs devtmpfs /dev
    exec </dev/console >/dev/console 2>&1
    "$bb" mount -t proc proc /proc
    "$bb" mount -t sysfs sysfs /sys
    echo 'OpsVault CHR RAM installer started. The previous Linux disk is not mounted.'
    . /manifest
    printf '%s  /chr.img\n' "$image_hash" | /bin/sha256sum -c - || abort 'The buffered CHR image is damaged.'

    while read -r module; do
        [ -n "$module" ] || continue
        /bin/modprobe "$module" || abort "Cannot load storage driver $module."
    done < /disk-modules

    attempt=0
    until find_target; do
        attempt=$((attempt + 1))
        [ "$attempt" -lt 30 ] || abort 'Cannot uniquely identify the original Linux system disk.'
        "$bb" sleep 1
    done
    "$bb" sleep 3
    find_target || abort 'The target disk is no longer uniquely identifiable.'
    # No disk or partition may have been mounted or activated in this RAM system.
    for sysdisk in /sys/class/block/*; do
        [ -e "$sysdisk" ] || continue
        case "$("$bb" readlink -f "$sysdisk")" in
            */"${target##*/}"|*/"${target##*/}"/*) ;;
            *) continue ;;
        esac
        major_minor=$("$bb" cat "$sysdisk/dev")
        if "$bb" awk -v device="$major_minor" '$3 == device {found=1} END {exit !found}' /proc/self/mountinfo; then
            abort 'Target disk or partition is mounted.'
        fi
        for holder in "$sysdisk"/holders/*; do
            [ ! -e "$holder" ] || abort 'Target disk has active device holders.'
        done
    done

    if [ "$check_only" = 1 ]; then
        abort 'Check-only RAM installer reached the verified disk; no disk writes are allowed.'
    fi
    /bin/dd if=/dev/zero of=/dev/null count=0 status=progress 2>/dev/null || abort 'The staged dd executable does not support GNU write options.'
    /bin/dd if="$target" of=/dev/null bs=4096 count=1 iflag=direct status=none || abort 'Cannot read the target disk without cache.'
    echo "Writing verified CHR $version to $target..."
    dirty=1
    if ! write_verified_disk /chr.img "$target" "$image_size" "$target_size" /boot-readback; then
        echo 'Retrying the complete image write after a write or verification error...'
        write_verified_disk /chr.img "$target" "$image_size" "$target_size" /boot-readback || abort 'Disk write or read-back verification failed twice.'
    fi
    "$bb" sync
    echo "CHR $version verified byte-for-byte. Rebooting into MikroTik CHR."
    "$bb" sleep 5
    trap - EXIT
    "$bb" reboot -f || abort 'Automatic reboot failed; reboot the VPS from its panel.'
    while :; do "$bb" sleep 60; done
}

main
EOF
}

prepare_live_installer() {
    local cmd applet applets image_hash target_hash target_size memory_kb available_kb archive_size argument option
    local -a running_args

    [[ -d /run/systemd/system ]] || die 'Live mode requires a systemd-based Linux installation.'
    for cmd in kexec cpio gzip busybox modprobe depmod ldd mknod find install systemctl chroot; do
        command -v "$cmd" >/dev/null || die "Missing live-mode command: $cmd. Install kexec-tools, cpio, busybox, kmod and gzip."
    done
    [[ -r /sys/kernel/kexec_loaded && $(cat /sys/kernel/kexec_loaded) == 0 ]] || die 'A kernel is already staged or kexec is unavailable.'
    if [[ -r /proc/sys/kernel/kexec_load_disabled && $(cat /proc/sys/kernel/kexec_load_disabled) == 1 ]]; then
        die 'The running kernel has disabled kexec. Use Rescue Mode.'
    fi

    kernel_release=$(uname -r)
    kernel="/boot/vmlinuz-$kernel_release"
    [[ -r "$kernel" && -d "/lib/modules/$kernel_release" ]] || die 'The running Linux kernel or its modules are missing from disk. Reboot into an installed kernel first.'
    if [[ -r "/boot/config-$kernel_release" ]]; then
        for option in CONFIG_BLK_DEV_INITRD CONFIG_RD_GZIP CONFIG_DEVTMPFS; do
            grep -Fxq "$option=y" "/boot/config-$kernel_release" || die "The running kernel does not support $option. Use Rescue Mode."
        done
    fi
    ramroot="$workdir/ramroot"
    ram_archive="$workdir/chr-initramfs.cpio.gz"
    mkdir -p "$ramroot/bin" "$ramroot/dev" "$ramroot/proc" "$ramroot/sys"
    mknod -m 600 "$ramroot/dev/console" c 5 1

    applets=$(busybox --list)
    for applet in sh mount cat sleep sync reboot readlink awk; do
        grep -Fxq "$applet" <<< "$applets" || die "BusyBox lacks the $applet applet."
    done
    for cmd in busybox dd cmp sha256sum blockdev modprobe; do
        copy_ram_binary "$cmd"
    done
    # Verify the copied programs and their loader/libraries before staging a
    # reboot. Absolute paths avoid BusyBox standalone applet substitution.
    for cmd in dd cmp sha256sum blockdev modprobe; do
        chroot "$ramroot" "/bin/$cmd" --version >/dev/null || die "The staged $cmd executable cannot run."
    done
    copy_disk_modules
    write_ram_init > "$ramroot/init"
    chmod 755 "$ramroot/init"
    cp "$image" "$ramroot/chr.img"

    image_hash=$(sha256sum "$image")
    target_hash=$(dd if="$disk" bs=512 count=34 status=none | sha256sum) || die 'Cannot fingerprint the original system disk.'
    target_size=$(blockdev --getsize64 "$disk")
    cat > "$ramroot/manifest" <<EOF
version=$version
image_size=$image_size
image_hash=${image_hash%% *}
target_size=$target_size
target_hash=${target_hash%% *}
check_only=$check_only
EOF

    printf '\nBuilding a self-contained RAM installer for the running Linux kernel...\n'
    (cd "$ramroot" && find . -print0 | cpio --null -o -H newc --quiet | gzip -1) > "$ram_archive" || die 'Could not build the RAM installer initramfs.'
    gzip -t "$ram_archive" || die 'Invalid RAM installer archive.'
    archive_size=$(stat -c %s "$ram_archive")
    memory_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    (( memory_kb * 1024 >= image_size + archive_size + 256 * 1024 * 1024 )) || die 'Not enough RAM for the offline image and kernel. Use a larger VPS or Rescue Mode.'
    available_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    if [[ -n "$available_kb" ]]; then
        (( available_kb * 1024 >= archive_size + 64 * 1024 * 1024 )) || die 'Not enough available RAM to stage the installer. Stop memory-intensive services or use Rescue Mode.'
    fi

    kernel_args='rdinit=/init rootfstype=ramfs'
    read -r -a running_args < /proc/cmdline
    for argument in "${running_args[@]}"; do
        case "$argument" in
            console=*|earlycon=*|pci=*|acpi=*|iommu=*|intel_iommu=*|amd_iommu=*) kernel_args+=" $argument" ;;
        esac
    done
    if [[ "$kernel_args" != *' console='* ]]; then
        kernel_args+=' console=tty0'
    fi
}

load_live_installer() {
    [[ $(cat /sys/kernel/kexec_loaded) == 0 ]] || die 'Another kexec kernel was staged during preparation.'
    kexec -a --load "$kernel" --initrd="$ram_archive" --command-line="$kernel_args" || die 'The VPS or kernel does not allow loading the RAM installer. Use Rescue Mode.'
    kexec_loaded_by_us=1
    [[ $(cat /sys/kernel/kexec_loaded) == 1 ]] || die 'The RAM installer was not loaded successfully.'
}

unload_live_installer() {
    kexec -a --unload || die 'Could not unload the test RAM installer. Check the staged kernel before rebooting.'
    [[ $(cat /sys/kernel/kexec_loaded) == 0 ]] || die 'The test RAM installer remains loaded.'
    kexec_loaded_by_us=0
}

main() {
    local cmd

    while (( $# )); do
        case "$1" in
            --disk) [[ $# -ge 2 ]] || die '--disk requires a device.'; disk=$2; shift 2 ;;
            --address) [[ $# -ge 2 ]] || die '--address requires IPv4/CIDR.'; address=$2; shift 2 ;;
            --gateway) [[ $# -ge 2 ]] || die '--gateway requires IPv4.'; gateway=$2; shift 2 ;;
            --live) install_mode=live; shift ;;
            --rescue) install_mode=rescue; shift ;;
            --dhcp) network=dhcp; shift ;;
            --static) network=static; shift ;;
            --console-network) console_network=1; shift ;;
            --check) check_only=1; shift ;;
            -h|--help) usage; return ;;
            *) die "Unknown option: $1" ;;
        esac
    done
    if [[ -n "$address" || -n "$gateway" ]]; then
        [[ "$network" == static && -n "$address" && -n "$gateway" ]] || die 'Specify --static, --address and --gateway together.'
    fi

    check_platform
    for cmd in curl unzip sha256sum lsblk blockdev ip cmp dd stat awk od readlink losetup mount umount head; do
        command -v "$cmd" >/dev/null || die "Missing command: $cmd. Install curl, unzip, util-linux, iproute2 and coreutils."
    done
    if [[ "$install_mode" == live ]]; then
        command -v findmnt >/dev/null || die 'Live mode requires findmnt (util-linux).'
        select_live_disk
    else
        select_disk
        check_inactive_disk
    fi
    workdir=$(mktemp -d "${TMPDIR:-/tmp}/opsvault-chr.XXXXXXXX")
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    printf 'Target disk: %s | Mode: %s | Firmware: %s | Architecture: %s\n' "$disk" "$install_mode" "$firmware" "$(uname -m)"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT "$disk"
    detect_network
    if [[ "$network" == static ]]; then
        write_static_config
    else
        write_dhcp_config
    fi

    download_image
    prepare_network_image
    verify_prepared_boot_area
    if [[ "$install_mode" == live ]]; then
        prepare_live_installer
    else
        check_inactive_disk
    fi

    if (( check_only )); then
        if [[ "$install_mode" == live ]]; then
            load_live_installer
            unload_live_installer
        fi
        printf '\nCheck complete. No target disk data was changed.\n'
        return
    fi

    if [[ -n "${admin_password:-}" ]]; then
        printf '\nSave these RouterOS credentials for the first login:\n  User: admin\n  Password: %s\n' "$admin_password"
    else
        printf '\nThis image retains the factory admin login. Limit management access in the VPS firewall and set a password from the console at first boot.\n'
    fi

    printf '\nALL DATA on %s will be erased. Starting installation automatically.\n' "$disk"

    if [[ "$install_mode" == live ]]; then
        select_live_disk
        load_live_installer
        printf '\nThe VPS will shut down Linux cleanly, boot the installer in RAM, write and verify CHR, and then reboot automatically.\n'
        printf 'The SSH connection will close. Follow progress from the VPS console.\n'
        sync
        reboot_started=1
        if ! systemctl kexec; then
            reboot_started=0
            die 'Could not start the RAM installer via systemd.'
        fi
        return
    fi

    check_inactive_disk
    dd if="$disk" of=/dev/null bs=4096 count=1 iflag=direct status=none || die 'Cannot read the target disk without cache.'
    printf '\nWriting CHR %s...\n' "$version"
    if ! write_verified_disk "$image" "$disk" "$image_size" "$(blockdev --getsize64 "$disk")" "$workdir/boot-readback"; then
        printf 'Retrying the complete image write after a write or verification error...\n'
        write_verified_disk "$image" "$disk" "$image_size" "$(blockdev --getsize64 "$disk")" "$workdir/boot-readback" || die 'Disk write or read-back verification failed twice. Stay in Rescue Mode and do not reboot.'
    fi
    sync

    printf '\nCHR %s was written and verified byte-for-byte on %s.\n' "$version" "$disk"
    printf 'Disable Rescue Mode / detach the live ISO in the VPS panel, select the CHR disk as the boot disk, then run: reboot\n'
    printf 'Open the VPS console, log in as admin (initially no password), and set a strong password immediately.\n'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
