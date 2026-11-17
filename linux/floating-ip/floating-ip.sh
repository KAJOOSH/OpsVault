#!/usr/bin/env bash
# OpsVault floating-ip
set -euo pipefail

VERSION="2.0.1"
UPDATE_URL="https://raw.githubusercontent.com/KAJOOSH/OpsVault/refs/heads/main/linux/floating-ip/floating-ip.sh"
VERSION_URL="https://raw.githubusercontent.com/KAJOOSH/OpsVault/refs/heads/main/linux/floating-ip/VERSION"
INSTALL_PATH="/usr/local/bin/floating-ip"
CONFIG="/etc/netplan/60-floating-ip.yaml"
NETPLAN_ROOT="/"
STATE_DIR="/etc/floating-ip"
SNAT_CONFIG="$STATE_DIR/snat.tsv"
SERVICE_FILE="/etc/systemd/system/floating-ip-snat.service"
LOCK_FILE="/run/lock/floating-ip.lock"
CHAIN="OPSVAULT_FLOATING_IP"
INTERFACE="${FLOATING_IP_INTERFACE:-}"
WORKDIR=""

die() { echo "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: floating-ip <command>
  install                         Install/upgrade this downloaded script
  update                          Download and install a newer version
  version                         Show this script's version
  add <FLOATING_IP> [--snat]       Add an IP; optionally SNAT the main IP to it
  remove <FLOATING_IP>            Remove an IP and its SNAT mappings
  list                            Show configured floating IPs
  snat add <FLOATING_IP> [SOURCE]  Set/replace SNAT (SOURCE defaults to main IPv4)
  snat remove [SOURCE]            Remove SNAT (SOURCE defaults to main IPv4)
  snat list                       Show saved mappings and active rules
  snat restore                    Reapply saved mappings (also used at boot)

SOURCE accepts IPv4 or CIDR. The outgoing interface is detected automatically.
Set FLOATING_IP_INTERFACE to override interface detection.
No command is equivalent to install. Run as root, except help/version.
EOF
}

require_commands() {
    local command
    for command in "$@"; do
        command -v "$command" >/dev/null 2>&1 || die "Required command not found: $command"
    done
}

validate_ip() {
    local ip="$1" octet
    local -a octets
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Invalid IPv4: $ip"
    IFS='.' read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        [[ "$octet" == 0 || "$octet" != 0* ]] || die "IPv4 octets must not have leading zeros: $ip"
        (( 10#$octet <= 255 )) || die "Invalid IPv4: $ip"
    done
}

validate_interface() {
    [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,14}$ ]] || die "Invalid interface: $1"
}

normalize_source() {
    local source="$1" address prefix a b c d number mask
    address="${source%%/*}"
    prefix=32
    [[ "$source" != */* ]] || prefix="${source#*/}"
    validate_ip "$address"
    [[ "$prefix" =~ ^(0|[1-9]|[12][0-9]|3[0-2])$ ]] || die "Invalid CIDR: $source"
    IFS='.' read -r a b c d <<< "$address"
    number=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    number=$(( number & mask ))
    printf '%d.%d.%d.%d/%d\n' "$(( (number >> 24) & 255 ))" \
        "$(( (number >> 16) & 255 ))" "$(( (number >> 8) & 255 ))" "$(( number & 255 ))" "$prefix"
}

get_ips() {
    [[ -f "$CONFIG" ]] || return 0
    sed -nE 's/^[[:space:]]+- ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\/32$/\1/p' "$CONFIG"
}

has_ip() { get_ips | grep -Fxq -- "$1"; }

detect_main_ip() {
    local route source
    require_commands ip
    # Route lookup does not send packets. Detect before adding the floating IP.
    route=$(ip -4 route get 1.1.1.1 oif "$INTERFACE") || die "Cannot find the IPv4 route on $INTERFACE."
    source=$(awk '{for (i=1; i<NF; i++) if ($i == "src") {print $(i+1); exit}}' <<< "$route")
    [[ -n "$source" ]] || die "Route has no source IPv4. Supply SOURCE explicitly."
    validate_ip "$source"
    has_ip "$source" && die "Route selects a floating IP ($source). Supply the main IPv4 explicitly."
    echo "Detected main IPv4: $source ($INTERFACE)" >&2
    printf '%s\n' "$source"
}

atomic_copy() {
    local source="$1" target="$2" mode="$3" staged
    staged=$(mktemp "${target}.tmp.XXXXXX") || return 1
    if ! install -o root -g root -m "$mode" -- "$source" "$staged" || ! mv -f -- "$staged" "$target"; then
        rm -f -- "$staged"
        return 1
    fi
}

resolve_interface() {
    local route
    require_commands ip
    if [[ -z "$INTERFACE" ]]; then
        route=$(ip -4 route get 1.1.1.1) || die "Cannot detect the outgoing interface. Set FLOATING_IP_INTERFACE explicitly."
        INTERFACE=$(awk '{for (i=1; i<NF; i++) if ($i == "dev") {print $(i+1); exit}}' <<< "$route")
    fi
    validate_interface "$INTERFACE"
    ip link show dev "$INTERFACE" >/dev/null || die "Interface $INTERFACE does not exist."
}

has_live_ip() {
    local addresses
    addresses=$(ip -4 -o address show dev "$INTERFACE") || return 2
    awk -v cidr="$1/32" '$4 == cidr {found=1} END {exit !found}' <<< "$addresses"
}

prepare_netplan() {
    local addresses="$1" target="$2" directory file root="$WORKDIR/netplan-root"
    require_commands netplan python3
    for directory in lib etc run; do
        mkdir -p "$root/$directory/netplan" || return 1
        for file in "${NETPLAN_ROOT%/}/$directory/netplan/"*.yaml; do
            [[ -f "$file" ]] || continue
            [[ "$file" == "$CONFIG" ]] && continue
            cp -p -- "$file" "$root/$directory/netplan/" || return 1
        done
    done
    # Resolve against the base configuration, excluding our old overlay.
    netplan get --root-dir "$root" > "$WORKDIR/netplan.base" || return 1
    ip -j link show dev "$INTERFACE" > "$WORKDIR/link.json" || return 1
    python3 - "$WORKDIR/netplan.base" "$WORKDIR/link.json" "$CONFIG" \
        "$INTERFACE" "$addresses" "$target" "$WORKDIR/netplan.next" <<'PY'
import fnmatch
import ipaddress
import json
import pathlib
import sys

try:
    import yaml
except ImportError:
    sys.exit("ERROR: python3-yaml is required (normally installed with Netplan).")

base_path, link_path, config_path, interface, addresses_path, target, output = sys.argv[1:]
try:
    network = (yaml.safe_load(pathlib.Path(base_path).read_text()) or {}).get("network", {})
    link = json.loads(pathlib.Path(link_path).read_text())[0]
    matches = []
    for identifier, definition in network.get("ethernets", {}).items():
        match = definition.get("match", {})
        if match:
            # Renamed devices can retain a match.name for their original name.
            name_matches = definition.get("set-name") == interface or fnmatch.fnmatchcase(
                interface, match.get("name", interface)
            )
            mac_matches = match.get("macaddress", link.get("address", "")).lower() == link.get("address", "").lower()
            if name_matches and mac_matches:
                if "driver" in match:
                    raise ValueError("Driver-based matches need manual configuration.")
                matches.append((identifier, definition))
        elif identifier == interface:
            matches.append((identifier, definition))
    if len(matches) != 1:
        raise ValueError(f"Expected one existing Ethernet definition for {interface}; found {len(matches)}. No network settings were changed.")
    identifier, definition = matches[0]
    for address in definition.get("addresses", []):
        entries = address if isinstance(address, dict) else [address]
        if any(str(ipaddress.ip_interface(entry).ip) == target for entry in entries):
            raise ValueError("The requested IP belongs to the base network configuration; it cannot be managed as a floating IP.")
    current = pathlib.Path(config_path)
    if current.exists():
        content = current.read_text()
        previous = (yaml.safe_load(content) or {}).get("network", {}).get("ethernets", {})
        saved_interfaces = [line.split(":", 1)[1].strip() for line in content.splitlines()
                            if line.startswith("# interface:")]
        if saved_interfaces:
            if saved_interfaces != [interface]:
                raise ValueError("Existing floating IPs use another interface. Set FLOATING_IP_INTERFACE to that interface.")
        elif len(previous) != 1 or next(iter(previous)) not in (identifier, interface):
            raise ValueError("The legacy floating IP file uses another interface; inspect it before continuing.")
    addresses = [str(ipaddress.IPv4Address(line)) + "/32"
                 for line in pathlib.Path(addresses_path).read_text().splitlines() if line]
    overlay = {"network": {"version": 2, "ethernets": {identifier: {"addresses": addresses}}}}
    pathlib.Path(output).write_text(
        f"# Managed by OpsVault floating-ip\n# interface: {interface}\n"
        + yaml.safe_dump(overlay, sort_keys=False)
    )
except (ValueError, KeyError, IndexError, TypeError, AttributeError, OSError, yaml.YAMLError) as error:
    sys.exit(f"ERROR: Cannot prepare floating IP configuration: {error}")
PY
    [[ $? -eq 0 ]] || return 1
    if [[ -e "$root/run/netplan/$(basename "$CONFIG")" || -e "$root/lib/netplan/$(basename "$CONFIG")" ]]; then
        echo "ERROR: Another Netplan file shadows the floating IP file." >&2
        return 1
    fi
    cp -- "$WORKDIR/netplan.next" "$root/etc/netplan/$(basename "$CONFIG")" || return 1
    # Validate in isolation: never regenerate or apply the host's running network.
    netplan generate --root-dir "$root"
}

update_address() {
    local action="$1" target="$2" had_config=false had_address=false status
    prepare_netplan "$WORKDIR/addresses" "$target" || return 1
    if has_live_ip "$target"; then
        had_address=true
    else
        status=$?
        [[ "$status" -eq 1 ]] || return 1
    fi
    if [[ -f "$CONFIG" ]]; then
        had_config=true
        cp -p -- "$CONFIG" "$WORKDIR/netplan.previous" || return 1
        cp -p -- "$CONFIG" "$CONFIG.backup.$(date +%Y%m%d-%H%M%S).$$" || return 1
    fi
    mkdir -p "$(dirname "$CONFIG")" || return 1
    atomic_copy "$WORKDIR/netplan.next" "$CONFIG" 600 || return 1
    status=0
    if [[ "$action" == add ]]; then
        if [[ "$had_address" == false ]]; then
            ip -4 address add "$target/32" dev "$INTERFACE" || status=$?
        fi
        if [[ "$status" -eq 0 ]]; then
            has_live_ip "$target" || status=$?
        fi
    else
        if [[ "$had_address" == true ]]; then
            ip -4 address del "$target/32" dev "$INTERFACE" || status=$?
        fi
        if [[ "$status" -eq 0 ]]; then
            if has_live_ip "$target"; then status=1; else
                status=$?
                [[ "$status" -ne 1 ]] || status=0
            fi
        fi
    fi
    [[ "$status" -ne 0 ]] || return 0
    echo "Address change failed; restoring the previous floating IP configuration." >&2
    if [[ "$had_config" == true ]]; then
        atomic_copy "$WORKDIR/netplan.previous" "$CONFIG" 600 || return 1
    else
        rm -f -- "$CONFIG" || return 1
    fi
    if [[ "$action" == add && "$had_address" == false ]]; then
        if has_live_ip "$target"; then
            ip -4 address del "$target/32" dev "$INTERFACE" || echo "ERROR: Could not undo address addition." >&2
        fi
    elif [[ "$action" == remove && "$had_address" == true ]]; then
        if ! has_live_ip "$target"; then
            ip -4 address add "$target/32" dev "$INTERFACE" || echo "ERROR: Could not restore the floating address." >&2
        fi
    fi
    return 1
}

add_ip() {
    local ip="$1" route source
    validate_ip "$ip"
    if ! has_ip "$ip"; then
        route=$(ip -4 route get 1.1.1.1 oif "$INTERFACE") || return 1
        source=$(awk '{for (i=1; i<NF; i++) if ($i == "src") {print $(i+1); exit}}' <<< "$route")
        [[ "$source" != "$ip" ]] || die "The main IPv4 cannot be added as a floating IP."
    fi
    { get_ips; echo "$ip"; } | sort -Vu > "$WORKDIR/addresses"
    update_address add "$ip"
    echo "Configured $ip/32 on $INTERFACE."
}

require_snat_commands() { require_commands iptables iptables-restore; }

require_snat_setup() {
    require_snat_commands
    require_commands systemctl
    [[ -x "$INSTALL_PATH" ]] || die "Run 'install' first so the boot service can use $INSTALL_PATH."
    grep -Fxq '# OpsVault floating-ip' "$INSTALL_PATH" || die "Upgrade the installed script first."
}

prepare_snat_service() {
    require_snat_setup
    install -d -m 700 -o root -g root "$STATE_DIR"
    cat > "$WORKDIR/snat.service" <<EOF
[Unit]
Description=Restore OpsVault floating IP SNAT mappings
Wants=network-online.target
After=network-online.target netfilter-persistent.service ufw.service docker.service

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH snat restore
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    atomic_copy "$WORKDIR/snat.service" "$SERVICE_FILE" 644
    systemctl daemon-reload
    systemctl enable floating-ip-snat.service
}

apply_snat() {
    local config="$1" source target interface extra normalized
    require_snat_commands
    (
        printf '*nat\n:%s - [0:0]\n-F %s\n' "$CHAIN" "$CHAIN"
        while read -r source target interface extra; do
            [[ -n "$source" ]] || continue
            [[ -z "$extra" && -n "$target" && -n "$interface" ]] || die "Malformed SNAT configuration."
            normalized=$(normalize_source "$source") || return 1
            [[ "$normalized" == "$source" ]] || die "Noncanonical SNAT source: $source"
            validate_ip "$target"
            validate_interface "$interface"
            has_ip "$target" || die "SNAT target $target is not a configured floating IP."
            printf -- '-A %s -s %s -o %s -m conntrack --ctstate NEW -j SNAT --to-source %s\n' \
                "$CHAIN" "$source" "$interface" "$target"
        done < "$config"
        echo COMMIT
    ) > "$WORKDIR/snat.rules" || return 1
    # Only our chain is replaced. Other NAT/filter chains and policies are preserved.
    iptables-restore --wait 10 --noflush < "$WORKDIR/snat.rules" || return 1
    if ! iptables -w 10 -t nat -C POSTROUTING -m comment --comment opsvault-floating-ip -j "$CHAIN" 2>/dev/null; then
        iptables -w 10 -t nat -I POSTROUTING 1 -m comment --comment opsvault-floating-ip -j "$CHAIN" || return 1
    fi
}

commit_snat() {
    local next="$1" had_config=false
    : > "$WORKDIR/snat.previous"
    if [[ -f "$SNAT_CONFIG" ]]; then
        had_config=true
        cp -- "$SNAT_CONFIG" "$WORKDIR/snat.previous" || return 1
    fi
    atomic_copy "$next" "$SNAT_CONFIG" 600 || return 1
    if apply_snat "$SNAT_CONFIG"; then
        return 0
    fi
    echo "SNAT failed; restoring previous mappings." >&2
    atomic_copy "$WORKDIR/snat.previous" "$SNAT_CONFIG" 600 || return 1
    if ! apply_snat "$SNAT_CONFIG"; then
        echo "ERROR: SNAT rollback failed; run 'floating-ip snat restore' after fixing iptables." >&2
    fi
    [[ "$had_config" == true ]] || rm -f -- "$SNAT_CONFIG"
    return 1
}

snat_add() {
    local target="$1" source="$2"
    validate_ip "$target"
    has_ip "$target" || die "Add floating IP $target first."
    source=$(normalize_source "$source")
    [[ "$source" != "$target/32" ]] || die "SNAT source and target must differ."
    prepare_snat_service
    : > "$WORKDIR/snat.next"
    if [[ -f "$SNAT_CONFIG" ]]; then
        awk -v source="$source" -v interface="$INTERFACE" \
            '!($1 == source && $3 == interface)' "$SNAT_CONFIG" > "$WORKDIR/snat.next"
    fi
    printf '%s\t%s\t%s\n' "$source" "$target" "$INTERFACE" >> "$WORKDIR/snat.next"
    # More-specific CIDRs take priority over broader mappings.
    sort -t / -k2,2nr -s "$WORKDIR/snat.next" > "$WORKDIR/snat.sorted"
    commit_snat "$WORKDIR/snat.sorted"
    echo "SNAT: $source -> $target via $INTERFACE (saved for reboot)."
}

snat_remove() {
    local source
    source=$(normalize_source "$1")
    if [[ ! -f "$SNAT_CONFIG" ]] || ! awk -v s="$source" -v i="$INTERFACE" \
        '$1 == s && $3 == i {found=1} END {exit !found}' "$SNAT_CONFIG"; then
        echo "No SNAT mapping for $source on $INTERFACE."
        return 0
    fi
    awk -v s="$source" -v i="$INTERFACE" '!($1 == s && $3 == i)' "$SNAT_CONFIG" > "$WORKDIR/snat.next"
    commit_snat "$WORKDIR/snat.next"
    echo "Removed SNAT for $source on $INTERFACE."
}

remove_ip() {
    local ip="$1" removed_snat=false
    validate_ip "$ip"
    if has_ip "$ip"; then
        require_commands netplan python3 ip
    fi
    # Remove dependent SNAT rules before removing the address.
    if [[ -f "$SNAT_CONFIG" ]] && awk -v ip="$ip" '$2 == ip {found=1} END {exit !found}' "$SNAT_CONFIG"; then
        cp -- "$SNAT_CONFIG" "$WORKDIR/snat.before-remove"
        awk -v ip="$ip" '$2 != ip' "$SNAT_CONFIG" > "$WORKDIR/snat.next"
        commit_snat "$WORKDIR/snat.next"
        removed_snat=true
    fi
    if ! has_ip "$ip"; then
        echo "IP $ip is not configured."
        return 0
    fi
    get_ips | awk -v ip="$ip" '$0 != ip' > "$WORKDIR/addresses"
    if update_address remove "$ip"; then
        echo "Removed $ip/32 and its SNAT mappings."
    else
        if [[ "$removed_snat" == true ]]; then
            commit_snat "$WORKDIR/snat.before-remove" || echo "ERROR: Could not restore SNAT mappings." >&2
        fi
        return 1
    fi
}

file_version() { sed -nE 's/^VERSION="([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' "$1"; }

version_is_newer() {
    local next="$1" current="$2"
    [[ "$next" != "$current" && "$(printf '%s\n%s\n' "$current" "$next" | sort -V | tail -n 1)" == "$next" ]]
}

install_script() {
    local candidate="$1" next current=""
    [[ -s "$candidate" ]] || die "Downloaded script is empty."
    grep -Fxq '# OpsVault floating-ip' "$candidate" || die "Downloaded file is not an OpsVault floating-ip script."
    bash -n "$candidate" || die "Downloaded script has invalid Bash syntax."
    next=$(file_version "$candidate")
    [[ "$next" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Downloaded script has an invalid version."
    if [[ -f "$INSTALL_PATH" ]]; then
        current=$(file_version "$INSTALL_PATH")
        if [[ -n "$current" ]]; then
            if ! version_is_newer "$next" "$current"; then
                echo "Installed version $current is current or newer (download: $next)."
                return 0
            fi
        fi
        atomic_copy "$INSTALL_PATH" "$INSTALL_PATH.backup" 755
    fi
    mkdir -p "$(dirname "$INSTALL_PATH")"
    atomic_copy "$candidate" "$INSTALL_PATH" 755
    echo "Installed floating-ip $next (previous: ${current:-legacy/uninstalled})."
    echo "Netplan addresses and SNAT mappings are preserved."
}

download_file() {
    require_commands curl
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
        --connect-timeout 10 --max-time 120 --retry 2 "$1" -o "$2"
}

download_update() {
    local next current=""
    download_file "$VERSION_URL" "$WORKDIR/VERSION"
    next=$(sed 's/\r$//' "$WORKDIR/VERSION")
    [[ "$next" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "The remote VERSION file is invalid."
    if [[ -f "$INSTALL_PATH" ]]; then
        current=$(file_version "$INSTALL_PATH")
        if [[ -n "$current" ]] && ! version_is_newer "$next" "$current"; then
            echo "Installed version $current is current or newer (available: $next)."
            return 0
        fi
    fi
    download_file "$UPDATE_URL" "$WORKDIR/download.sh"
    [[ "$(file_version "$WORKDIR/download.sh")" == "$next" ]] || die "The downloaded script does not match VERSION; retry after the release is complete."
    install_script "$WORKDIR/download.sh"
}

main() {
    local command="${1:-install}" source
    case "$command" in
        version|--version) [[ $# -eq 1 ]] || { usage; exit 1; }; echo "$VERSION"; return ;;
        help|--help|-h) usage; return ;;
    esac
    [[ $EUID -eq 0 ]] || die "Run this script as root."
    umask 077
    [[ -z "$INTERFACE" ]] || validate_interface "$INTERFACE"
    require_commands flock
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec 9> "$LOCK_FILE"
    flock -x 9
    WORKDIR=$(mktemp -d /tmp/floating-ip.XXXXXXXX)
    trap 'rm -rf -- "$WORKDIR"' EXIT
    case "$command" in
        install)
            [[ $# -le 1 ]] || die "install takes no arguments."
            if [[ -f "${BASH_SOURCE[0]:-}" ]]; then
                install_script "${BASH_SOURCE[0]}"
            else
                download_update
            fi
            ;;
        update)
            [[ $# -eq 1 ]] || die "update takes no arguments."
            download_update
            ;;
        add)
            [[ $# -eq 2 || ( $# -eq 3 && "$3" == --snat ) ]] || { usage; exit 1; }
            validate_ip "$2"
            resolve_interface
            if [[ $# -eq 3 ]]; then
                require_commands netplan
                require_snat_commands
                source=$(detect_main_ip)
                [[ "$source" != "$2" ]] || die "Floating IP must differ from the main IPv4."
                require_snat_setup
            fi
            add_ip "$2"
            [[ $# -ne 3 ]] || snat_add "$2" "$source"
            ;;
        remove) [[ $# -eq 2 ]] || { usage; exit 1; }; resolve_interface; remove_ip "$2" ;;
        list) [[ $# -eq 1 ]] || { usage; exit 1; }; echo 'Floating IPs:'; get_ips ;;
        snat)
            case "${2:-}" in
                add)
                    [[ $# -eq 3 || $# -eq 4 ]] || { usage; exit 1; }
                    resolve_interface
                    source="${4:-}"
                    [[ -n "$source" ]] || source=$(detect_main_ip)
                    snat_add "$3" "$source"
                    ;;
                remove)
                    [[ $# -eq 2 || $# -eq 3 ]] || { usage; exit 1; }
                    resolve_interface
                    source="${3:-}"
                    [[ -n "$source" ]] || source=$(detect_main_ip)
                    snat_remove "$source"
                    ;;
                list)
                    [[ $# -eq 2 ]] || { usage; exit 1; }
                    echo 'Saved SNAT mappings (SOURCE -> FLOATING_IP via INTERFACE):'
                    if [[ -s "$SNAT_CONFIG" ]]; then
                        awk '{printf "%s -> %s via %s\n", $1, $2, $3}' "$SNAT_CONFIG"
                        require_snat_commands
                        iptables -w 10 -t nat -L "$CHAIN" -n -v
                    else
                        echo 'No saved SNAT mappings.'
                    fi
                    ;;
                restore)
                    [[ $# -eq 2 ]] || { usage; exit 1; }
                    [[ ! -f "$SNAT_CONFIG" ]] || apply_snat "$SNAT_CONFIG"
                    ;;
                *) usage; exit 1 ;;
            esac
            ;;
        *) usage; exit 1 ;;
    esac
}

main "$@"
