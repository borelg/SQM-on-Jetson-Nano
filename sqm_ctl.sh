#!/usr/bin/env bash
# sqm_ctl.sh — Privileged helper for SQM tc operations.
# Intended to be run with CAP_NET_ADMIN or via sudoers whitelist.
# NEVER use shell=True from Python; call this script with explicit args.
set -euo pipefail

TC="/usr/sbin/tc"
MODPROBE="/sbin/modprobe"
ETHTOOL="/usr/sbin/ethtool"

validate_iface() {
    local iface="$1"
    if [[ ! "$iface" =~ ^[a-z][a-z0-9_]{0,29}$ ]]; then
        echo "ERROR: invalid interface name: $iface (must match ^[a-z][a-z0-9_]{0,29}$)" >&2
        return 1
    fi
}

validate_bandwidth() {
    local bw="$1"
    if [[ ! "$bw" =~ ^[0-9]+$ ]] || [ "$bw" -lt 1 ] || [ "$bw" -gt 10000 ]; then
        echo "ERROR: bandwidth out of range (1-10000): $bw" >&2
        return 1
    fi
}

disable_offloading() {
    local iface="$1"
    if [ -x "$ETHTOOL" ]; then
        "$ETHTOOL" -K "$iface" tso off gso off gro off 2>/dev/null || true
        "$ETHTOOL" -K "$iface" rx off tx off 2>/dev/null || true
        "$ETHTOOL" --set-ring "$iface" rx 512 tx 512 2>/dev/null || true
    fi
}

cmd_apply() {
    local wan_iface="$1"
    local lan_iface="$2"
    local upload_mbit="$3"
    local download_mbit="$4"

    validate_iface "$wan_iface"  || return 1
    validate_iface "$lan_iface"  || return 1
    validate_bandwidth "$upload_mbit"   || return 1
    validate_bandwidth "$download_mbit" || return 1

    if [ "$wan_iface" = "$lan_iface" ]; then
        echo "ERROR: WAN and LAN interfaces must differ" >&2
        return 1
    fi

    "$MODPROBE" sch_cake 2>/dev/null || true

    disable_offloading "$wan_iface"
    disable_offloading "$lan_iface"

    "$TC" qdisc replace dev "$wan_iface" root cake bandwidth "${upload_mbit}mbit" besteffort wash \
        2>&1 || { echo "ERROR: failed to apply upload rule on $wan_iface" >&2; return 1; }

    "$TC" qdisc replace dev "$lan_iface" root cake bandwidth "${download_mbit}mbit" besteffort wash \
        2>&1 || { echo "ERROR: failed to apply download rule on $lan_iface" >&2; return 1; }

    echo "OK: SQM applied WAN=$wan_iface ↑${upload_mbit}mbit LAN=$lan_iface ↓${download_mbit}mbit"
}

cmd_remove() {
    local wan_iface="$1"
    local lan_iface="$2"

    validate_iface "$wan_iface" || return 1
    validate_iface "$lan_iface" || return 1

    "$TC" qdisc del dev "$wan_iface" root 2>/dev/null || true
    "$TC" qdisc del dev "$lan_iface" root 2>/dev/null || true

    echo "OK: SQM rules removed from $wan_iface and $lan_iface"
}

cmd_stats() {
    local iface="$1"

    validate_iface "$iface" || return 1

    "$TC" -s qdisc show dev "$iface" 2>&1 || { echo "ERROR: failed to get stats for $iface" >&2; return 1; }
}

cmd_check() {
    "$MODPROBE" sch_cake 2>/dev/null || true
    if "$TC" qdisc list 2>/dev/null | grep -q "cake"; then
        echo "OK: sch_cake available"
        return 0
    fi
    if [ -d "/sys/module/sch_cake" ]; then
        echo "OK: sch_cake module loaded"
        return 0
    fi
    echo "WARN: sch_cake not available" >&2
    return 1
}

usage() {
    cat <<EOF
Usage: sqm_ctl.sh <command> [args...]

Commands:
  apply   <wan_iface> <lan_iface> <upload_mbit> <download_mbit>
  remove  <wan_iface> <lan_iface>
  stats   <iface>
  check
EOF
    return 1
}

case "${1:-}" in
    apply)
        [ $# -eq 5 ] || { echo "ERROR: apply requires 4 arguments" >&2; usage; }
        cmd_apply "$2" "$3" "$4" "$5"
        ;;
    remove)
        [ $# -eq 3 ] || { echo "ERROR: remove requires 2 arguments" >&2; usage; }
        cmd_remove "$2" "$3"
        ;;
    stats)
        [ $# -eq 2 ] || { echo "ERROR: stats requires 1 argument" >&2; usage; }
        cmd_stats "$2"
        ;;
    check)
        cmd_check
        ;;
    *)
        usage
        ;;
esac
