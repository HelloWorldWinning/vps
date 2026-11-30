#!/usr/bin/env bash
# wg_setup.sh - idempotent WireGuard (wg0/wg1/wg2) setup for Debian VPSes.
#
# Root cause this fixes:
#   The old PostUp hooks ran `ip6tables -t nat -A POSTROUTING -o ens3 -j MASQUERADE`
#   (no -s source match). That rule also matches packets the HOST itself sends, so
#   every outbound IPv6 packet had its source rewritten to the address the kernel
#   picks for ens3 (2a12:a304:4:df2::159). Binding to ::a worked at the socket level
#   but the packet left with ::159. Same for IPv4.
#   The old hooks used -A without -C, and runtime rules got snapshotted into
#   /etc/iptables/*, so the rule was duplicated on every boot/re-run.
#
# What this script does:
#   1. Writes sysctl settings to one file (/etc/sysctl.d/99-vps-wg.conf) instead of
#      appending to /etc/sysctl.conf on every run.
#   2. Installs wireguard + iptables.
#   3. Downloads wg0/1/2.conf (skip with --keep-confs) and rewrites their
#      PostUp/PostDown so MASQUERADE only applies to the WireGuard client subnets
#      (-s 10.x.x.0/24 and -s <v6>::/64), with -C guards so re-runs never duplicate.
#   4. Stops wg, deletes every legacy unconditional MASQUERADE / FORWARD rule
#      (live tables and /etc/iptables snapshot files, with backups), starts wg.
#   5. Verifies that each global IPv6 address on the uplink egresses as itself.
#
# Usage:
#   bash wg_setup.sh                 # fresh setup (download confs)  - for pre_tcpx.sh / goodv3.sh
#   bash wg_setup.sh --keep-confs    # keep /etc/wireguard/*.conf, only patch hooks - for fixing a live box
set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/HelloWorldWinning/vps/main"
WG_IFACES=(wg0 wg1 wg2)
WG_DIR=/etc/wireguard
SYSCTL_FILE=/etc/sysctl.d/99-vps-wg.conf
KEEP_CONFS=0

for arg in "$@"; do
    case "$arg" in
        --keep-confs) KEEP_CONFS=1 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "Unknown argument: $arg" >&2; exit 2 ;;
    esac
done

[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 1; }

log() { printf '\n==> %s\n' "$*"; }

# ---------------------------------------------------------------- interfaces
detect_net_card() {
    local c
    c=$(ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}')
    [[ -n $c ]] || c=$(ip -o -6 route show to default 2>/dev/null | awk '{print $5; exit}')
    [[ -n $c ]] || c=$(ip addr | grep BROADCAST | head -1 | awk '{print $2}' | cut -d: -f1)
    printf '%s' "$c"
}

net_card=$(detect_net_card)
[[ -n $net_card ]] || { echo "Cannot detect uplink interface." >&2; exit 1; }

if ip link show wgcf >/dev/null 2>&1; then
    wg_card=wgcf
elif ip link show warp >/dev/null 2>&1; then
    wg_card=warp
else
    wg_card=$net_card
fi
log "uplink: $net_card   wireguard egress (MASQUERADE -o): $wg_card"

# ---------------------------------------------------------------- sysctl
log "writing $SYSCTL_FILE"
cat >"$SYSCTL_FILE" <<EOF
# managed by wg_setup.sh - rewritten on every run
net.ipv6.conf.all.disable_ipv6 = 0
net.ipv6.conf.default.disable_ipv6 = 0
net.ipv6.conf.lo.disable_ipv6 = 0
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv6.conf.${net_card}.forwarding = 1
net.ipv6.conf.all.accept_ra = 2
net.ipv6.conf.default.accept_ra = 2
net.ipv6.conf.${net_card}.accept_ra = 2
EOF
sysctl -q -p "$SYSCTL_FILE"

# ---------------------------------------------------------------- packages
log "installing wireguard and iptables"
DEBIAN_FRONTEND=noninteractive apt-get install -y -q wireguard iptables >/dev/null

# ---------------------------------------------------------------- confs
mkdir -p "$WG_DIR"
if [[ $KEEP_CONFS -eq 0 ]]; then
    for i in "${WG_IFACES[@]}"; do
        log "downloading $i.conf"
        tmp=$(mktemp)
        curl -fsSL "$REPO_RAW/$i.conf" -o "$tmp"
        sed -i "s/eth0/${wg_card}/g" "$tmp"
        install -m 600 "$tmp" "$WG_DIR/$i.conf"
        rm -f "$tmp"
    done
fi

# patch_conf FILE EGRESS_IFACE
#   Replaces all PostUp/PostDown lines with idempotent, source-scoped rules.
#   Subnets come from the Address line: 10.33.33.1/32 -> 10.33.33.0/24, dd::1/128 -> dd::/64
patch_conf() {
    local f=$1 out=$2 addr_line a4 a6 net4 net6 hooks tmp
    addr_line=$(grep -m1 -E '^[[:space:]]*Address[[:space:]]*=' "$f" | cut -d= -f2- | tr -d ' ')
    a4=$(tr ',' '\n' <<<"$addr_line" | grep -m1 '\.' || true)
    a6=$(tr ',' '\n' <<<"$addr_line" | grep -m1 ':' || true)
    a4=${a4%/*}; a6=${a6%/*}
    if [[ ! $a4 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "  $f: cannot parse IPv4 Address ('$addr_line'), not patched" >&2; return 1
    fi
    if [[ ! $a6 =~ ^[0-9a-fA-F:]*::[0-9a-fA-F]+$ ]]; then
        echo "  $f: cannot parse IPv6 Address ('$addr_line'), not patched" >&2; return 1
    fi
    net4="${a4%.*}.0/24"
    net6="${a6%::*}::/64"

    hooks=$(cat <<EOF
PostUp = iptables  -C FORWARD -i %i -j ACCEPT 2>/dev/null || iptables  -A FORWARD -i %i -j ACCEPT
PostUp = iptables  -C FORWARD -o %i -j ACCEPT 2>/dev/null || iptables  -A FORWARD -o %i -j ACCEPT
PostUp = ip6tables -C FORWARD -i %i -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -i %i -j ACCEPT
PostUp = ip6tables -C FORWARD -o %i -j ACCEPT 2>/dev/null || ip6tables -A FORWARD -o %i -j ACCEPT
PostUp = iptables  -t nat -C POSTROUTING -s ${net4} -o ${out} -j MASQUERADE 2>/dev/null || iptables  -t nat -A POSTROUTING -s ${net4} -o ${out} -j MASQUERADE
PostUp = ip6tables -t nat -C POSTROUTING -s ${net6} -o ${out} -j MASQUERADE 2>/dev/null || ip6tables -t nat -A POSTROUTING -s ${net6} -o ${out} -j MASQUERADE
PostDown = iptables  -D FORWARD -i %i -j ACCEPT 2>/dev/null || true
PostDown = iptables  -D FORWARD -o %i -j ACCEPT 2>/dev/null || true
PostDown = ip6tables -D FORWARD -i %i -j ACCEPT 2>/dev/null || true
PostDown = ip6tables -D FORWARD -o %i -j ACCEPT 2>/dev/null || true
PostDown = iptables  -t nat -D POSTROUTING -s ${net4} -o ${out} -j MASQUERADE 2>/dev/null || true
PostDown = ip6tables -t nat -D POSTROUTING -s ${net6} -o ${out} -j MASQUERADE 2>/dev/null || true
EOF
)
    tmp=$(mktemp)
    # drop old hooks, insert new ones right after the first Address line
    awk -v hooks="$hooks" '
        /^[[:space:]]*(PostUp|PostDown)[[:space:]]*=/ { next }
        { print }
        !done && /^[[:space:]]*Address[[:space:]]*=/ { print hooks; done = 1 }
    ' "$f" >"$tmp"
    cat "$tmp" >"$f"      # keep original owner/permissions
    rm -f "$tmp"
    echo "  $f: NAT scoped to $net4 and $net6 via $out"
}

log "patching PostUp/PostDown in $WG_DIR"
for i in "${WG_IFACES[@]}"; do
    [[ -f $WG_DIR/$i.conf ]] || { echo "  $WG_DIR/$i.conf missing, skipped"; continue; }
    cp -p "$WG_DIR/$i.conf" "$WG_DIR/$i.conf.bak.$(date +%Y%m%d-%H%M%S)"
    patch_conf "$WG_DIR/$i.conf" "$wg_card"
done

# ---------------------------------------------------------------- stop wg
log "stopping wireguard interfaces"
for i in "${WG_IFACES[@]}"; do
    systemctl stop "wg-quick@$i" 2>/dev/null || true
    if ip link show "$i" >/dev/null 2>&1; then wg-quick down "$i" 2>/dev/null || ip link del "$i" || true; fi
done

# ---------------------------------------------------------------- remove legacy rules
cards=$(printf '%s\n' "$net_card" "$wg_card" eth0 | sort -u)

log "removing legacy unconditional MASQUERADE / FORWARD rules (live)"
for t in iptables ip6tables; do
    for c in $cards; do
        n=0
        while $t -t nat -D POSTROUTING -o "$c" -j MASQUERADE 2>/dev/null; do n=$((n + 1)); done
        [[ $n -gt 0 ]] && echo "  $t: deleted $n x 'POSTROUTING -o $c -j MASQUERADE'"
    done
    for i in "${WG_IFACES[@]}"; do
        for dir in -i -o; do
            while $t -D FORWARD "$dir" "$i" -j ACCEPT 2>/dev/null; do :; done
        done
    done
done

log "removing the same rules from saved snapshots in /etc/iptables (backups kept)"
cards_re=$(paste -sd'|' <<<"$cards")
for f in /etc/iptables/rules.v4 /etc/iptables/rules.v6 /etc/iptables/rules /etc/iptables/rules6; do
    [[ -f $f ]] || continue
    pat="^(\[[0-9]+:[0-9]+\] )?-A (POSTROUTING -o (${cards_re}) -j MASQUERADE|FORWARD -[io] wg[0-9]+ -j ACCEPT)[[:space:]]*$"
    cnt=$(grep -cE "$pat" "$f" || true)
    if [[ $cnt -gt 0 ]]; then
        cp -p "$f" "$f.bak.$(date +%Y%m%d-%H%M%S)"
        sed -E -i "/$pat/d" "$f"
        echo "  $f: removed $cnt line(s)"
    fi
done

# ---------------------------------------------------------------- start wg
log "starting wireguard interfaces"
for i in "${WG_IFACES[@]}"; do
    [[ -f $WG_DIR/$i.conf ]] || continue
    systemctl enable --quiet "wg-quick@$i"
    systemctl start "wg-quick@$i" || { echo "  wg-quick@$i failed:"; journalctl -u "wg-quick@$i" -n 20 --no-pager; }
done

# ---------------------------------------------------------------- verify
log "IPv6 NAT POSTROUTING MASQUERADE rules now"
ip6tables -t nat -S POSTROUTING | grep MASQUERADE || true
for c in $cards; do
    if ip6tables -t nat -S POSTROUTING | grep -qE -- "^-A POSTROUTING -o $c -j MASQUERADE$" ||
       iptables  -t nat -S POSTROUTING | grep -qE -- "^-A POSTROUTING -o $c -j MASQUERADE$"; then
        echo "WARNING: an unconditional '-o $c -j MASQUERADE' rule is still present (added by something else)."
    fi
done

log "egress check: each global IPv6 on $net_card should come back as itself"
fail=0
for a in $(ip -6 -o addr show dev "$net_card" scope global | awk '{print $4}' | cut -d/ -f1); do
    seen=$(command curl -q -6 --noproxy '*' --interface "host!$a" --max-time 10 -fsS https://api64.ipify.org 2>/dev/null || echo "no-reply")
    if [[ $seen == "$a" ]]; then
        echo "  OK    $a"
    else
        echo "  FAIL  $a  ->  $seen"; fail=1
    fi
done
[[ $fail -eq 0 ]] && log "done" || log "done, but some addresses did not egress as themselves (see above)"
