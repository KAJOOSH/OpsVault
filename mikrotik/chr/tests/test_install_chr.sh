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
    wipefs() { die 'wipefs must not run in check mode'; }
    dd() { die 'dd must not run in check mode'; }
    detect_network() { :; }
    download_image() { :; }
    address=
    gateway=
    main --check --dhcp
)

printf 'CHR installer regression tests passed.\n'
