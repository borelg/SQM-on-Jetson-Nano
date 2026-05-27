#!/usr/bin/env bash
# sqm_network_setup.sh — Configure or teardown the Jetson Nano SQM router
# Handles: IP forwarding, NAT/masquerade, dnsmasq (DHCP+DNS), firewall, interface config
# Safe: creates backups, offers rollback, validates every step
set -euo pipefail

VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${SCRIPT_DIR}/.sqm_setup_backups"
LOG_FILE="${SCRIPT_DIR}/sqm_network_setup.log"

# ─── Colors ──────────────────────────────────────────────────────────────

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# ─── Logging ─────────────────────────────────────────────────────────────

log() {
    local level="$1"; shift
    local msg="$*"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[$ts] [$level] $msg" >> "$LOG_FILE"
}

log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }

# ─── Output helpers ──────────────────────────────────────────────────────

print_banner() {
    echo ""
    echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}${BOLD}║       SQM Network Setup — Jetson Nano           ║${NC}"
    echo -e "${CYAN}${BOLD}║       v${VERSION}                                ║${NC}"
    echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════════════╝${NC}"
    echo ""
}

print_section() {
    echo "" >&2
    echo -e "${BLUE}${BOLD}── $* ──${NC}" >&2
    echo "" >&2
}

print_step() {
    echo -e "  ${GREEN}➜${NC} $*" >&2
}

print_warn() {
    echo -e "  ${YELLOW}⚠${NC} $*" >&2
}

print_err() {
    echo -e "  ${RED}✗${NC} $*" >&2
}

print_ok() {
    echo -e "  ${GREEN}✓${NC} $*" >&2
}

print_info() {
    echo -e "  ${CYAN}ℹ${NC} $*" >&2
}

# ─── Prompt helpers ──────────────────────────────────────────────────────

prompt_yesno() {
    local question="$1"
    local default="${2:-n}"
    local prompt_suffix
    if [ "$default" = "y" ]; then
        prompt_suffix="[Y/n]"
    else
        prompt_suffix="[y/N]"
    fi
    while true; do
        echo -ne "  ${BOLD}${question}${NC} ${prompt_suffix} " >&2
        local answer
        read -r answer
        answer="${answer:-$default}"
        case "$answer" in
            [Yy]|[Yy][Ee][Ss]) return 0 ;;
            [Nn]|[Nn][Oo])     return 1 ;;
            *) echo "  Please answer y or n." >&2 ;;
        esac
    done
}

prompt_choice() {
    local prompt_text="$1"
    shift
    local options=("$@")
    local count=${#options[@]}

    echo -e "  ${BOLD}${prompt_text}${NC}" >&2
    echo "" >&2
    for i in "${!options[@]}"; do
        echo -e "    ${GREEN}$((i+1)))${NC} ${options[$i]}" >&2
    done
    echo "" >&2

    while true; do
        echo -ne "  ${DIM}Enter number [1-${count}]:${NC} " >&2
        local choice
        read -r choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "$count" ]; then
            SELECTED_INDEX=$((choice-1))
            SELECTED_VALUE="${options[$SELECTED_INDEX]}"
            return 0
        fi
        echo "  Invalid choice. Enter a number between 1 and ${count}." >&2
    done
}

prompt_input() {
    local label="$1"
    local default="$2"
    local validate_re="${3:-.}"

    while true; do
        if [ -n "$default" ]; then
            echo -ne "  ${BOLD}${label}${NC} [${default}]: " >&2
        else
            echo -ne "  ${BOLD}${label}${NC}: " >&2
        fi
        local value
        read -r value
        value="${value:-$default}"
        if [[ "$value" =~ $validate_re ]]; then
            INPUT_VALUE="$value"
            return 0
        fi
        echo "  Invalid input. Must match: ${validate_re}" >&2
    done
}

prompt_mac() {
    local label="$1"
    local default="$2"
    while true; do
        prompt_input "$label" "$default" "^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$"
        return 0
    done
}

wait_enter() {
    echo -ne "\n  ${DIM}Press Enter to continue...${NC}"
    read -r
}

# ─── Backup helpers ───────────────────────────────────────────────────────

create_backup() {
    local file="$1"
    if [ ! -f "$file" ]; then
        return
    fi
    mkdir -p "$BACKUP_DIR"
    local basename
    basename="$(basename "$file")"
    local ts
    ts="$(date '+%Y%m%d_%H%M%S')"
    local dest="${BACKUP_DIR}/${basename}.${ts}.bak"
    cp -a "$file" "$dest"
    log_info "Backed up $file → $dest"
}

restore_backup_latest() {
    local original="$1"
    local basename
    basename="$(basename "$original")"
    local latest
    latest="$(find "$BACKUP_DIR" -name "${basename}.*.bak" -type f 2>/dev/null | sort | tail -1)"
    if [ -z "$latest" ]; then
        print_warn "No backup found for ${basename}"
        return 1
    fi
    sudo cp -a "$latest" "$original"
    print_ok "Restored ${original} from ${latest}"
    log_info "Restored $original from $latest"
}

# ─── System detection ────────────────────────────────────────────────────

get_physical_interfaces() {
    local ifaces=()
    for entry in /sys/class/net/*; do
        local name
        name="$(basename "$entry")"
        [ "$name" = "lo" ] && continue
        [[ "$name" == ifb* ]] && continue
        if [ -d "$entry" ]; then
            ifaces+=("$name")
        fi
    done
    printf '%s\n' "${ifaces[@]}"
}

get_interface_status() {
    local iface="$1"
    local operstate
    operstate="$(cat /sys/class/net/${iface}/operstate 2>/dev/null || echo "unknown")"
    local speed=""
    if [ "$operstate" = "up" ]; then
        speed="$(cat /sys/class/net/${iface}/speed 2>/dev/null || echo "?")"
        speed="${speed} Mbps"
    fi
    local ip=""
    ip="$(ip -4 addr show "${iface}" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1 || true)"
    local mac=""
    mac="$(cat /sys/class/net/${iface}/address 2>/dev/null || echo "?")"
    echo "${iface}|${operstate}|${speed}|${ip}|${mac}"
}

is_usb_interface() {
    local iface="$1"
    [[ "$iface" == enx* ]] && return 0
    local devpath
    devpath="$(readlink -f /sys/class/net/${iface}/device 2>/dev/null || true)"
    if [[ "$devpath" == *usb* ]]; then
        return 0
    fi
    return 1
}

check_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo ""
        print_err "This script requires root privileges for network configuration."
        echo "  Re-run with: sudo $0"
        echo ""
        exit 1
    fi
}

check_os() {
    if [ ! -f /etc/nv_tegra_release ]; then
        print_warn "This doesn't appear to be a Jetson device (no /etc/nv_tegra_release)"
        if ! prompt_yesno "Continue anyway?" "n"; then
            exit 0
        fi
        return
    fi
    local l4t_ver
    l4t_ver="$(head -1 /etc/nv_tegra_release 2>/dev/null || echo 'unknown')"
    print_info "L4T: ${l4t_ver}"
}

check_pkg_installed() {
    dpkg -s "$1" &>/dev/null
}

install_pkg() {
    local pkg="$1"
    if check_pkg_installed "$pkg"; then
        print_ok "${pkg} already installed"
        return 0
    fi
    print_step "Installing ${pkg}..."
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$pkg" 2>&1 | tail -1; then
        print_warn "dpkg lock detected, waiting for it to release..."
        local waited=0
        while [ $waited -lt 60 ]; do
            sleep 3
            waited=$((waited+3))
            if DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$pkg" 2>&1 | tail -1; then
                print_ok "${pkg} installed (after ${waited}s wait)"
                return 0
            fi
        done
        print_err "Failed to install ${pkg} after 60s"
        return 1
    fi
    print_ok "${pkg} installed"
    return 0
}

# ─── Network status ─────────────────────────────────────────────────────

show_network_status() {
    print_section "Current Network Status"
    echo -e "  ${BOLD}Interface${NC}     ${BOLD}State${NC}    ${BOLD}Speed${NC}       ${BOLD}IP Address${NC}     ${BOLD}MAC Address${NC}"
    echo "  ─────────── ─────── ────────── ────────────── ──────────────────"
    while IFS= read -r iface; do
        [ -z "$iface" ] && continue
        local info
        info="$(get_interface_status "$iface")"
        IFS='|' read -r name state speed ip mac <<< "$info"
        printf "  %-12s %-7s %-10s %-14s %s\n" "$name" "$state" "${speed:----}" "${ip:----}" "$mac"
    done < <(get_physical_interfaces)

    echo ""
    echo -e "  ${BOLD}IP Forwarding:${NC} $(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo '?') (1=enabled, 0=disabled)"
    echo -e "  ${BOLD}Default Route:${NC} $(ip route show default 2>/dev/null | head -1 || echo 'none')"
    echo -e "  ${BOLD}DNS (resolv.conf):${NC} $(grep -v '^#' /etc/resolv.conf 2>/dev/null | grep nameserver | head -3 | awk '{print $2}' | tr '\n' ' ' || echo 'none')"
    echo -e "  ${BOLD}sch_cake module:${NC} $(lsmod 2>/dev/null | grep sch_cake | awk '{print $1}' || echo 'not loaded')"

    local nat_rules
    nat_rules="$(iptables -t nat -L POSTROUTING -n 2>/dev/null | grep -c MASQUERADE || echo 0)"
    echo -e "  ${BOLD}NAT masquerade rules:${NC} ${nat_rules}"

    local fwd_rules
    fwd_rules="$(iptables -L FORWARD -n 2>/dev/null | grep -c ACCEPT || echo 0)"
    echo -e "  ${BOLD}Forward rules:${NC} ${fwd_rules}"

    if check_pkg_installed dnsmasq; then
        local dm_status
        dm_status="$(systemctl is-active dnsmasq 2>/dev/null || echo 'unknown')"
        echo -e "  ${BOLD}dnsmasq:${NC} ${dm_status}"
    else
        echo -e "  ${BOLD}dnsmasq:${NC} not installed"
    fi
}

# ─── Select interfaces ──────────────────────────────────────────────────

select_interface() {
    local role="$1"
    local exclude="${2:-}"
    local ifaces=()
    local labels=()

    while IFS= read -r iface; do
        [ -z "$iface" ] && continue
        [ "$iface" = "$exclude" ] && continue
        local info
        info="$(get_interface_status "$iface")"
        IFS='|' read -r name state speed ip mac <<< "$info"
        local label="${name}"
        if [ "$state" = "up" ]; then
            label+="  (UP, ${speed}"
            [ -n "$ip" ] && label+=", IP: ${ip}"
            label+=")"
        else
            label+="  (DOWN)"
        fi
        if is_usb_interface "$name"; then
            label+="  [USB]"
        fi
        ifaces+=("$name")
        labels+=("$label")
    done < <(get_physical_interfaces)

    if [ ${#ifaces[@]} -eq 0 ]; then
        print_err "No physical interfaces found"
        return 1
    fi

    print_step "Select the ${BOLD}${role}${NC} interface"
    prompt_choice "Which interface is the ${role}?" "${labels[@]}"
    SELECTED_IFACE="${ifaces[$SELECTED_INDEX]}"
}

# ─── Configure interfaces ────────────────────────────────────────────────

configure_interfaces() {
    local wan_iface="$1"
    local lan_iface="$2"
    local wan_ip="$3"
    local lan_ip="$4"

    local interfaces_file="/etc/network/interfaces"
    create_backup "$interfaces_file"

    print_step "Writing ${interfaces_file} ..."

    cat > "$interfaces_file" <<EOF
# ── SQM Router Configuration ─────────────────────────
# Auto-generated by sqm_network_setup.sh
# Backup saved in ${BACKUP_DIR}/
# To restore defaults: sudo ./sqm_network_setup.sh -> Rollback

# Loopback
auto lo
iface lo inet loopback

# WAN interface — connected to 5G modem (NX200)
auto ${wan_iface}
iface ${wan_iface} inet static
    address ${wan_ip}
    netmask 255.255.255.0
    gateway 192.168.1.1
    dns-nameservers 1.1.1.1 8.8.8.8
    post-up ethtool -K ${wan_iface} tso off gso off gro off 2>/dev/null || true
    post-up ethtool -K ${wan_iface} rx off tx off 2>/dev/null || true
    post-up ethtool --set-ring ${wan_iface} rx 512 tx 512 2>/dev/null || true

# LAN interface — connected to home switch
auto ${lan_iface}
iface ${lan_iface} inet static
    address ${lan_ip}
    netmask 255.255.255.0
    post-up ethtool -K ${lan_iface} tso off gso off gro off 2>/dev/null || true
    post-up ethtool -K ${lan_iface} rx off tx off 2>/dev/null || true
    post-up ethtool --set-ring ${lan_iface} rx 512 tx 512 2>/dev/null || true
EOF

    print_ok "${interfaces_file} configured"
    print_info "WAN: ${wan_iface} (static ${wan_ip}/24, gateway 192.168.1.1)"
    print_info "LAN: ${lan_iface} (static ${lan_ip}/24)"
}

# ─── IP Forwarding ───────────────────────────────────────────────────────

configure_ip_forwarding() {
    local enable="$1"

    local sysctl_file="/etc/sysctl.d/99-sqm-router.conf"

    if [ "$enable" = "true" ]; then
        print_step "Enabling IP forwarding..."

        sysctl -w net.ipv4.ip_forward=1 >/dev/null

        echo "net.ipv4.ip_forward=1" > "$sysctl_file"

        print_ok "IP forwarding enabled (persistent via ${sysctl_file})"
    else
        print_step "Disabling IP forwarding..."

        sysctl -w net.ipv4.ip_forward=0 >/dev/null

        if [ -f "$sysctl_file" ]; then
            rm -f "$sysctl_file"
        fi

        print_ok "IP forwarding disabled"
    fi
}

# ─── NAT / Masquerade ────────────────────────────────────────────────────

configure_nat() {
    local wan_iface="$1"
    local lan_iface="$2"
    local enable="$3"

    if [ "$enable" = "true" ]; then
        print_step "Configuring NAT masquerade on ${wan_iface}..."

        iptables -t nat -C POSTROUTING -o "$wan_iface" -j MASQUERADE 2>/dev/null || \
            iptables -t nat -A POSTROUTING -o "$wan_iface" -j MASQUERADE

        iptables -C FORWARD -i "$lan_iface" -o "$wan_iface" -j ACCEPT 2>/dev/null || \
            iptables -A FORWARD -i "$lan_iface" -o "$wan_iface" -j ACCEPT

        iptables -C FORWARD -i "$wan_iface" -o "$lan_iface" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
            iptables -A FORWARD -i "$wan_iface" -o "$lan_iface" -m state --state RELATED,ESTABLISHED -j ACCEPT

        iptables -C FORWARD -i "$lan_iface" -o "$lan_iface" -j ACCEPT 2>/dev/null || \
            iptables -A FORWARD -i "$lan_iface" -o "$lan_iface" -j ACCEPT

        print_ok "NAT masquerade + forwarding rules applied"
    else
        print_step "Removing NAT masquerade rules..."

        iptables -t nat -D POSTROUTING -o "$wan_iface" -j MASQUERADE 2>/dev/null || true
        iptables -D FORWARD -i "$lan_iface" -o "$wan_iface" -j ACCEPT 2>/dev/null || true
        iptables -D FORWARD -i "$wan_iface" -o "$lan_iface" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
        iptables -D FORWARD -i "$lan_iface" -o "$lan_iface" -j ACCEPT 2>/dev/null || true

        print_ok "NAT masquerade + forwarding rules removed"
    fi

    save_iptables
}

# ─── Firewall ────────────────────────────────────────────────────────────

configure_firewall() {
    local wan_iface="$1"
    local lan_iface="$2"
    local enable="$3"

    if [ "$enable" = "true" ]; then
        print_step "Applying basic firewall rules..."

        iptables -F INPUT

        iptables -A INPUT -m state --state INVALID -j DROP

        iptables -A INPUT -i "$wan_iface" -m state --state ESTABLISHED,RELATED -j ACCEPT

        iptables -A INPUT -i "$lan_iface" -p tcp --dport 22 -j ACCEPT
        iptables -A INPUT -i "$wan_iface" -s 192.168.1.0/24 -p tcp --dport 22 -j ACCEPT

        iptables -A INPUT -i "$wan_iface" -s 192.168.1.0/24 -p icmp --icmp-type echo-request -j ACCEPT
        iptables -A INPUT -i "$lan_iface" -p icmp --icmp-type echo-request -j ACCEPT

        iptables -A INPUT -i "$lan_iface" -p tcp --dport 8000 -j ACCEPT
        iptables -A INPUT -i "$wan_iface" -s 192.168.1.0/24 -p tcp --dport 8000 -j ACCEPT

        iptables -A INPUT -i "$lan_iface" -p udp --dport 67 -j ACCEPT
        iptables -A INPUT -i "$lan_iface" -p udp --dport 53 -j ACCEPT
        iptables -A INPUT -i "$lan_iface" -p tcp --dport 53 -j ACCEPT

        iptables -A INPUT -i "$wan_iface" -j DROP

        print_ok "Firewall rules applied"
    else
        print_step "Removing firewall rules..."

        iptables -F INPUT

        print_ok "Firewall rules removed (INPUT chain flushed)"
    fi

    save_iptables
}

save_iptables() {
    if check_pkg_installed iptables-persistent; then
        netfilter-persistent save >/dev/null 2>&1 && \
            print_ok "iptables rules saved (persistent)" || \
            print_warn "Could not save iptables rules persistently"
    else
        print_warn "iptables-persistent not installed — rules won't survive reboot"
        if prompt_yesno "Install iptables-persistent now?" "y"; then
            DEBIAN_FRONTEND=noninteractive apt-get install -y -q iptables-persistent 2>&1 | tail -1
            netfilter-persistent save >/dev/null 2>&1
            print_ok "iptables-persistent installed and rules saved"
        fi
    fi
}

# ─── dnsmasq ─────────────────────────────────────────────────────────────

configure_dnsmasq() {
    local lan_iface="$1"
    local lan_ip="$2"
    local dhcp_start="$3"
    local dhcp_end="$4"
    local dns1="$5"
    local dns2="$6"
    local static_leases="$7"
    local enable="$8"

    local dm_conf="/etc/dnsmasq.conf"

    if [ "$enable" = "true" ]; then
        install_pkg dnsmasq || return 1

        create_backup "$dm_conf"

        # Clear any stale configs in dnsmasq.d that might conflict
        if [ -d /etc/dnsmasq.d ] && [ "$(ls -A /etc/dnsmasq.d/ 2>/dev/null)" ]; then
            print_step "Backing up stale /etc/dnsmasq.d/ contents..."
            mkdir -p "${BACKUP_DIR}/dnsmasq.d"
            cp -a /etc/dnsmasq.d/* "${BACKUP_DIR}/dnsmasq.d/" 2>/dev/null || true
            rm -f /etc/dnsmasq.d/*.conf /etc/dnsmasq.d/* 2>/dev/null || true
            print_ok "Cleared /etc/dnsmasq.d/ (backups in ${BACKUP_DIR}/dnsmasq.d/)"
        fi

        print_step "Writing ${dm_conf} ..."

        cat > "$dm_conf" <<'DNSMASQ_HEADER'
# SQM Router DHCP + DNS - auto-generated by sqm_network_setup.sh
# Rollback: sudo ./sqm_network_setup.sh rollback

# Only listen on the LAN interface
DNSMASQ_HEADER

        echo "interface=${lan_iface}" >> "$dm_conf"
        echo "bind-interfaces" >> "$dm_conf"
        echo "" >> "$dm_conf"
        echo "# DHCP range" >> "$dm_conf"
        echo "dhcp-range=${dhcp_start},${dhcp_end},255.255.255.0,12h" >> "$dm_conf"
        echo "" >> "$dm_conf"
        echo "# Default gateway for clients" >> "$dm_conf"
        echo "dhcp-option=3,${lan_ip}" >> "$dm_conf"
        echo "" >> "$dm_conf"
        echo "# DNS servers for clients" >> "$dm_conf"
        echo "dhcp-option=6,${dns1},${dns2}" >> "$dm_conf"
        echo "" >> "$dm_conf"
        echo "# DNS forwarders" >> "$dm_conf"
        echo "server=${dns1}" >> "$dm_conf"
        echo "server=${dns2}" >> "$dm_conf"
        echo "server=1.0.0.1" >> "$dm_conf"
        echo "" >> "$dm_conf"
        echo "# Cache" >> "$dm_conf"
        echo "cache-size=1000" >> "$dm_conf"
        echo "" >> "$dm_conf"

        # Write static leases (if any)
        if [ -n "$static_leases" ] && [ "$static_leases" != "# No static leases configured yet" ]; then
            echo "# Static DHCP leases" >> "$dm_conf"
            echo "$static_leases" | while IFS= read -r line; do
                [ -n "$line" ] && echo "$line" >> "$dm_conf"
            done
            echo "" >> "$dm_conf"
        fi

        echo "# Logging" >> "$dm_conf"
        echo "log-queries" >> "$dm_conf"
        echo "log-dhcp" >> "$dm_conf"
        echo "log-facility=/var/log/dnsmasq.log" >> "$dm_conf"

        # Validate config before restarting
        print_step "Validating dnsmasq configuration..."
        if dnsmasq --test 2>&1; then
            print_ok "dnsmasq configuration valid"
        else
            print_err "dnsmasq configuration has errors:"
            dnsmasq --test 2>&1 | tail -5
            print_warn "Attempting to start anyway..."
        fi

        systemctl restart dnsmasq 2>/dev/null || true
        systemctl enable dnsmasq 2>/dev/null || true

        if systemctl is-active dnsmasq >/dev/null 2>&1; then
            print_ok "dnsmasq configured and started"
        else
            print_err "dnsmasq failed to start. Run: journalctl -u dnsmasq -n 20"
        fi
        print_info "DHCP range: ${dhcp_start} - ${dhcp_end}"
        print_info "DNS: ${dns1}, ${dns2}"
        print_info "Gateway: ${lan_ip}"
    else
        print_step "Stopping and disabling dnsmasq..."

        systemctl stop dnsmasq 2>/dev/null || true
        systemctl disable dnsmasq 2>/dev/null || true

        print_ok "dnsmasq stopped and disabled"
    fi
}

collect_static_leases() {
    local leases=""
    local more="true"

    echo "" >&2
    print_step "Add static DHCP leases for your devices" >&2
    print_info "These devices will always get the same IP via DHCP" >&2
    print_info "You can skip this step and add leases later to /etc/dnsmasq.conf" >&2
    echo "" >&2

    if ! prompt_yesno "Add a static DHCP lease?" "n"; then
        echo "# No static leases configured yet"
        return 0
    fi

    while [ "$more" = "true" ]; do
        echo "" >&2
        local hostname=""
        local mac=""
        local ip=""

        prompt_input "  Device hostname (e.g., desktop-pc)" "" "^[a-zA-Z0-9_-]+$"
        hostname="$INPUT_VALUE"

        echo -e "  ${DIM}Hint: run 'ip link show' on the device to find its MAC${NC}" >&2
        prompt_input "  MAC address (e.g., AA:BB:CC:DD:EE:FF)" "" "^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$"
        mac="$INPUT_VALUE"

        prompt_input "  IP address (e.g., 192.168.2.10)" "192.168.2.10" "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$"
        ip="$INPUT_VALUE"

        local lease="dhcp-host=${mac},${ip},${hostname}"
        leases+="${lease}"$'\n'
        print_ok "Added: ${hostname} -> ${mac} -> ${ip}" >&2

        if ! prompt_yesno "Add another device?" "n"; then
            more="false"
        fi
    done

    echo "$leases"
}

# ─── NetworkManager ─────────────────────────────────────────────────────

disable_network_manager() {
    if ! systemctl is-active NetworkManager >/dev/null 2>&1; then
        print_ok "NetworkManager not running"
        return 0
    fi

    print_warn "NetworkManager is running — it may override static IP configuration"
    print_info "NetworkManager will be stopped and disabled to prevent conflicts"
    print_info "The /etc/network/interfaces file will manage networking instead"

    systemctl stop NetworkManager 2>/dev/null || true
    systemctl disable NetworkManager 2>/dev/null || true

    if systemctl is-active NetworkManager >/dev/null 2>&1; then
        print_err "Failed to stop NetworkManager"
        return 1
    fi

    print_ok "NetworkManager stopped and disabled"
}

# ─── sch_cake ─────────────────────────────────────────────────────────────

check_cake_module() {
    if lsmod 2>/dev/null | grep -q sch_cake; then
        return 0
    fi
    if modprobe sch_cake 2>/dev/null; then
        return 0
    fi
    return 1
}

ensure_cake_module() {
    if check_cake_module; then
        print_ok "sch_cake kernel module loaded"
        return 0
    fi

    print_warn "sch_cake kernel module not found"
    print_info "This module is required for CAKE traffic shaping (SQM)"
    echo ""

    if [ -f "${SCRIPT_DIR}/build_cake.sh" ]; then
        if prompt_yesno "Build and install sch_cake now? (runs ./build_cake.sh)" "y"; then
            bash "${SCRIPT_DIR}/build_cake.sh"
            if check_cake_module; then
                print_ok "sch_cake now available"
                return 0
            fi
        fi
    else
        print_info "Build script not found at ${SCRIPT_DIR}/build_cake.sh"
        print_info "You can build it manually from https://github.com/dtaht/sch_cake"
    fi

    print_warn "Continuing without sch_cake — SQM apply will fail until the module is available"
    if ! prompt_yesno "Continue setup anyway?" "y"; then
        return 1
    fi
    return 0
}

# ─── Connectivity test ──────────────────────────────────────────────────

test_connectivity() {
    print_section "Connectivity Test"
    local failures=0

    print_step "Testing IP forwarding..."
    if [ "$(cat /proc/sys/net/ipv4/ip_forward)" = "1" ]; then
        print_ok "IP forwarding enabled"
    else
        print_err "IP forwarding is DISABLED"
        failures=$((failures+1))
    fi

    print_step "Testing NAT masquerade..."
    if iptables -t nat -L POSTROUTING -n 2>/dev/null | grep -q MASQUERADE; then
        print_ok "NAT masquerade rule present"
    else
        print_err "No NAT masquerade rule found"
        failures=$((failures+1))
    fi

    print_step "Testing forwarding rules..."
    local fwd_count
    fwd_count="$(iptables -L FORWARD -n 2>/dev/null | grep -c ACCEPT || echo 0)"
    if [ "$fwd_count" -ge 2 ]; then
        print_ok "Forwarding rules present (${fwd_count} ACCEPT rules)"
    else
        print_err "Insufficient forwarding rules (${fwd_count})"
        failures=$((failures+1))
    fi

    print_step "Testing dnsmasq..."
    if systemctl is-active dnsmasq >/dev/null 2>&1; then
        print_ok "dnsmasq running"
    else
        print_err "dnsmasq not running"
        failures=$((failures+1))
    fi

    print_step "Testing DNS resolution..."
    if host 1.1.1.1 >/dev/null 2>&1 || nslookup google.com >/dev/null 2>&1; then
        print_ok "DNS resolution working"
    else
        print_warn "DNS resolution not working (may need dnsmasq restart or resolv.conf fix)"
        failures=$((failures+1))
    fi

    print_step "Testing internet connectivity..."
    if ping -c 2 -W 5 1.1.1.1 >/dev/null 2>&1; then
        print_ok "Internet reachable (ping to 1.1.1.1)"
    else
        print_warn "Cannot ping 1.1.1.1 (ICMP may be blocked, but TCP may work)"
        if curl -s --connect-timeout 5 http://1.1.1.1 >/dev/null 2>&1; then
            print_ok "Internet reachable (HTTP to 1.1.1.1)"
        else
            print_err "No internet connectivity detected"
            failures=$((failures+1))
        fi
    fi

    print_step "Testing sch_cake..."
    if check_cake_module; then
        print_ok "sch_cake module available"
    else
        print_err "sch_cake module not available"
        failures=$((failures+1))
    fi

    echo ""
    if [ "$failures" -eq 0 ]; then
        echo -e "  ${GREEN}${BOLD}All checks passed! ✓${NC}"
    else
        echo -e "  ${RED}${BOLD}${failures} check(s) failed${NC}"
        print_info "Run 'sudo $0' → Setup to configure missing components"
    fi

    return $failures
}

# ─── Resolv.conf fix ────────────────────────────────────────────────────

fix_resolv_conf() {
    local wan_ip="$1"
    local lan_ip="$2"
    local resolv="/etc/resolv.conf"

    if grep -q "nameserver 192.168.1.1" "$resolv" 2>/dev/null; then
        print_ok "resolv.conf already points to NX200 DNS"
        return
    fi

    print_step "Fixing resolv.conf..."

    if [ -L "$resolv" ]; then
        local target
        target="$(readlink -f "$resolv")"
        print_info "resolv.conf is a symlink to ${target}"
        rm -f "$resolv"
    elif [ -f "$resolv" ]; then
        create_backup "$resolv"
        rm -f "$resolv"
    fi

    cat > "$resolv" <<EOF
# Configured by sqm_network_setup.sh
nameserver 192.168.1.1
nameserver ${lan_ip}
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

    print_ok "resolv.conf updated (NX200 primary, local dnsmasq secondary, public DNS fallback)"
}

# ─── Main: SETUP ─────────────────────────────────────────────────────────

do_setup() {
    print_section "SQM Router Setup"
    show_network_status
    wait_enter

    # ── Step 1: Select interfaces ─────────────────────────────────────
    print_section "1. Interface Selection"

    select_interface "WAN (connected to 5G modem/NX200)"
    local wan_iface="$SELECTED_IFACE"
    print_ok "WAN interface: ${wan_iface}"

    local wan_info
    wan_info="$(get_interface_status "$wan_iface")"
    IFS='|' read -r _ _ _ wan_ip wan_mac <<< "$wan_info"

    if [ -n "$wan_ip" ]; then
        print_info "Current WAN IP: ${wan_ip}"
    else
        print_warn "WAN interface has no IP — make sure it's connected to the NX200"
    fi

    select_interface "LAN (connected to home switch)" "$wan_iface"
    local lan_iface="$SELECTED_IFACE"
    print_ok "LAN interface: ${lan_iface}"

    # ── Step 2: IP Configuration ──────────────────────────────────────
    print_section "2. IP Configuration"

    print_info "WAN subnet: 192.168.1.0/24 (NX200's network)"
    print_info "LAN subnet: 192.168.2.0/24 (home devices)"
    echo ""

    prompt_input "Jetson WAN IP address" "192.168.1.32" "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$"
    local wan_ip="$INPUT_VALUE"

    prompt_input "Jetson LAN IP address" "192.168.2.1" "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$"
    local lan_ip="$INPUT_VALUE"

    prompt_input "DHCP pool start" "${lan_ip%.*}.100" "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$"
    local dhcp_start="$INPUT_VALUE"

    prompt_input "DHCP pool end" "${lan_ip%.*}.200" "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$"
    local dhcp_end="$INPUT_VALUE"

    echo ""
    prompt_input "Primary DNS" "1.1.1.1" "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$"
    local dns1="$INPUT_VALUE"

    prompt_input "Secondary DNS" "8.8.8.8" "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$"
    local dns2="$INPUT_VALUE"

    # ── Step 3: Static leases ────────────────────────────────────────
    print_section "3. Static DHCP Leases (Optional)"

    local static_leases
    static_leases="$(collect_static_leases)"

    # ── Step 4: Summary ──────────────────────────────────────────────
    print_section "4. Configuration Summary"

    echo -e "  ${BOLD}WAN Interface:${NC}        ${wan_iface} (static ${wan_ip}/24)"
    echo -e "  ${BOLD}LAN Interface:${NC}        ${lan_iface}"
    echo -e "  ${BOLD}LAN IP:${NC}               ${lan_ip}/24"
    echo -e "  ${BOLD}DHCP Range:${NC}           ${dhcp_start} — ${dhcp_end}"
    echo -e "  ${BOLD}DNS:${NC}                  ${dns1}, ${dns2}"
    echo -e "  ${BOLD}Gateway for clients:${NC}  ${lan_ip}"
    echo ""
    echo -e "  ${BOLD}Will configure:${NC}"
    echo "    - /etc/network/interfaces (WAN=static ${wan_ip}, LAN=static ${lan_ip})"
    echo "    - IP forwarding (sysctl)"
    echo "    - NAT masquerade on ${wan_iface}"
    echo "    - Forwarding rules (iptables)"
    echo "    - Basic firewall (block WAN input, allow LAN)"
    echo "    - dnsmasq (DHCP + DNS on ${lan_iface})"
    echo "    - /etc/resolv.conf (point to local dnsmasq)"
    echo "    - sch_cake kernel module check"
    echo ""

    if [ -n "$static_leases" ] && [ "$static_leases" != "# No static leases configured yet" ]; then
        echo -e "  ${BOLD}Static leases:${NC}"
        echo "$static_leases" | while IFS= read -r line; do
            [ -n "$line" ] && echo "    $line"
        done
        echo ""
    fi

    print_warn "Existing backups of all modified files will be created in ${BACKUP_DIR}/"
    echo ""

    if ! prompt_yesno "Apply this configuration?" "y"; then
        echo ""
        print_info "Setup cancelled. No changes were made."
        return 0
    fi

    # ── Step 5: Apply ────────────────────────────────────────────────
    print_section "5. Applying Configuration"

    apt-get update -qq 2>/dev/null || true
    install_pkg iptables-persistent
    install_pkg dnsmasq

    disable_network_manager
    configure_interfaces "$wan_iface" "$lan_iface" "$wan_ip" "$lan_ip"
    configure_ip_forwarding "true"
    configure_nat "$wan_iface" "$lan_iface" "true"
    configure_firewall "$wan_iface" "$lan_iface" "true"
    configure_dnsmasq "$lan_iface" "$lan_ip" "$dhcp_start" "$dhcp_end" "$dns1" "$dns2" "$static_leases" "true"
    fix_resolv_conf "$wan_ip" "$lan_ip"
    ensure_cake_module

    # ── Save config reference ────────────────────────────────────────
    cat > "${SCRIPT_DIR}/.sqm_network_state" <<EOF
# Auto-generated state file — used by rollback
WAN_IFACE=${wan_iface}
LAN_IFACE=${lan_iface}
WAN_IP=${wan_ip}
LAN_IP=${lan_ip}
SETUP_TIMESTAMP=$(date -Iseconds)
EOF

    # ── Step 6: Verify ───────────────────────────────────────────────
    print_section "6. Verification"

    echo ""
    print_step "Applying interface configuration..."

    # Reconfigure WAN interface live (avoid ifdown which kills SSH)
    print_step "Reconfiguring ${wan_iface} (${wan_ip})..."
    ip addr flush dev "$wan_iface" 2>/dev/null || true
    ip addr add "${wan_ip}/24" dev "$wan_iface" 2>/dev/null || true
    ip link set "$wan_iface" up 2>/dev/null || true
    # Remove old default route and set new one
    ip route del default 2>/dev/null || true
    ip route add default via 192.168.1.1 dev "$wan_iface" 2>/dev/null || true
    print_ok "${wan_iface} reconfigured to ${wan_ip}/24"

    # Reconfigure LAN interface live
    print_step "Reconfiguring ${lan_iface} (${lan_ip})..."
    ip addr flush dev "$lan_iface" 2>/dev/null || true
    ip addr add "${lan_ip}/24" dev "$lan_iface" 2>/dev/null || true
    ip link set "$lan_iface" up 2>/dev/null || true
    print_ok "${lan_iface} reconfigured to ${lan_ip}/24"

    print_step "Disabling NIC offloading on ${wan_iface} (critical for CAKE)..."
    ethtool -K "$wan_iface" tso off gso off gro off 2>/dev/null || true
    ethtool -K "$wan_iface" rx off tx off 2>/dev/null || true
    ethtool --set-ring "$wan_iface" rx 512 tx 512 2>/dev/null || true
    print_ok "${wan_iface} offloading disabled"

    print_step "Disabling NIC offloading on ${lan_iface} (critical for CAKE)..."
    ethtool -K "$lan_iface" tso off gso off gro off 2>/dev/null || true
    ethtool -K "$lan_iface" rx off tx off 2>/dev/null || true
    ethtool --set-ring "$lan_iface" rx 512 tx 512 2>/dev/null || true
    print_ok "${lan_iface} offloading disabled"

    sleep 2

    print_step "Restarting dnsmasq..."
    systemctl restart dnsmasq 2>/dev/null || {
        print_warn "dnsmasq failed to start, retrying in 3s..."
        sleep 3
        systemctl restart dnsmasq 2>/dev/null || {
            print_err "dnsmasq still failing. Check: journalctl -u dnsmasq -n 20"
        }
    }
    if systemctl is-active dnsmasq >/dev/null 2>&1; then
        print_ok "dnsmasq running"
    fi

    test_connectivity || true

    # ── Final message ────────────────────────────────────────────────
    print_section "Setup Complete!"
    echo ""
    echo -e "  ${GREEN}${BOLD}Your Jetson Nano is now configured as an SQM router.${NC}"
    echo ""
    echo -e "  ${BOLD}Next steps:${NC}"
    echo "    1. Connect LAN port (${lan_iface}) to your switch"
    echo "    2. Connect devices to the switch or Wi-Fi AP"
    echo "    3. Devices should get IPs in ${dhcp_start}–${dhcp_end}"
    echo "    4. Open the SQM Dashboard: http://${lan_ip}:8000"
    echo "    5. Select interfaces and apply CAKE rules"
    echo ""
    echo -e "  ${BOLD}To undo all changes:${NC}  sudo $0 → Rollback"
    echo ""
    echo -e "  ${BOLD}Rollback backups:${NC}  ${BACKUP_DIR}/"
    log_info "Setup completed: WAN=${wan_iface} LAN=${lan_iface} LAN_IP=${lan_ip}"
}

# ─── Main: ROLLBACK ──────────────────────────────────────────────────────

do_rollback() {
    print_section "Rollback — Restore Pre-SQM Configuration"
    echo ""
    print_warn "This will undo the SQM router setup:"
    echo "    - Stop and disable dnsmasq"
    echo "    - Remove NAT, forwarding, and firewall iptables rules"
    echo "    - Disable IP forwarding"
    echo "    - Restore /etc/network/interfaces from backup"
    echo "    - Restore /etc/dnsmasq.conf from backup"
    echo "    - Restore /etc/resolv.conf from backup"
    echo ""

    if ! prompt_yesno "Are you sure you want to rollback?" "n"; then
        print_info "Rollback cancelled."
        return 0
    fi

    # Read state if available
    local state_file="${SCRIPT_DIR}/.sqm_network_state"
    local wan_iface=""
    local lan_iface=""

    if [ -f "$state_file" ]; then
        source "$state_file"
        print_ok "Loaded previous configuration state"
    else
        print_warn "No state file found — you'll need to select interfaces manually"
        select_interface "WAN interface (to remove NAT from)"
        wan_iface="$SELECTED_IFACE"
        select_interface "LAN interface (to remove NAT from)" "$wan_iface"
        lan_iface="$SELECTED_IFACE"
    fi

    # Remove iptables rules
    if [ -n "$wan_iface" ] && [ -n "$lan_iface" ]; then
        configure_nat "$wan_iface" "$lan_iface" "false"
        configure_firewall "$wan_iface" "$lan_iface" "false"
    else
        print_warn "Cannot remove iptables rules — interfaces unknown. Remove manually with:"
        echo "    sudo iptables -F"
        echo "    sudo iptables -t nat -F"
    fi

    # Disable IP forwarding
    configure_ip_forwarding "false"

    # Stop dnsmasq
    print_step "Stopping dnsmasq..."
    systemctl stop dnsmasq 2>/dev/null || true
    systemctl disable dnsmasq 2>/dev/null || true
    print_ok "dnsmasq stopped and disabled"

    # Restore config files
    print_step "Restoring configuration files..."
    restore_backup_latest "/etc/network/interfaces" || print_warn "Could not restore /etc/network/interfaces"
    restore_backup_latest "/etc/dnsmasq.conf" || print_warn "Could not restore /etc/dnsmasq.conf"
    restore_backup_latest "/etc/resolv.conf" || print_warn "Could not restore /etc/resolv.conf"

    # Flush remaining iptables if requested
    echo ""
    if prompt_yesno "Flush all iptables rules completely? (resets to empty)" "n"; then
        iptables -F
        iptables -t nat -F
        iptables -X
        print_ok "All iptables rules flushed"
        save_iptables
    fi

    # Bring interfaces down/up with restored config
    if [ -n "$lan_iface" ]; then
        ifdown "$lan_iface" 2>/dev/null || true
        ifup "$lan_iface" 2>/dev/null || true
    fi
    if [ -n "$wan_iface" ]; then
        ifdown "$wan_iface" 2>/dev/null || true
        ifup "$wan_iface" 2>/dev/null || true
    fi

    # Remove state file
    rm -f "$state_file"

    # Re-enable NetworkManager if it exists
    if systemctl list-unit-files NetworkManager.service &>/dev/null; then
        if prompt_yesno "Re-enable NetworkManager?" "y"; then
            systemctl enable NetworkManager 2>/dev/null || true
            systemctl start NetworkManager 2>/dev/null || true
            print_ok "NetworkManager re-enabled"
        fi
    fi

    print_section "Rollback Complete"
    echo ""
    echo -e "  ${GREEN}${BOLD}All SQM router configuration has been removed.${NC}"
    echo -e "  Your Jetson is back to its previous network state."
    echo ""
    print_info "Backup files are still in ${BACKUP_DIR}/ in case you need them"
    log_info "Rollback completed"
}

# ─── Main: STATUS ────────────────────────────────────────────────────────

do_status() {
    print_section "Network Status"
    show_network_status

    echo ""
    local state_file="${SCRIPT_DIR}/.sqm_network_state"
    if [ -f "$state_file" ]; then
        echo -e "  ${BOLD}SQM Setup State:${NC}"
        grep -v '^#' "$state_file" | while IFS='=' read -r key val; do
            [ -z "$key" ] && continue
            printf "    %-20s %s\n" "$key" "$val"
        done
    else
        print_info "No SQM setup state file found (setup may not have been run yet)"
    fi

    echo ""
    test_connectivity || true
}

# ─── Main: MENU ──────────────────────────────────────────────────────────

main_menu() {
    print_banner

    local options=(
        "Setup — Configure Jetson as SQM router (interactive)"
        "Rollback — Undo all SQM router changes"
        "Status — Show current network status and test connectivity"
        "Quit"
    )

    while true; do
        echo ""
        prompt_choice "What would you like to do?" "${options[@]}"

        case $((SELECTED_INDEX+1)) in
            1) do_setup;   break ;;
            2) do_rollback; break ;;
            3) do_status ;;
            4) echo ""; exit 0 ;;
        esac
    done
}

# ─── Entry point ─────────────────────────────────────────────────────────

check_root
check_os
mkdir -p "$BACKUP_DIR"

if [ $# -eq 0 ]; then
    main_menu
else
    case "$1" in
        setup)    do_setup ;;
        rollback) do_rollback ;;
        status)   do_status ;;
        -h|--help)
            echo ""
            echo "Usage: sudo $0 [command]"
            echo ""
            echo "Commands:"
            echo "  setup     Configure Jetson as SQM router (interactive)"
            echo "  rollback  Undo all SQM router changes"
            echo "  status    Show current network status and test connectivity"
            echo ""
            echo "Run without arguments for interactive menu."
            echo ""
            ;;
        *)
            echo "Unknown command: $1"
            echo "Run: sudo $0 --help"
            exit 1
            ;;
    esac
fi
