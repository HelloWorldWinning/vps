#!/usr/bin/env bash
# wg_exit_follows_entry.sh - optional add-on for a working wg0:
#   the IPv6 a client connects TO is the IPv6 it exits FROM.
#
#   Client Endpoint = [2a12:a304:4:df2::a]:59751    ->  curl -6 ip.sb  ==  2a12:a304:4:df2::a
#   Client Endpoint = [2a12:a304:4:df2::159]:59751  ->  curl -6 ip.sb  ==  2a12:a304:4:df2::159
#   Client config stays the same; only the Endpoint IP decides the exit IP.
#   Without this add-on every wg0 client exits via the uplink's default IPv6.
#
# Why wg0 alone cannot do it:
#   WireGuard clears the packet mark and conntrack state when it decrypts, so after
#   decryption the kernel no longer knows which server IP the client connected to.
#
# How it works:
#   For every entry IPv6 a clone of wg0 is created (wg0x1, wg0x2, ...): same private key,
#   same peers, same Address, its own ListenPort, Table = off. wg0 keeps running.
#     1. nat PREROUTING: UDP to <entry IP> on 58000:60000 and wg0's port -> DNAT to the clone's port.
#     2. Connections coming in on the clone get a connmark (copied onto each packet).
#     3. nat POSTROUTING: marked connections leaving the uplink -> SNAT to <entry IP>.
#     4. Policy routing (fwmark -> own table) sends replies back into the same clone.
#   Each clone is a normal wg-quick@ unit, so it survives reboots.
#   wg0.conf and wg_setup.sh are never modified.
#
# Usage:
#   bash wg_exit_follows_entry.sh                    # status + interactive menu
#   bash wg_exit_follows_entry.sh status             # status only
#   bash wg_exit_follows_entry.sh apply [IP ...]     # no IP = every global IPv6 on the uplink (max 24)
#   bash wg_exit_follows_entry.sh clients            # which client is on which entry IP
#   bash wg_exit_follows_entry.sh reset              # delete all clones, back to plain wg0
#
#   Re-apply after wg0.conf changes or after adding/removing IPv6 on the uplink;
#   "status" shows STALE / NOT COVERED when that is needed.
#
# Known limit: two clients connected via DIFFERENT entry IPs cannot reach each other
#   through the tunnel. Internet access is not affected.
set -euo pipefail

SRC_IF=wg0                      # interface being cloned
WG_DIR=/etc/wireguard
CLONE_PREFIX="${SRC_IF}x"       # clones: wg0x1, wg0x2, ...
ENTRY_PORTS="58000:60000"       # extra client-facing UDP ports (today redirected to wg0's port)
PORT_BASE=65510                 # clone N listens on PORT_BASE+N   (N=24 -> 65534)
TABLE_BASE=5100                 # clone N routing table: TABLE_BASE+N
PREF_BASE=80                    # clone N ip rule priority: PREF_BASE+N (must stay below 105, NetBird's rule)
MARK_MASK=0xff000000            # top byte only; NetBird and others use the low bits
MAX_CLONES=24                   # limited by PREF_BASE+N < 105 and PORT_BASE+N <= 65535

SRC_CONF=$WG_DIR/$SRC_IF.conf

die() { echo "ERROR: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "run as root"

detect_uplink() {
    local c
    c=$(ip -o -6 route show to default 2>/dev/null | awk '{print $5; exit}')
    [[ -n $c ]] || c=$(ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}')
    printf '%s' "$c"
}
uplink_ipv6s() { ip -6 -o addr show dev "$1" scope global | awk '{print $4}' | cut -d/ -f1; }
clone_confs()  { compgen -G "$WG_DIR/${CLONE_PREFIX}[0-9]*.conf" | sort -V || true; }
src_sha()      { sha256sum "$SRC_CONF" | cut -c1-16; }
conf_field()   { sed -n "s/^# $2=//p" "$1"; }   # conf_field FILE ENTRY_IP|SOURCE_SHA

# ------------------------------------------------------------------ status
cmd_status() {
    local uplink f name ip port sha n peers state stale=0 ips covered missing=()
    uplink=$(detect_uplink)
    echo "uplink: ${uplink:-?}    source: $SRC_CONF"
    if ip link show "$SRC_IF" >/dev/null 2>&1; then echo "$SRC_IF: up"; else echo "$SRC_IF: DOWN (clones need a working $SRC_CONF)"; fi

    if [[ -z $(clone_confs) ]]; then
        echo "add-on: NOT ACTIVE - every client exits via the uplink's default IPv6"
        return
    fi
    echo "add-on: ACTIVE"
    echo
    printf '  %-7s %-5s %-6s %-40s %s\n' IFACE STATE PORT "ENTRY_IP = EXIT_IP" "CLIENTS(handshake<3min)"
    covered=""
    for f in $(clone_confs); do
        name=$(basename "$f" .conf)
        ip=$(conf_field "$f" ENTRY_IP); covered+=" $ip "
        port=$(sed -n 's/^ListenPort = //p' "$f")
        sha=$(conf_field "$f" SOURCE_SHA)
        [[ -f $SRC_CONF && $sha == "$(src_sha)" ]] || stale=1
        if ip link show "$name" >/dev/null 2>&1; then
            state=up; n=$(date +%s)
            peers=$(wg show "$name" latest-handshakes | awk -v n="$n" '$2 > 0 && n - $2 < 180' | wc -l)
        else
            state=DOWN; peers=-
        fi
        printf '  %-7s %-5s %-6s %-40s %s\n' "$name" "$state" "$port" "$ip" "$peers"
    done
    echo
    if [[ -n $uplink ]]; then
        while read -r ips; do
            [[ -n $ips && $covered != *" $ips "* ]] && missing+=("$ips")
        done < <(uplink_ipv6s "$uplink")
    fi
    [[ $stale -eq 1 ]] && echo "  STALE: $SRC_CONF changed since apply (peers may differ) -> run apply again"
    [[ ${#missing[@]} -gt 0 ]] && echo "  NOT COVERED (exit via default IPv6): ${missing[*]} -> run apply to add"
    [[ $stale -eq 0 && ${#missing[@]} -eq 0 ]] && echo "  OK: clones match $SRC_CONF and every uplink IPv6 is covered"
    return 0
}

# ------------------------------------------------------------------ clients
cmd_clients() {
    local f name ip n
    [[ -n $(clone_confs) ]] || { echo "add-on not active"; return; }
    n=$(date +%s)
    for f in $(clone_confs); do
        name=$(basename "$f" .conf); ip=$(conf_field "$f" ENTRY_IP)
        echo "$name  entry/exit $ip"
        ip link show "$name" >/dev/null 2>&1 || { echo "    (down)"; continue; }
        # join: pubkey -> handshake age, endpoint, allowed-ips (tunnel address of the client)
        join -t $'\t' <(wg show "$name" latest-handshakes | sort) \
             <(join -t $'\t' <(wg show "$name" endpoints | sort) <(wg show "$name" allowed-ips | sort)) |
            awk -F'\t' -v n="$n" '$2 > 0 && n - $2 < 180 { printf "    %-28s from %-45s %ss ago\n", $4, $3, n - $2; c++ }
                                  END { if (!c) print "    no client in the last 3 min" }'
    done
}

# ------------------------------------------------------------------ reset
cmd_reset() {
    local f name found=0
    for f in $(clone_confs); do
        found=1
        name=$(basename "$f" .conf)
        systemctl disable --now "wg-quick@$name" >/dev/null 2>&1 || true
        if ip link show "$name" >/dev/null 2>&1; then wg-quick down "$name" >/dev/null 2>&1 || ip link del "$name"; fi
        rm -f "$f"
        echo "removed $name"
    done
    [[ $found -eq 1 ]] && echo "reset done: back to plain $SRC_IF" || echo "nothing to reset"
}

# ------------------------------------------------------------------ apply
# emit FAMILY TABLE A|I CHAIN RULE...  -> one idempotent PostUp line and one PostDown line
emit() {
    local ipt=$1 tbl=$2 op=$3 ch=$4; shift 4
    POSTUP+="PostUp = $ipt -t $tbl -C $ch $* 2>/dev/null || $ipt -t $tbl -$op $ch $*"$'\n'
    POSTDOWN+="PostDown = $ipt -t $tbl -D $ch $* 2>/dev/null || true"$'\n'
}

cmd_apply() {
    local uplink src_port addr_line a4 a6 net4 net6 ip
    local -a ips
    [[ -f $SRC_CONF ]] || die "$SRC_CONF not found"
    uplink=$(detect_uplink); [[ -n $uplink ]] || die "cannot detect uplink interface"

    src_port=$(sed -nE 's/^[[:space:]]*ListenPort[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "$SRC_CONF" | head -1)
    [[ -n $src_port ]] || die "no ListenPort in $SRC_CONF"

    # client subnets from Address: 10.33.33.1/32 -> /24, dd::1/128 -> /64
    # (IPv4 rules only keep IPv4 inside the tunnel working; the exit IPv4 is always the single one)
    addr_line=$(grep -m1 -E '^[[:space:]]*Address[[:space:]]*=' "$SRC_CONF" | cut -d= -f2- | tr -d ' ')
    a4=$(tr ',' '\n' <<<"$addr_line" | grep -m1 '\.' || true); a4=${a4%/*}
    a6=$(tr ',' '\n' <<<"$addr_line" | grep -m1 ':' || true);  a6=${a6%/*}
    [[ $a4 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cannot parse IPv4 Address in $SRC_CONF"
    [[ $a6 =~ ^[0-9a-fA-F:]*::[0-9a-fA-F]+$ ]] || die "cannot parse IPv6 Address in $SRC_CONF"
    net4="${a4%.*}.0/24"; net6="${a6%::*}::/64"

    if [[ $# -gt 0 ]]; then ips=("$@"); else mapfile -t ips < <(uplink_ipv6s "$uplink"); fi
    [[ ${#ips[@]} -gt 0 ]] || die "no global IPv6 address on $uplink"
    [[ ${#ips[@]} -le $MAX_CLONES ]] || die "at most $MAX_CLONES entry IPs (got ${#ips[@]})"
    for ip in "${ips[@]}"; do
        uplink_ipv6s "$uplink" | grep -qxF -- "$ip" || die "$ip is not a global IPv6 on $uplink"
    done

    command -v conntrack >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q conntrack >/dev/null

    echo "uplink=$uplink  source=$SRC_CONF (port $src_port)  client nets=$net4 $net6"
    cmd_reset >/dev/null

    local iface_lines peer_lines sha
    iface_lines=$(awk '
        /^[[:space:]]*\[Interface\]/ { s = 1; next }
        /^[[:space:]]*\[/            { s = 2 }
        s == 1 && !/^[[:space:]]*(#|$)/ && !/^[[:space:]]*(PostUp|PostDown|PreUp|PreDown|ListenPort|Table|SaveConfig|DNS)[[:space:]]*=/ { print }
    ' "$SRC_CONF")
    peer_lines=$(awk '/^[[:space:]]*\[Peer\]/ { p = 1 } p' "$SRC_CONF")
    sha=$(src_sha)

    local i=0 name port table pref mark conf ipt
    for ip in "${ips[@]}"; do
        i=$((i + 1))
        name="${CLONE_PREFIX}${i}"
        port=$((PORT_BASE + i)); table=$((TABLE_BASE + i)); pref=$((PREF_BASE + i))
        mark=$(printf '0x%08x' $(((0x70 + i) << 24)))
        if ss -Hlun "sport = :$port" | grep -q .; then die "UDP port $port already in use"; fi

        POSTUP=""; POSTDOWN=""
        POSTUP+="PostUp = sysctl -qw net.ipv4.conf.%i.rp_filter=2"$'\n'
        for ipt in iptables ip6tables; do
            emit "$ipt" filter A FORWARD -i %i -j ACCEPT
            emit "$ipt" filter A FORWARD -o %i -j ACCEPT
            emit "$ipt" mangle A PREROUTING -i %i -j CONNMARK --set-mark "$mark/$MARK_MASK"
            emit "$ipt" mangle A PREROUTING -m connmark --mark "$mark/$MARK_MASK" -j MARK --set-mark "$mark/$MARK_MASK"
            emit "$ipt" mangle A OUTPUT -m connmark --mark "$mark/$MARK_MASK" -j MARK --set-mark "$mark/$MARK_MASK"
        done
        emit ip6tables nat I PREROUTING -i "$uplink" -d "$ip" -p udp -m multiport --dports "$ENTRY_PORTS,$src_port" -j DNAT --to-destination ":$port"
        emit ip6tables nat I POSTROUTING -o "$uplink" -m connmark --mark "$mark/$MARK_MASK" -j SNAT --to-source "$ip"
        POSTUP+="PostUp = ip -4 rule del pref $pref 2>/dev/null; ip -4 rule add pref $pref fwmark $mark/$MARK_MASK table $table"$'\n'
        POSTUP+="PostUp = ip -6 rule del pref $pref 2>/dev/null; ip -6 rule add pref $pref fwmark $mark/$MARK_MASK table $table"$'\n'
        POSTUP+="PostUp = ip -4 route replace $net4 dev %i table $table"$'\n'
        POSTUP+="PostUp = ip -6 route replace $net6 dev %i table $table"$'\n'
        # move clients already connected to this IP (their old flow is pinned to wg0 by conntrack)
        POSTUP+="PostUp = conntrack -D -f ipv6 -p udp --orig-dst $ip --reply-port-src $src_port >/dev/null 2>&1 || true"$'\n'
        POSTDOWN+="PostDown = ip -4 rule del pref $pref 2>/dev/null || true"$'\n'
        POSTDOWN+="PostDown = ip -6 rule del pref $pref 2>/dev/null || true"$'\n'
        POSTDOWN+="PostDown = ip -4 route flush table $table 2>/dev/null || true"$'\n'
        POSTDOWN+="PostDown = ip -6 route flush table $table 2>/dev/null || true"$'\n'
        POSTDOWN+="PostDown = conntrack -D -f ipv6 -p udp --orig-dst $ip --reply-port-src $port >/dev/null 2>&1 || true"$'\n'

        conf=$WG_DIR/$name.conf
        umask 077
        {
            echo "# generated by wg_exit_follows_entry.sh from $SRC_CONF - do not edit, re-run apply instead"
            echo "# ENTRY_IP=$ip"
            echo "# SOURCE_SHA=$sha"
            echo "[Interface]"
            printf '%s\n' "$iface_lines"
            echo "ListenPort = $port"
            echo "Table = off"
            printf '%s' "$POSTUP"
            printf '%s' "$POSTDOWN"
            echo
            printf '%s\n' "$peer_lines"
        } >"$conf"

        systemctl enable --quiet "wg-quick@$name"
        if systemctl start "wg-quick@$name"; then
            echo "  $name  port $port  entry/exit $ip"
        else
            journalctl -u "wg-quick@$name" -n 30 --no-pager
            die "wg-quick@$name failed to start"
        fi
    done
    echo "applied. Connected clients re-handshake within ~5-25 s."
}

# ------------------------------------------------------------------ menu
pick_ipv6s() {   # prints chosen IPs, one per line
    local uplink ans n
    local -a all chosen=()
    uplink=$(detect_uplink); mapfile -t all < <(uplink_ipv6s "$uplink")
    [[ ${#all[@]} -gt 0 ]] || die "no global IPv6 on $uplink"
    for n in "${!all[@]}"; do printf '  %2d) %s\n' $((n + 1)) "${all[$n]}" >&2; done
    read -rp "numbers separated by spaces (e.g. 1 3), empty = cancel: " ans
    for n in $ans; do
        [[ $n =~ ^[0-9]+$ && $n -ge 1 && $n -le ${#all[@]} ]] || { echo "invalid: $n" >&2; return 1; }
        chosen+=("${all[$((n - 1))]}")
    done
    printf '%s\n' "${chosen[@]}"
}

menu() {
    local c sel
    local -a picked
    while true; do
        echo "=================================================================="
        cmd_status
        echo "------------------------------------------------------------------"
        echo "  1) apply   - one entry/exit IPv6 per global IPv6 on the uplink"
        echo "  2) apply   - only selected IPv6 addresses"
        echo "  3) clients - which client is on which entry IP"
        echo "  4) reset   - remove all clones, back to plain $SRC_IF"
        echo "  0) exit"
        read -rp "choose: " c || exit 0
        case "$c" in
            1) ( cmd_apply ) || echo "apply failed" ;;
            2) sel=$(pick_ipv6s) || continue
               mapfile -t picked <<<"$sel"
               if [[ -n ${picked[0]:-} ]]; then ( cmd_apply "${picked[@]}" ) || echo "apply failed"; else echo "cancelled"; fi ;;
            3) cmd_clients ;;
            4) read -rp "remove all clones? [y/N] " sel; [[ $sel == [yY] ]] && cmd_reset || echo "cancelled" ;;
            0|q|"") exit 0 ;;
            *) echo "unknown choice: $c" ;;
        esac
        echo
    done
}

case "${1:-}" in
    "")       if [[ -t 0 ]]; then menu; else cmd_status; fi ;;
    status)   cmd_status ;;
    apply)    shift; cmd_apply "$@" ;;
    clients)  cmd_clients ;;
    reset|remove) cmd_reset ;;
    -h|--help|help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0" ;;
    *) echo "unknown command: $1 (try --help)" >&2; exit 2 ;;
esac
