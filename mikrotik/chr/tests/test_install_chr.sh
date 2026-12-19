#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../install-chr.sh"

test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
workdir=$test_dir
disk=/dev/opsvault-test

expect_failure() {
    local expected=$1 output
    shift
    if output=$("$@" 2>&1); then
        printf 'Expected failure from %s\n' "$*" >&2
        exit 1
    fi
    [[ "$output" == *"$expected"* ]] || { printf '%s\n' "$output" >&2; exit 1; }
}

blockdev() {
    case "$1" in
        --getro) printf '%s\n' "${read_only:-0}" ;;
        --getss) printf '%s\n' "${sector_size:-512}" ;;
        --getsize64) printf '%s\n' 2147483648 ;;
        *) return 1 ;;
    esac
}

lsblk() { printf '%s\n' "$disk_listing"; }

# The old installer picked the first disk even if Linux was using it.
disk=
disk_listing='/dev/sda disk 0
/dev/vda disk 0'
expect_failure 'Select the intended system disk explicitly' select_disk
disk=/dev/opsvault-test
disk_listing='/dev/opsvault-test disk
/dev/opsvault-test1 part /'
expect_failure 'is in use (/)' check_inactive_disk
disk_listing='/dev/opsvault-test disk
/dev/opsvault-test1 part [SWAP]'
expect_failure 'is in use ([SWAP])' check_inactive_disk
disk_listing='/dev/opsvault-test disk
/dev/opsvault-test1 part
/dev/mapper/test lvm'
expect_failure 'active mapped/RAID device' check_inactive_disk
disk_listing='/dev/opsvault-test disk
/dev/opsvault-test1 part'
sector_size=4096
expect_failure '512-byte logical sectors' check_inactive_disk
sector_size=512
read_only=1
expect_failure 'is read-only' check_inactive_disk
read_only=0
check_inactive_disk

# Static networking must preserve the prefix and route to an off-link gateway.
mac=52:54:00:ab:cd:ef
dns_servers=192.0.2.53
address=192.0.2.10/24
gateway=192.0.2.1
write_static_config >/dev/null
grep -Fq 'address=192.0.2.10/24 interface=$wan' "$workdir/network.rsc"
grep -Fq 'mac-address="52:54:00:AB:CD:EF"' "$workdir/network.rsc"
grep -Fq '/ip/dns/set servers=192.0.2.53' "$workdir/network.rsc"
# CHR parses autorun.scr one line at a time. Preserve the variable scope of
# the complete network expression and include explicit statement separators.
(
    admin_password='test-only-password'
    write_firstboot_config > "$workdir/firstboot-test.rsc"
    [[ $(wc -l < "$workdir/firstboot-test.rsc") -eq 4 ]]
    grep -Eq '^\{.*:local wanIds .*;.*:local wan .*;.*ip/dhcp-client/disable \[find\];.*address=192\.0\.2\.10/24.*;.*ip/dns/set servers=192\.0\.2\.53;.*\} *$' "$workdir/firstboot-test.rsc"
)

address=192.0.2.10/32
gateway=203.0.113.1
write_static_config >/dev/null
grep -Fq 'address=192.0.2.10/32 network=203.0.113.1 interface=$wan' "$workdir/network.rsc"
grep -Fq 'dst-address=0.0.0.0/0 gateway=203.0.113.1' "$workdir/network.rsc"

address=192.0.2.10/24
write_static_config >/dev/null
grep -Fq 'dst-address=203.0.113.1/32 gateway=$wan scope=10' "$workdir/network.rsc"

address=192.0.2.256/24
expect_failure 'Invalid static IPv4 address' write_static_config
address=192.0.2.10/24
gateway=0.0.0.0
expect_failure 'Gateway must be a unicast IPv4 address' write_static_config

# Only DHCP evidence for the selected IPv4 uplink selects DHCP automatically.
dhcp_from_ip_state '2: eth0 inet 192.0.2.10/24 scope global dynamic eth0' 'default via 192.0.2.1 dev eth0'
dhcp_from_ip_state '2: eth0 inet 192.0.2.10/24 scope global eth0' 'default via 192.0.2.1 dev eth0 proto dhcp'
if dhcp_from_ip_state '2: eth0 inet 192.0.2.10/24 scope global eth0' 'default via 192.0.2.1 dev eth0 proto static'; then
    printf 'A manually configured IP was incorrectly classified as DHCP.\n' >&2
    exit 1
fi

nic_count=1
address=192.0.2.10/24
gateway=192.0.2.1
write_dhcp_config >/dev/null
[[ "$dhcp_needs_provisioning" == 0 ]]
grep -Fq 'mac-address="52:54:00:AB:CD:EF"' "$workdir/network.rsc"
grep -Fq 'add-default-route=yes use-peer-dns=yes dhcp-options=hostname,clientid disabled=no' "$workdir/network.rsc"
address=192.0.2.10/32
gateway=203.0.113.1
write_dhcp_config >/dev/null
[[ "$dhcp_needs_provisioning" == 1 ]]
grep -Fq 'network=$"gateway-address"' "$workdir/network.rsc"
address=192.0.2.10/24
gateway=192.0.2.1
dhcp_client_id=ff0011223300020000abcd
write_dhcp_config >/dev/null
[[ "$dhcp_needs_provisioning" == 1 ]]
grep -Fq 'code=61 value=0xff0011223300020000abcd' "$workdir/network.rsc"
grep -Fq 'dhcp-options=hostname,opsvault-clientid' "$workdir/network.rsc"
dhcp_client_id=

# Live mode must never accept a disk different from the active Linux root disk.
(
    disk=/dev/other
    disk_for_mount() { printf '%s\n' /dev/opsvault-test; }
    select_disk() { :; }
    expect_failure 'must replace the current Linux root disk' select_live_disk
)

# Parse the embedded early-userspace script as POSIX shell and ensure its
# check-only guard comes before the only destructive operations.
write_ram_init > "$workdir/ram-init"
sh -n "$workdir/ram-init"
guard_line=$(grep -n 'if \[ "$check_only" = 1 \]' "$workdir/ram-init" | cut -d: -f1)
write_line=$(grep -n 'if ! write_verified_disk /chr.img' "$workdir/ram-init" | cut -d: -f1)
(( guard_line < write_line ))
grep -Fq 'disk_tool_prefix=/bin/' "$workdir/ram-init"
grep -Fq '/bin/dd if="$target"' "$workdir/ram-init"
if grep -Fq 'wipefs --all' "$workdir/ram-init"; then
    printf 'The RAM installer erased the MBR before writing the image.\n' >&2
    exit 1
fi

# BIOS requires bootstrap code, one active partition, and the 55aa signature
# on both the MBR and the partition boot sector. Provisioning must preserve it.
firmware=BIOS
image="$workdir/boot-fixture.img"
image_size=4096
dd if=/dev/zero of="$image" bs=4096 count=1 status=none
printf '\372' | dd of="$image" bs=1 seek=0 conv=notrunc status=none
printf '\200\000\000\000\203\000\000\000\001\000\000\000\002\000\000\000' | dd of="$image" bs=1 seek=446 conv=notrunc status=none
printf '\125\252' | dd of="$image" bs=1 seek=510 conv=notrunc status=none
printf '\125\252' | dd of="$image" bs=1 seek=1022 conv=notrunc status=none
remember_boot_area
verify_prepared_boot_area
printf '\001' | dd of="$image" bs=1 seek=2048 conv=notrunc status=none
verify_prepared_boot_area
printf '\000\000' | dd of="$image" bs=1 seek=510 conv=notrunc status=none
expect_failure 'boot area changed' verify_prepared_boot_area
expect_failure 'no valid boot-sector signature' remember_boot_area

# A bad or substituted download must fail before any disk write.
image_suffix=
fetch() {
    case "$1" in
        */NEWESTa7.stable) printf '%s\n' "$test_release" ;;
        */chr-7.25.3.img.zip.sha256) printf '%064d  chr-7.25.3.img.zip\n' 0 ;;
        */chr-7.25.3.img.zip) printf 'damaged image' > "$3" ;;
        *) return 1 ;;
    esac
}
test_release='7.26rc2 1234567890'
expect_failure 'Unexpected stable version response' download_image
test_release='7.25.3 1234567890'
expect_failure 'SHA-256 mismatch' download_image

# The check-only entry point must never reach wipefs or dd.
(
    check_platform() { firmware=BIOS; image_suffix=; }
    select_disk() { :; }
    ip() { :; }
    losetup() { die 'losetup must not run in mocked check mode'; }
    mount() { die 'mount must not run in mocked check mode'; }
    umount() { :; }
    wipefs() { die 'wipefs must not run in check mode'; }
    dd() { die 'dd must not run in check mode'; }
    detect_network() { mac=52:54:00:ab:cd:ef; nic_count=1; }
    download_image() { :; }
    prepare_network_image() { :; }
    verify_prepared_boot_area() { :; }
    address=
    gateway=
    main --check --dhcp
)

(
    check_platform() { firmware=BIOS; image_suffix=; }
    select_live_disk() { :; }
    findmnt() { :; }
    ip() { :; }
    losetup() { die 'losetup must not run in mocked check mode'; }
    mount() { die 'mount must not run in mocked check mode'; }
    umount() { :; }
    wipefs() { die 'wipefs must not run in Linux live mode'; }
    dd() { die 'dd must not write the mounted disk'; }
    systemctl() { die 'check mode must not reboot Linux'; }
    detect_network() { mac=52:54:00:ab:cd:ef; nic_count=1; }
    download_image() { :; }
    prepare_network_image() { :; }
    verify_prepared_boot_area() { :; }
    prepare_live_installer() { touch "$test_dir/ram-prepared"; }
    load_live_installer() { [[ -f "$test_dir/ram-prepared" ]]; touch "$test_dir/kernel-loaded"; }
    unload_live_installer() { [[ -f "$test_dir/kernel-loaded" ]]; rm "$test_dir/kernel-loaded"; }
    address=
    gateway=
    main --live --check --dhcp
    [[ -f "$test_dir/ram-prepared" && ! -e "$test_dir/kernel-loaded" ]]
)

# Both installation modes must reach their respective handoffs without a tty
# or input. All destructive operations are mocked.
for mode in rescue live; do
    (
        check_platform() { firmware=BIOS; image_suffix=; }
        select_disk() { disk=/dev/opsvault-test; }
        select_live_disk() { select_disk; }
        check_inactive_disk() { :; }
        findmnt() { :; }
        ip() { :; }
        losetup() { die 'Unexpected loop setup'; }
        mount() { die 'Unexpected mount'; }
        umount() { :; }
        detect_network() { mac=52:54:00:ab:cd:ef; nic_count=1; }
        download_image() { version=7.25.3; image="$workdir/mock.img"; image_size=128; }
        prepare_network_image() { :; }
        verify_prepared_boot_area() { :; }
        prepare_live_installer() { :; }
        load_live_installer() { touch "$test_dir/live-loaded"; }
        systemctl() { [[ "$*" == kexec && -f "$test_dir/live-loaded" ]] || die 'Invalid reboot'; touch "$test_dir/live-reboot"; }
        wipefs() { die 'The MBR must not be erased before installation'; }
        dd() { [[ "$mode" == rescue && "$*" == 'if=/dev/opsvault-test of=/dev/null bs=4096 count=1 iflag=direct status=none' ]] || die 'Invalid direct read'; touch "$test_dir/rescue-read"; }
        blockdev() { [[ "$*" == '--getsize64 /dev/opsvault-test' ]] || die 'Invalid size check'; printf '%s\n' 2147483648; }
        write_verified_disk() { [[ "$mode" == rescue && -f "$test_dir/rescue-read" ]] || die 'Missing preflight read'; touch "$test_dir/rescue-verified"; }
        sync() { :; }
        address=
        gateway=
        main "--$mode" --dhcp </dev/null
        if [[ "$mode" == live ]]; then
            [[ -f "$test_dir/live-reboot" ]]
        else
            [[ -f "$test_dir/rescue-verified" ]]
        fi
    )
done

printf 'CHR installer regression tests passed.\n'
