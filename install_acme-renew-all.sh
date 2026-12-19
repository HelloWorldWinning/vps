#!/usr/bin/env bash
# =============================================================================
# install_acme-renew-all.sh
#
# Installs /usr/local/bin/acme-manager: one interactive + cron wrapper around
# acme.sh. Replaces install_acme.sh completely (do not run that one anymore).
#
# Safe to run again: it never duplicates the cron line and never overwrites
# your config, registry or certificates.
#
# Usage:
#   bash <(curl -LSs https://raw.githubusercontent.com/HelloWorldWinning/vps/main/install_acme-renew-all.sh)
#   ACME_EMAIL=other@example.org bash <(curl ...)     # override the account email
# =============================================================================
set -euo pipefail

DEFAULT_EMAIL="ofwardao@gmail.com"
MANAGER="/usr/local/bin/acme-manager"
CONF_DIR="/etc/acme-manager"
CONF="$CONF_DIR/acme-manager.conf"
LOG="/var/log/acme-manager.log"
LOGROTATE="/etc/logrotate.d/acme-manager"

if [[ "${EUID}" -ne 0 ]]; then
	echo "ERROR: run as root" >&2
	exit 1
fi

mkdir -p /usr/local/bin "$CONF_DIR" /etc/ssl/acme-managed
chmod 700 "$CONF_DIR"

# -----------------------------------------------------------------------------
# 1. Write the manager to a temp file, syntax-check it, then replace atomically
# -----------------------------------------------------------------------------
TMP_MANAGER="$(mktemp /usr/local/bin/.acme-manager.XXXXXX)"
trap 'rm -f "$TMP_MANAGER"' EXIT

cat >"$TMP_MANAGER" <<'EOF_MANAGER'
#!/usr/bin/env bash
# =============================================================================
# acme-manager — interactive menu + daily cron job around acme.sh
# Installed by install_acme-renew-all.sh. Edit the installer, not this file.
#
# Validation methods:
#   http   : HTTP-01 standalone on port 80. Whatever listens on :80 (apache2,
#            nginx, xray, docker containers ...) is detected automatically,
#            stopped for the validation and started again.
#   dns_cf : Cloudflare DNS-01. Token is read from CF_Token / CF_TOKEN env,
#            /etc/acme-manager/acme-manager.conf, /root/.bashrc (export CF_TOKEN=...),
#            or acme.sh's saved account.conf — whichever exists on this VPS.
#
# Key type is NOT pinned: acme.sh's current default is used, so this script
# does not need changes when acme.sh changes its recommended key length.
# =============================================================================
set -uo pipefail
umask 022
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export HOME="/root"

VERSION="2.0.0"
SELF="/usr/local/bin/acme-manager"
CONF_DIR="/etc/acme-manager"
CONF="$CONF_DIR/acme-manager.conf"
REG="$CONF_DIR/domains.tsv"
OLD_MAP="/etc/acme-deploy-map.tsv"
LOG="/var/log/acme-manager.log"
STATE_DIR="/run/acme-manager"
PORT80_STATE="$STATE_DIR/port80.state"
LOCK_FILE="/run/lock/acme-manager.lock"
CRON_MARKER="# acme-manager managed cron"
OLD_CRON_MARKER="# acme-renew-all managed cron"

# Defaults; /etc/acme-manager/acme-manager.conf overrides them.
ACME_EMAIL=""
ACME_HOME="/root/.acme.sh"
SSL_BASE="/etc/ssl/acme-managed"
PRIMARY_CA="letsencrypt"
FALLBACK_CA="zerossl"
SAFETY_MIN_DAYS="10"
CONF_CF_TOKEN=""
CONF_CF_ACCOUNT_ID=""

# shellcheck source=/dev/null
if [[ -r "$CONF" ]]; then . "$CONF"; fi
ACME_BIN="$ACME_HOME/acme.sh"
CF_SOURCE=""

if [[ -t 1 ]]; then
    R=$'\033[0;31m'; G=$'\033[0;32m'; Y=$'\033[1;33m'; C=$'\033[0;36m'; N=$'\033[0m'
else
    R=""; G=""; Y=""; C=""; N=""
fi

# ----------------------------------------------------------------------------- output
say()  { printf '%s\n' "$*"; }
info() { printf '%s\n' "${C}$*${N}"; }
ok()   { printf '%s\n' "${G}OK:${N} $*"; }
warn() { printf '%s\n' "${Y}WARN:${N} $*" >&2; }
err()  { printf '%s\n' "${R}ERROR:${N} $*" >&2; }
ts()   { date '+%F %T %Z'; }

need_root() { [[ "${EUID}" -eq 0 ]] || { err "run as root"; exit 1; }; }

# ask "prompt" "default"  -> prints answer (prompt goes to stderr)
ask() {
    local a=""
    read -r -p "$1" a || a=""
    printf '%s' "${a:-${2:-}}"
}

# yes_no "prompt" Y|N  -> exit 0 for yes
yes_no() {
    local a=""
    read -r -p "$1" a || a=""
    a="${a:-$2}"
    [[ "$a" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]
}

pause() { echo; read -r -p "Press Enter to continue..." _ || true; }

# acme <command> [args]  -> always pass --home
acme() {
    local cmd="$1"; shift
    "$ACME_BIN" "$cmd" --home "$ACME_HOME" "$@"
}

# conf_val FILE KEY -> value of KEY=..., 'export KEY=...', quoted or not (last match)
conf_val() {
    [[ -r "$1" ]] || return 0
    sed -nE "s/^[[:space:]]*(export[[:space:]]+)?$2=[\"']?([^\"'[:space:]]*).*$/\2/p" "$1" | tail -n1
}

# conf_set KEY VALUE -> rewrite KEY in $CONF
conf_set() {
    local tmp
    tmp="$(mktemp "$CONF_DIR/.conf.XXXXXX")"
    grep -vE "^$1=" "$CONF" >"$tmp" 2>/dev/null || true
    printf '%s=%q\n' "$1" "$2" >>"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$CONF"
}

valid_domain() {
    local re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9][a-z0-9-]{0,61}[a-z0-9]$'
    [[ "$1" =~ $re ]]
}

cert_end_epoch() {
    local e
    e="$(openssl x509 -in "$1" -noout -enddate 2>/dev/null | cut -d= -f2)"
    [[ -n "$e" ]] || return 1
    date -d "$e" +%s
}

cert_start_epoch() {
    local e
    e="$(openssl x509 -in "$1" -noout -startdate 2>/dev/null | cut -d= -f2)"
    [[ -n "$e" ]] || return 1
    date -d "$e" +%s
}

# ----------------------------------------------------------------------------- lock
# with_lock CMD ARGS... : one acme-manager operation at a time (cron vs. menu)
with_lock() {
    local rc
    mkdir -p "${LOCK_FILE%/*}" "$STATE_DIR"
    exec 9>"$LOCK_FILE"
    if ! flock -w 900 9; then
        err "another acme-manager run is still active (lock: $LOCK_FILE)"
        exec 9>&-
        return 1
    fi
    if [[ -s "$PORT80_STATE" ]]; then
        warn "an interrupted run left port-80 services stopped; starting them again"
        hook_post
    fi
    "$@"
    rc=$?
    # acme.sh normally runs the post-hook itself; this is the safety net.
    if [[ -s "$PORT80_STATE" ]]; then hook_post; fi
    flock -u 9
    exec 9>&-
    return "$rc"
}

# ----------------------------------------------------------------------------- registry
# TSV columns (no empty fields; "-" = none):
#   main  names(comma)  mode(http|dns_cf|legacy-*)  ca(auto|letsencrypt|zerossl)  services(comma)  cert  key
reg_init() {
    mkdir -p "$CONF_DIR" "$SSL_BASE"
    chmod 700 "$CONF_DIR"
    if [[ ! -f "$REG" ]]; then
        printf '# main\tnames\tmode\tca\tservices\tcert\tkey\n' >"$REG"
    fi
    chmod 600 "$REG"
    touch "$LOG" && chmod 600 "$LOG"
}

reg_get() {
    [[ -f "$REG" ]] || return 1
    awk -F'\t' -v d="$1" '$1==d {print; f=1; exit} END {exit !f}' "$REG"
}

reg_mains() {
    [[ -f "$REG" ]] || return 0
    awk -F'\t' '!/^[[:space:]]*#/ && NF>=7 {print $1}' "$REG"
}

reg_set() {
    local -a f=("$@")
    local i tmp
    for i in "${!f[@]}"; do [[ -n "${f[$i]}" ]] || f[$i]="-"; done
    tmp="$(mktemp "$CONF_DIR/.reg.XXXXXX")"
    awk -F'\t' -v d="${f[0]}" '$1!=d' "$REG" >"$tmp"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${f[@]:0:7}" >>"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$REG"
}

reg_del() {
    local tmp
    tmp="$(mktemp "$CONF_DIR/.reg.XXXXXX")"
    awk -F'\t' -v d="$1" '$1!=d' "$REG" >"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$REG"
}

# pick_domain -> prints chosen main domain (menu goes to stderr)
pick_domain() {
    local -a mains=()
    local i a
    mapfile -t mains < <(reg_mains)
    if (( ${#mains[@]} == 0 )); then warn "no registered domains"; return 1; fi
    for i in "${!mains[@]}"; do printf '  %d) %s\n' "$((i + 1))" "${mains[$i]}" >&2; done
    read -r -p "Choose number or domain: " a || return 1
    if [[ "$a" =~ ^[0-9]+$ ]] && (( a >= 1 && a <= ${#mains[@]} )); then
        printf '%s' "${mains[$((a - 1))]}"
        return 0
    fi
    if reg_get "$a" >/dev/null 2>&1; then printf '%s' "$a"; return 0; fi
    err "not found: $a"
    return 1
}

# ----------------------------------------------------------------------------- acme.sh folders
# acme_dir MAIN -> acme.sh folder for MAIN (ECC "<d>_ecc" or RSA "<d>"); newest wins if both exist
acme_dir() {
    local d="$1" e="$ACME_HOME/${1}_ecc" r="$ACME_HOME/$1"
    local he=0 hr=0
    [[ -s "$e/fullchain.cer" ]] && he=1
    [[ -s "$r/fullchain.cer" ]] && hr=1
    if (( he && hr )); then
        if [[ "$e/fullchain.cer" -nt "$r/fullchain.cer" ]]; then echo "$e"; else echo "$r"; fi
    elif (( he )); then echo "$e"
    elif (( hr )); then echo "$r"
    elif [[ -f "$e/$d.conf" ]]; then echo "$e"
    elif [[ -f "$r/$d.conf" ]]; then echo "$r"
    else return 1
    fi
}

detect_mode() {
    local wr
    wr="$(conf_val "$1" Le_Webroot)"
    case "$wr" in
        dns_cf)   echo "dns_cf" ;;
        no | "")  echo "http" ;;
        dns_*)    echo "legacy-$wr" ;;
        *)        echo "legacy-webroot" ;;
    esac
}

ca_of_dir() {
    local api
    api="$(conf_val "$1/${1##*/}.conf" Le_API)"
    [[ -n "$api" ]] || api="$(conf_val "$1/$(basename "${1%_ecc}").conf" Le_API)"
    case "$api" in
        *zerossl*) echo "zerossl" ;;
        *)         echo "letsencrypt" ;;
    esac
}

# ----------------------------------------------------------------------------- dependencies
ensure_deps() {
    local -a miss=() pk=()
    local c
    for c in curl openssl crontab flock socat ss; do
        command -v "$c" >/dev/null 2>&1 || miss+=("$c")
    done
    (( ${#miss[@]} == 0 )) && return 0
    for c in "${miss[@]}"; do
        case "$c" in
            crontab) pk+=(cron) ;;
            flock)   pk+=(util-linux) ;;
            ss)      pk+=(iproute2) ;;
            *)       pk+=("$c") ;;
        esac
    done
    if command -v apt-get >/dev/null 2>&1; then
        info "Installing missing packages: ${pk[*]}"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pk[@]}" >/dev/null 2>&1 \
            || warn "apt-get install failed for: ${pk[*]}"
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        local pm; pm="$(command -v dnf || command -v yum)"
        pk=("${pk[@]/cron/cronie}")
        info "Installing missing packages: ${pk[*]}"
        "$pm" install -y "${pk[@]}" >/dev/null 2>&1 || warn "install failed for: ${pk[*]}"
    else
        warn "missing commands: ${miss[*]} (install them manually)"
    fi
    systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1 || true
}

ensure_acme() {
    [[ -x "$ACME_BIN" ]] && return 0
    if [[ -z "$ACME_EMAIL" || "$ACME_EMAIL" == *@example.* ]]; then
        err "ACME_EMAIL is empty or a placeholder in $CONF"
        return 1
    fi
    command -v curl >/dev/null 2>&1 || ensure_deps
    info "acme.sh not found. Installing to $ACME_HOME ..."
    if ! (cd /root && curl -fsSL https://get.acme.sh | sh -s email="$ACME_EMAIL"); then
        err "acme.sh installation failed"
        return 1
    fi
    [[ -x "$ACME_BIN" ]] || { err "acme.sh not found at $ACME_BIN after install"; return 1; }
    # acme-manager owns the only cron job.
    acme --uninstall-cronjob >/dev/null 2>&1 || true
    acme --set-default-ca --server "$PRIMARY_CA" >/dev/null 2>&1 || true
    ok "acme.sh installed: $ACME_BIN"
}

# ----------------------------------------------------------------------------- cron
cron_line() {
    # Minute derived from hostname: stable per VPS, different across VPSes,
    # so many VPSes do not hit the CA at the same second.
    local m
    m=$(( $(hostname | cksum | cut -d' ' -f1) % 60 ))
    echo "$m 3 * * * $SELF --cron >> $LOG 2>&1 $CRON_MARKER"
}

# Ensure exactly one managed line; remove acme.sh's own job and the old one.
cron_ensure() {
    local cur filtered want new
    cur="$(crontab -l 2>/dev/null || true)"
    want="$(cron_line)"
    filtered="$(printf '%s\n' "$cur" \
        | grep -vF -- "$CRON_MARKER" \
        | grep -vF -- "$OLD_CRON_MARKER" \
        | grep -vE 'acme\.sh"?[[:space:]]+--cron' \
        | sed '/^[[:space:]]*$/d' || true)"
    if [[ -n "$filtered" ]]; then new="$filtered"$'\n'"$want"; else new="$want"; fi
    if [[ "$(printf '%s\n' "$cur" | sed '/^[[:space:]]*$/d')" == "$new" ]]; then
        ok "cron already correct, nothing changed: $want"
        return 0
    fi
    if printf '%s\n' "$new" | crontab -; then
        ok "cron installed/repaired (exactly one line): $want"
    else
        err "writing crontab failed"
        return 1
    fi
}

cron_remove() {
    local cur filtered
    cur="$(crontab -l 2>/dev/null || true)"
    filtered="$(printf '%s\n' "$cur" | grep -vF -- "$CRON_MARKER" | sed '/^[[:space:]]*$/d' || true)"
    if [[ -n "$filtered" ]]; then printf '%s\n' "$filtered" | crontab -; else crontab -r 2>/dev/null || true; fi
    ok "managed cron removed (certificates will NOT renew until you repair it)"
}

# ----------------------------------------------------------------------------- Cloudflare
# cf_load -> exports CF_Token (+ CF_Account_ID) for acme.sh's dns_cf; sets CF_SOURCE
cf_load() {
    local tok="" acc="" src="" f
    local -a files=(/root/.bashrc /root/.bash_profile /root/.profile /etc/environment)
    if   [[ -n "${CF_Token:-}" ]]; then tok="$CF_Token"; src="environment CF_Token"
    elif [[ -n "${CF_TOKEN:-}" ]]; then tok="$CF_TOKEN"; src="environment CF_TOKEN"
    elif [[ -n "$CONF_CF_TOKEN" ]]; then tok="$CONF_CF_TOKEN"; src="$CONF"
    else
        for f in "${files[@]}"; do
            tok="$(conf_val "$f" CF_TOKEN)"
            [[ -n "$tok" ]] || tok="$(conf_val "$f" CF_Token)"
            if [[ -n "$tok" ]]; then src="$f"; break; fi
        done
        if [[ -z "$tok" ]]; then
            tok="$(conf_val "$ACME_HOME/account.conf" SAVED_CF_Token)"
            [[ -n "$tok" ]] && src="acme.sh account.conf (saved earlier)"
        fi
    fi
    acc="${CF_Account_ID:-${CF_ACCOUNT_ID:-${ACCOUNT_ID:-}}}"
    [[ -n "$acc" ]] || acc="$CONF_CF_ACCOUNT_ID"
    if [[ -z "$acc" ]]; then
        for f in "${files[@]}"; do
            acc="$(conf_val "$f" CF_Account_ID)"
            [[ -n "$acc" ]] || acc="$(conf_val "$f" ACCOUNT_ID)"
            [[ -n "$acc" ]] || acc="$(conf_val "$f" CF_ACCOUNT_ID)"
            [[ -n "$acc" ]] && break
        done
        [[ -n "$acc" ]] || acc="$(conf_val "$ACME_HOME/account.conf" SAVED_CF_Account_ID)"
    fi
    CF_SOURCE="$src"
    [[ -n "$tok" ]] || return 1
    export CF_Token="$tok"
    if [[ -n "$acc" ]]; then export CF_Account_ID="$acc"; fi
    return 0
}

cf_prompt() {
    local t="" a=""
    read -r -s -p "Cloudflare API token (hidden; empty = cancel): " t || t=""
    echo >&2
    [[ -n "$t" ]] || return 1
    read -r -p "Cloudflare Account ID (optional, Enter to skip): " a || a=""
    export CF_Token="$t"
    if [[ -n "$a" ]]; then export CF_Account_ID="$a"; fi
    CF_SOURCE="typed now"
    if yes_no "Save it in $CONF for this VPS? [Y/n]: " Y; then
        conf_set CONF_CF_TOKEN "$t"
        if [[ -n "$a" ]]; then conf_set CONF_CF_ACCOUNT_ID "$a"; fi
        ok "saved in $CONF (mode 600)"
    fi
}

cf_menu() {
    if cf_load; then
        say "Cloudflare token: found (${CF_SOURCE}): ${CF_Token:0:6}…"
        say "Account ID:       ${CF_Account_ID:-<none>}"
    else
        say "Cloudflare token: none on this VPS"
    fi
    echo
    say "  1) Set/replace the token saved in $CONF"
    say "  2) Clear the token saved in $CONF"
    say "  0) Back"
    case "$(ask "Choose [0]: " 0)" in
        1) unset CF_Token CF_Account_ID; CONF_CF_TOKEN=""; cf_prompt || say "Cancelled." ;;
        2) conf_set CONF_CF_TOKEN ""; conf_set CONF_CF_ACCOUNT_ID ""; ok "cleared saved token in $CONF" ;;
        *) : ;;
    esac
}

# ----------------------------------------------------------------------------- port 80 hooks
port80_busy() { [[ -n "$(ss -ltnH 'sport = :80' 2>/dev/null)" ]]; }
port80_pids() { ss -ltnpH 'sport = :80' 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u; }
container_of_pid() { grep -oE '[0-9a-f]{64}' "/proc/$1/cgroup" 2>/dev/null | head -n1; }

state_add() { grep -qxF -- "$1" "$PORT80_STATE" 2>/dev/null || echo "$1" >>"$PORT80_STATE"; }

# Called by acme.sh before an HTTP-01 standalone validation.
hook_pre() {
    local pid unit cid name ports i
    local re='(^|[[:space:],])[^[:space:],]*:80->'
    mkdir -p "$STATE_DIR"
    : >"$PORT80_STATE"
    if ! port80_busy; then say "[pre-hook] port 80 is free"; return 0; fi

    # Containers that publish host port 80
    if command -v docker >/dev/null 2>&1; then
        while read -r cid ports; do
            [[ -n "$cid" ]] || continue
            if [[ "$ports" =~ $re ]]; then
                state_add "docker:$cid"
                say "[pre-hook] stopping container $cid (publishes :80)"
                docker stop "$cid" >/dev/null 2>&1 || warn "[pre-hook] docker stop $cid failed"
            fi
        done < <(docker ps --format '{{.ID}} {{.Ports}}' 2>/dev/null)
    fi

    # Remaining listeners: host-network containers and systemd services
    for pid in $(port80_pids); do
        cid="$(container_of_pid "$pid")"
        if [[ -n "$cid" ]] && command -v docker >/dev/null 2>&1; then
            cid="${cid:0:12}"
            if ! grep -qxF "docker:$cid" "$PORT80_STATE"; then
                state_add "docker:$cid"
                say "[pre-hook] stopping container $cid (host network, listens on :80)"
                docker stop "$cid" >/dev/null 2>&1 || warn "[pre-hook] docker stop $cid failed"
            fi
            continue
        fi
        unit="$(ps -o unit= -p "$pid" 2>/dev/null | tr -d '[:space:]')"
        name="$(ps -o comm= -p "$pid" 2>/dev/null)"
        case "$unit" in
            docker.service | containerd.service) : ;;   # docker-proxy, container handled above
            user@* | session-* | init.scope | "")
                warn "[pre-hook] pid $pid ($name) listens on :80 but is not a systemd service or container; not stopping it" ;;
            *.service)
                if ! grep -qxF "unit:$unit" "$PORT80_STATE"; then
                    state_add "unit:$unit"
                    say "[pre-hook] stopping $unit (pid $pid $name)"
                    systemctl stop "$unit" || warn "[pre-hook] systemctl stop $unit failed"
                fi ;;
            *)
                warn "[pre-hook] pid $pid ($name) in $unit listens on :80; not stopping it" ;;
        esac
    done

    for i in $(seq 1 15); do port80_busy || break; sleep 1; done
    if port80_busy; then
        err "[pre-hook] port 80 is still in use:"
        ss -ltnp 'sport = :80' >&2 || true
        hook_post
        return 1
    fi
    say "[pre-hook] port 80 is free"
}

# Called by acme.sh after the validation (success or failure).
hook_post() {
    local -a items=()
    local it rc=0
    if [[ ! -s "$PORT80_STATE" ]]; then rm -f "$PORT80_STATE"; return 0; fi
    mapfile -t items < <(tac "$PORT80_STATE")
    for it in "${items[@]}"; do
        case "$it" in
            unit:*)
                say "[post-hook] starting ${it#unit:}"
                systemctl start "${it#unit:}" || { warn "[post-hook] could not start ${it#unit:}"; rc=1; } ;;
            docker:*)
                say "[post-hook] starting container ${it#docker:}"
                docker start "${it#docker:}" >/dev/null || { warn "[post-hook] could not start container ${it#docker:}"; rc=1; } ;;
        esac
    done
    rm -f "$PORT80_STATE"
    return "$rc"
}

# ----------------------------------------------------------------------------- reload
unit_loaded() { [[ "$(systemctl show -p LoadState --value "$1" 2>/dev/null)" == "loaded" ]]; }

svc_reload() {
    local s="$1" n
    case "$s" in
        docker:*)
            n="${s#docker:}"
            if ! command -v docker >/dev/null 2>&1 || ! docker inspect "$n" >/dev/null 2>&1; then
                warn "container $n not found on this VPS, skipped"
                return 0
            fi
            if docker restart "$n" >/dev/null; then ok "restarted container $n"; else err "docker restart $n failed"; return 1; fi
            ;;
        *)
            if ! unit_loaded "$s"; then warn "service $s is not installed on this VPS, skipped"; return 0; fi
            if ! systemctl is-active --quiet "$s"; then
                say "service $s is not running, skipped (it loads the new cert when it starts)"
                return 0
            fi
            case "${s%.service}" in
                apache2 | httpd)
                    local ac=""
                    ac="$(command -v apache2ctl || command -v apachectl || true)"
                    if [[ -n "$ac" ]] && ! "$ac" configtest >/dev/null 2>&1; then
                        err "apache config test failed; NOT reloading $s (it keeps running with the old cert):"
                        "$ac" configtest || true
                        return 1
                    fi ;;
                nginx)
                    if command -v nginx >/dev/null 2>&1 && ! nginx -t >/dev/null 2>&1; then
                        err "nginx config test failed; NOT reloading nginx:"
                        nginx -t || true
                        return 1
                    fi ;;
            esac
            if systemctl reload-or-restart "$s"; then ok "reloaded $s"; else err "reload/restart of $s failed"; return 1; fi
            ;;
    esac
}

# reload_domain MAIN : called by acme.sh (--reloadcmd) after every install/renewal
reload_domain() {
    local line services s u found rc=0
    local -a list=()
    line="$(reg_get "$1" 2>/dev/null)" || line=""
    services="$(printf '%s' "$line" | cut -f5)"
    [[ -n "$services" && "$services" != "-" ]] || services="auto"
    IFS=',' read -ra list <<<"$services"
    for s in "${list[@]}"; do
        s="${s//[[:space:]]/}"
        [[ -n "$s" ]] || continue
        if [[ "$s" == "auto" ]]; then
            found=0
            for u in apache2 nginx httpd; do
                if unit_loaded "$u" && systemctl is-active --quiet "$u"; then
                    found=1
                    svc_reload "$u" || rc=1
                fi
            done
            (( found )) || say "auto: no running apache2/nginx/httpd, nothing to reload"
        else
            svc_reload "$s" || rc=1
        fi
    done
    return "$rc"
}

# ----------------------------------------------------------------------------- issue / deploy
# issue_core MAIN NAMES MODE CA_CHOICE FORCE(0|1)
issue_core() {
    local main="$1" names="$2" mode="$3" cach="$4" force="${5:-0}" n ca rc
    local -a dargs=() extra=() cas=() arr=()
    IFS=',' read -ra arr <<<"$names"
    for n in "${arr[@]}"; do [[ -n "$n" ]] && dargs+=(-d "$n"); done

    case "$mode" in
        http)
            command -v socat >/dev/null 2>&1 || ensure_deps
            extra=(--standalone --pre-hook "$SELF --pre-hook" --post-hook "$SELF --post-hook")
            # Let's Encrypt prefers IPv6 when an AAAA record exists.
            if getent ahostsv6 "$main" 2>/dev/null | awk '$1 ~ /:/ && $1 !~ /^::ffff:/ {f=1} END {exit !f}'; then
                extra+=(--listen-v6)
            fi ;;
        dns_cf)
            cf_load || { err "no Cloudflare token on this VPS (CF_TOKEN in /root/.bashrc, or menu 9)"; return 1; }
            extra=(--dns dns_cf) ;;
        *)
            err "mode '$mode' cannot be issued by acme-manager (use http or dns_cf)"
            return 1 ;;
    esac
    [[ "$force" == "1" ]] && extra+=(--force)

    if [[ "$cach" == "auto" ]]; then
        cas=("$PRIMARY_CA")
        [[ -n "$FALLBACK_CA" && "$FALLBACK_CA" != "$PRIMARY_CA" ]] && cas+=("$FALLBACK_CA")
    else
        cas=("$cach")
    fi

    for ca in "${cas[@]}"; do
        info "Issuing [$names]  mode=$mode  CA=$ca"
        if [[ "$ca" == "zerossl" ]]; then
            acme --register-account -m "$ACME_EMAIL" --server zerossl >/dev/null 2>&1 || true
        fi
        acme --issue "${dargs[@]}" "${extra[@]}" --server "$ca"
        rc=$?
        case "$rc" in
            0) ok "issued $main via $ca"; return 0 ;;
            2) ok "$main: a valid certificate already exists; nothing issued"; return 0 ;;
        esac
        warn "acme.sh --issue via $ca failed (exit $rc)"
    done
    return 1
}

# deploy_domain MAIN : copy cert/key to the registry paths and save the reload command in acme.sh
deploy_domain() {
    local main="$1" line names mode cach services cert key dir rc
    line="$(reg_get "$main")" || { err "$main is not registered"; return 1; }
    IFS=$'\t' read -r _ names mode cach services cert key <<<"$line"
    dir="$(acme_dir "$main")" || { err "acme.sh has no certificate for $main"; return 1; }
    [[ -s "$dir/fullchain.cer" ]] || { err "$main: $dir/fullchain.cer missing (issue did not finish)"; return 1; }
    local -a ecc=()
    [[ "$dir" == *_ecc ]] && ecc=(--ecc)
    mkdir -p "$(dirname "$cert")" "$(dirname "$key")"
    [[ -f "$key" ]] || install -m 600 /dev/null "$key"
    info "Deploying $main -> $cert"
    acme --install-cert -d "$main" "${ecc[@]}" \
        --fullchain-file "$cert" \
        --key-file "$key" \
        --reloadcmd "$SELF --reload $main"
    rc=$?
    chmod 644 "$cert" 2>/dev/null || true
    chmod 600 "$key" 2>/dev/null || true
    if (( rc == 0 )); then ok "deployed $main"; else err "deploy of $main returned $rc (see output above)"; fi
    return "$rc"
}

# sync_domain MAIN : deploy only if the installed copy is missing or differs
sync_domain() {
    local main="$1" line names mode cach services cert key dir
    line="$(reg_get "$main")" || return 1
    IFS=$'\t' read -r _ names mode cach services cert key <<<"$line"
    dir="$(acme_dir "$main")" || { warn "$main: acme.sh has no certificate (removed outside acme-manager?)"; return 1; }
    if [[ -f "$cert" && -s "$key" ]] && cmp -s "$dir/fullchain.cer" "$cert"; then return 0; fi
    info "$main: installed copy missing or outdated"
    deploy_domain "$main"
}

issue_and_deploy() {
    local main="$1" names="$2" mode="$3" cach="$4" services="$5" cert="$6" key="$7" force="$8"
    if [[ "$force" != "-1" ]]; then
        if ! issue_core "$main" "$names" "$mode" "$cach" "$force"; then
            err "issue failed for $main. Details: $ACME_HOME/acme.sh.log"
            return 1
        fi
    fi
    reg_set "$main" "$names" "$mode" "$cach" "$services" "$cert" "$key"
    deploy_domain "$main"
}

issue_interactive() {
    ensure_acme || return 1
    local host base kind main names mode="" cach services cert key force=0 line cfnote ips
    local ln ecert ekey esvc
    echo
    host="$(ask "Domain to issue (e.g. fk.zhulei.eu.org): " "")"
    host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    host="${host#\*.}"
    valid_domain "$host" || { err "invalid domain: '$host'"; return 1; }
    case "$host" in
        example.com | *.example.com | example.org | *.example.org | example.net | *.example.net)
            err "placeholder domains are refused by every CA"; return 1 ;;
    esac
    base="${host#*.}"
    [[ "$base" == *.* ]] || base="$host"

    echo
    say "Certificate type:"
    say "  1) Single host:  $host   [default]"
    say "  2) Wildcard:     *.$base + $base   (one cert for every first-level subdomain; Cloudflare DNS only)"
    kind="$(ask "Choose [1]: " 1)"
    case "$kind" in
        1) main="$host"; names="$host" ;;
        2)
            base="$(ask "Wildcard base domain [$base]: " "$base")"
            base="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
            valid_domain "$base" || { err "invalid base domain: '$base'"; return 1; }
            main="$base"; names="$base,*.$base"; mode="dns_cf" ;;
        *) err "bad choice"; return 1 ;;
    esac

    if [[ "$kind" == "1" ]]; then
        if cf_load; then cfnote="token found: $CF_SOURCE"; else cfnote="no token on this VPS; you will be asked for one"; fi
        echo
        say "Validation method:"
        say "  1) HTTP-01 on port 80   [default]"
        say "     Stops whatever listens on :80 for ~30 s, then starts it again."
        say "     Needs: $host resolves to THIS VPS, port 80 reachable, record not Cloudflare-proxied."
        say "  2) Cloudflare DNS-01   ($cfnote)"
        say "     Needs no open port; works wherever the DNS record points."
        case "$(ask "Choose [1]: " 1)" in
            1) mode="http" ;;
            2) mode="dns_cf" ;;
            *) err "bad choice"; return 1 ;;
        esac
    fi
    if [[ "$mode" == "dns_cf" ]] && ! cf_load; then
        cf_prompt || { err "no Cloudflare token; cancelled"; return 1; }
    fi

    echo
    say "Certificate authority:"
    say "  1) auto: $PRIMARY_CA, and if that fails, ${FALLBACK_CA:-none}   [default]"
    say "  2) letsencrypt only"
    say "  3) zerossl only"
    case "$(ask "Choose [1]: " 1)" in
        1) cach="auto" ;;
        2) cach="letsencrypt" ;;
        3) cach="zerossl" ;;
        *) err "bad choice"; return 1 ;;
    esac

    ecert=""; ekey=""; esvc=""
    if line="$(reg_get "$main" 2>/dev/null)"; then
        IFS=$'\t' read -r _ _ _ _ esvc ecert ekey <<<"$line"
    fi
    cert="${ecert:-$SSL_BASE/$main/fullchain.pem}"
    key="${ekey:-$SSL_BASE/$main/privkey.pem}"
    echo
    say "Services to reload after each renewal (comma list):"
    say "  auto            = whichever of apache2 / nginx is running"
    say "  <unit>          = a systemd service, e.g. xray"
    say "  docker:<name>   = restart that container"
    say "  Missing or stopped services are skipped, never an error."
    services="$(ask "Services [${esvc:-auto}]: " "${esvc:-auto}")"
    services="${services//[[:space:]]/}"

    if acme_dir "$main" >/dev/null 2>&1; then
        warn "acme.sh already has a certificate for $main."
        if yes_no "Force a fresh issue with these settings? [y/N]: " N; then
            force=1
        else
            force=-1
            ln="$(acme_dir "$main")"
            mode="$(detect_mode "$ln/$main.conf")"
            say "Keeping the existing certificate; it will only be registered and deployed."
        fi
    fi

    ips="$(getent ahosts "$host" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')"
    echo
    info "Ready:"
    say "  names:    $names"
    say "  mode:     $mode"
    say "  CA:       $cach"
    say "  reload:   $services"
    say "  cert:     $cert"
    say "  key:      $key"
    [[ "$mode" == "http" ]] && say "  DNS now:  $host -> ${ips:-<does not resolve>}"
    [[ "$force" == "1" ]] && say "  force:    yes (fresh issue)"
    if [[ "$mode" == "http" && -z "$ips" ]]; then warn "$host does not resolve; HTTP-01 will fail"; fi
    echo
    yes_no "Continue? [Y/n]: " Y || { say "Cancelled."; return 0; }
    with_lock issue_and_deploy "$main" "$names" "$mode" "$cach" "$services" "$cert" "$key" "$force"
}

# force_renew MAIN : renew now; if that fails, re-issue (same CA, then the other one if CA choice is auto)
force_renew() {
    local main="$1" line names mode cach services cert key dir cur other
    local -a ecc=() tries=()
    line="$(reg_get "$main")" || { err "$main is not registered"; return 1; }
    IFS=$'\t' read -r _ names mode cach services cert key <<<"$line"
    dir="$(acme_dir "$main")" || { err "acme.sh has no certificate for $main"; return 1; }
    [[ "$dir" == *_ecc ]] && ecc=(--ecc)
    cf_load >/dev/null 2>&1 || true
    info "Force-renewing $main"
    if acme --renew -d "$main" "${ecc[@]}" --force; then
        sync_domain "$main"
        return $?
    fi
    warn "renewal failed for $main"
    if [[ "$mode" != "http" && "$mode" != "dns_cf" ]]; then
        err "$main uses $mode; re-issue it from the menu to switch to http or dns_cf"
        return 1
    fi
    cur="$(ca_of_dir "$dir")"
    if [[ "$cur" == "zerossl" ]]; then other="letsencrypt"; else other="zerossl"; fi
    case "$cach" in
        auto) tries=("$cur" "$other") ;;
        *)    tries=("$cach") ;;
    esac
    for ca in "${tries[@]}"; do
        warn "re-issuing $main via $ca"
        if issue_core "$main" "$names" "$mode" "$ca" 1; then
            deploy_domain "$main"
            return $?
        fi
    done
    return 1
}

# safety_net : independent of acme.sh's renewal schedule (handles shorter cert
# lifetimes, refused key lengths, a CA outage). Renews when less than 1/4 of
# the lifetime (min SAFETY_MIN_DAYS days) is left, then syncs installed copies.
safety_net() {
    local main dir end start now life left thr min rc=0
    now="$(date +%s)"
    min=$(( SAFETY_MIN_DAYS * 86400 ))
    while read -r main; do
        [[ -n "$main" ]] || continue
        if ! dir="$(acme_dir "$main")" || [[ ! -s "$dir/fullchain.cer" ]]; then
            warn "$main: acme.sh has no certificate; re-issue it or remove it from the menu"
            rc=1
            continue
        fi
        end="$(cert_end_epoch "$dir/fullchain.cer")" || end=0
        start="$(cert_start_epoch "$dir/fullchain.cer")" || start=0
        life=$(( end - start )); left=$(( end - now )); thr=$(( life / 4 ))
        (( thr < min )) && thr=$min
        if (( left < thr )); then
            warn "$main: $(( left / 86400 )) days left (threshold $(( thr / 86400 ))): forcing renewal"
            force_renew "$main" || rc=1
        else
            say "$main: $(( left / 86400 )) days left, OK"
        fi
        sync_domain "$main" || rc=1
    done < <(reg_mains)
    return "$rc"
}

renew_all() {
    local rc=0
    ensure_acme || return 1
    cf_load >/dev/null 2>&1 || true
    info "Running acme.sh renewal check..."
    acme --cron || { warn "acme.sh --cron returned non-zero"; rc=1; }
    echo
    info "Safety net and deploy check..."
    safety_net || rc=1
    return "$rc"
}

redeploy_all() {
    local main rc=0 n=0
    while read -r main; do
        [[ -n "$main" ]] || continue
        n=$((n + 1))
        deploy_domain "$main" || rc=1
    done < <(reg_mains)
    (( n )) || warn "no registered domains"
    return "$rc"
}

# ----------------------------------------------------------------------------- import / remove / edit
import_existing() {
    ensure_acme || return 1
    local d base main conf names alt mode cert key svc oldline n=0
    shopt -s nullglob
    for d in "$ACME_HOME"/*/; do
        d="${d%/}"; base="${d##*/}"; main="${base%_ecc}"
        conf="$d/$main.conf"
        [[ -f "$conf" && -s "$d/fullchain.cer" ]] || continue
        if reg_get "$main" >/dev/null 2>&1; then say "already managed: $main"; continue; fi
        if ! openssl x509 -in "$d/fullchain.cer" -noout >/dev/null 2>&1; then
            warn "skipping $main: certificate unreadable"; continue
        fi
        alt="$(conf_val "$conf" Le_Alt)"
        names="$main"
        [[ -n "$alt" && "$alt" != "no" ]] && names="$main,$alt"
        mode="$(detect_mode "$conf")"
        cert="$SSL_BASE/$main/fullchain.pem"; key="$SSL_BASE/$main/privkey.pem"; svc="auto"
        if [[ -f "$OLD_MAP" ]]; then
            oldline="$(awk -F'\t' -v x="$main" '$1==x {print; exit}' "$OLD_MAP")"
            if [[ -n "$oldline" ]]; then
                cert="$(cut -f2 <<<"$oldline")"; key="$(cut -f3 <<<"$oldline")"; svc="$(cut -f4 <<<"$oldline")"
                [[ -n "$cert" ]] || cert="$SSL_BASE/$main/fullchain.pem"
                [[ -n "$key" ]] || key="$SSL_BASE/$main/privkey.pem"
                [[ -n "$svc" && "$svc" != "-" ]] || svc="auto"
            fi
        fi
        info "Importing $main  [$names]  mode=$mode  reload=$svc"
        reg_set "$main" "$names" "$mode" "auto" "$svc" "$cert" "$key"
        deploy_domain "$main" || warn "deploy failed for $main"
        n=$((n + 1))
        if [[ "$mode" == legacy-* ]]; then
            warn "$main uses $mode validation. Renewal keeps working as before; re-issue it (menu 2) to switch to HTTP-80 or Cloudflare DNS."
        fi
    done
    shopt -u nullglob
    ok "imported: $n"
}

safe_rm_dir() {
    case "$1" in
        "" | / | /etc | /etc/ssl | /root | "$SSL_BASE" | "$ACME_HOME") err "refusing to delete '$1'"; return 1 ;;
    esac
    rm -rf -- "$1" && ok "deleted $1"
}

remove_interactive() {
    local main line names mode cach services cert key dir="" refs cdir
    local -a ecc=()
    say "Registered domains:"
    main="$(pick_domain)" || return 1
    line="$(reg_get "$main")"
    IFS=$'\t' read -r _ names mode cach services cert key <<<"$line"
    yes_no "Stop renewing $main and remove it from acme-manager and acme.sh? [y/N]: " N || { say "Cancelled."; return 0; }
    if dir="$(acme_dir "$main")"; then
        [[ "$dir" == *_ecc ]] && ecc=(--ecc)
        acme --remove -d "$main" "${ecc[@]}" || warn "acme.sh --remove returned non-zero"
    else
        dir=""
    fi
    reg_del "$main"
    ok "$main removed from the registry and from acme.sh's renewal list"

    cdir="$(dirname "$cert")"
    refs="$(grep -rlsF -- "$cdir" /etc/apache2 /etc/nginx /etc/httpd /etc/xray /usr/local/etc/xray /root/xray_docker_d 2>/dev/null | head -n 20 || true)"
    if [[ -n "$refs" ]]; then
        warn "these config files still use $cdir; deleting the files breaks them on next restart:"
        printf '%s\n' "$refs" | sed 's/^/    /' >&2
    fi
    if yes_no "Also delete the certificate files ($cert, $key${dir:+, $dir})? [y/N]: " N; then
        if [[ "$cdir" == "$SSL_BASE"/* ]]; then safe_rm_dir "$cdir"; else rm -f -- "$cert" && ok "deleted $cert"; fi
        [[ -f "$key" ]] && rm -f -- "$key" && ok "deleted $key"
        [[ -n "$dir" ]] && safe_rm_dir "$dir"
    else
        say "Files kept."
    fi
}

edit_services() {
    local main line names mode cach services cert key new
    main="$(pick_domain)" || return 1
    line="$(reg_get "$main")"
    IFS=$'\t' read -r _ names mode cach services cert key <<<"$line"
    say "Current: $services"
    say "Format: comma list of auto | <systemd unit> | docker:<container>"
    new="$(ask "New services [$services]: " "$services")"
    new="${new//[[:space:]]/}"
    reg_set "$main" "$names" "$mode" "$cach" "${new:-auto}" "$cert" "$key"
    ok "$main will reload: ${new:-auto}"
    if yes_no "Reload them now? [Y/n]: " Y; then reload_domain "$main"; fi
}

# ----------------------------------------------------------------------------- status
domain_report() {
    local main="$1" line names mode cach services cert key dir f end now left issuer kbits ktype
    line="$(reg_get "$main")" || return 1
    IFS=$'\t' read -r _ names mode cach services cert key <<<"$line"
    echo
    info "$main"
    say "  names:    $names"
    say "  mode:     $mode    CA: $cach    reload: $services"
    say "  files:    $cert"
    say "            $key"
    if dir="$(acme_dir "$main")" && [[ -s "$dir/fullchain.cer" ]]; then
        f="$dir/fullchain.cer"
        issuer="$(openssl x509 -in "$f" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer=//')"
        kbits="$(openssl x509 -in "$f" -noout -text 2>/dev/null | grep -m1 -oE 'Public-Key: \([0-9]+ bit\)' | grep -oE '[0-9]+')"
        if [[ "$dir" == *_ecc ]]; then ktype="ECC"; else ktype="RSA"; fi
        end="$(cert_end_epoch "$f")" || end=0
        now="$(date +%s)"; left=$(( (end - now) / 86400 ))
        say "  issuer:   ${issuer:-?}"
        say "  key:      $ktype ${kbits:-?} bit"
        say "  expires:  $(date -d "@$end" '+%F %T %Z')  ($left days left)"
        if [[ -f "$cert" ]] && cmp -s "$f" "$cert"; then
            say "  deployed: ${G}in sync${N}"
        else
            say "  deployed: ${R}OUT OF SYNC${N} (menu 5 re-deploys)"
        fi
    else
        warn "  acme.sh has no certificate for $main"
    fi
    if [[ "$mode" == legacy-* ]]; then warn "  $main: legacy validation ($mode); re-issue via menu 2"; fi
}

status() {
    local n main any=0
    info "acme-manager $VERSION"
    say "config:     $CONF"
    say "registry:   $REG"
    say "log:        $LOG"
    if [[ -x "$ACME_BIN" ]]; then
        say "acme.sh:    $ACME_BIN ($(acme --version 2>/dev/null | tail -n1))"
    else
        warn "acme.sh is not installed"
    fi
    say "email:      ${ACME_EMAIL:-<unset>}"
    say "CA:         $PRIMARY_CA (fallback: ${FALLBACK_CA:-none})"
    if cf_load; then
        say "Cloudflare: token found (${CF_SOURCE}) ${CF_Token:0:6}…  account id: ${CF_Account_ID:-<none>}"
    else
        say "Cloudflare: no token on this VPS (DNS mode will ask for one)"
    fi
    echo
    n="$(crontab -l 2>/dev/null | grep -cF -- "$CRON_MARKER" || true)"
    case "${n:-0}" in
        0) warn "managed cron is MISSING (menu 11 repairs it)" ;;
        1) ok "cron: $(crontab -l 2>/dev/null | grep -F -- "$CRON_MARKER")" ;;
        *) warn "managed cron appears $n times (menu 11 repairs it)" ;;
    esac
    if grep -qE 'acme\.sh"?[[:space:]]+--cron' <<<"$(crontab -l 2>/dev/null)"; then
        warn "acme.sh's own cron job is present too (duplicate renewals; menu 11 removes it)"
    fi
    while read -r main; do
        [[ -n "$main" ]] || continue
        any=1
        domain_report "$main"
    done < <(reg_mains)
    (( any )) || { echo; warn "no registered domains (menu 2 issues one, menu 6 imports existing)"; }
}

# ----------------------------------------------------------------------------- cron entry / setup
cron_run() {
    local rc=0
    say "===== [$(ts)] acme-manager $VERSION cron start ====="
    cron_ensure || rc=1
    renew_all || rc=1
    say "===== [$(ts)] acme-manager cron end (rc=$rc) ====="
    return "$rc"
}

setup() {
    ensure_deps
    ensure_acme || return 1
    acme --uninstall-cronjob >/dev/null 2>&1 || true
    acme --set-default-ca --server "$PRIMARY_CA" >/dev/null 2>&1 || true
    acme --register-account -m "$ACME_EMAIL" --server "$PRIMARY_CA" >/dev/null 2>&1 || true
    cron_ensure
    echo
    info "Importing certificates acme.sh already has..."
    import_existing
}

usage() {
    cat <<USAGE
acme-manager $VERSION
  acme-manager            interactive menu
  acme-manager --status   print status
  acme-manager --cron     daily job (installed in root's crontab)
  acme-manager --setup    install deps/acme.sh, repair cron, import existing certs
Internal (used by acme.sh): --pre-hook, --post-hook, --reload DOMAIN
USAGE
}

# ----------------------------------------------------------------------------- menu
run() {
    local rc
    "$@"
    rc=$?
    (( rc == 0 )) || err "action finished with errors (exit $rc)"
    return 0
}

menu() {
    local c
    while true; do
        [[ -t 1 ]] && clear
        info "========================================"
        info "      ACME TLS Manager  v$VERSION"
        info "========================================"
        echo
        say " 1) Status"
        say " 2) Issue / re-issue a certificate"
        say " 3) Renew all now (acme.sh check + safety net + deploy)"
        say " 4) Force-renew one domain"
        say " 5) Re-deploy all (copy files + reload services)"
        say " 6) Import certificates acme.sh already has"
        say " 7) Remove a domain"
        say " 8) Change services reloaded for a domain"
        say " 9) Cloudflare token (show / set / clear)"
        say "10) Show acme.sh certificate list"
        say "11) Repair cron (add if missing, remove duplicates)"
        say "12) Remove managed cron"
        say "13) Show recent log"
        say " 0) Exit"
        echo
        read -r -p "Choose: " c || exit 0
        echo
        case "$c" in
            1) run status ;;
            2) run issue_interactive ;;
            3) run with_lock renew_all ;;
            4) run with_lock force_renew "$(pick_domain || true)" ;;
            5) run with_lock redeploy_all ;;
            6) run with_lock import_existing ;;
            7) run with_lock remove_interactive ;;
            8) run edit_services ;;
            9) run cf_menu ;;
            10) if [[ -x "$ACME_BIN" ]]; then acme --list; else warn "acme.sh is not installed"; fi ;;
            11) run cron_ensure ;;
            12) yes_no "Remove the managed cron? Certificates stop renewing. [y/N]: " N && run cron_remove ;;
            13) tail -n 80 "$LOG" 2>/dev/null || warn "no log yet" ;;
            0 | q | Q) exit 0 ;;
            "") continue ;;
            *) err "bad choice: $c" ;;
        esac
        pause
    done
}

case "${1:-}" in
    --pre-hook)  hook_pre ;;
    --post-hook) hook_post ;;
    --reload)    [[ -n "${2:-}" ]] || { err "usage: acme-manager --reload DOMAIN"; exit 2; }; reload_domain "$2" ;;
    --cron)      need_root; reg_init; with_lock cron_run ;;
    --setup)     need_root; reg_init; with_lock setup ;;
    --status)    need_root; reg_init; status ;;
    --version)   echo "$VERSION" ;;
    -h | --help) usage ;;
    "")          need_root; reg_init; menu ;;
    *)           err "unknown option: $1"; usage; exit 2 ;;
esac
EOF_MANAGER

if ! bash -n "$TMP_MANAGER"; then
	echo "ERROR: generated acme-manager has a syntax error; nothing was replaced" >&2
	exit 1
fi
chmod 755 "$TMP_MANAGER"
mv -f "$TMP_MANAGER" "$MANAGER"
trap - EXIT

# -----------------------------------------------------------------------------
# 2. Config: create once; later runs only change the email if ACME_EMAIL is set
# -----------------------------------------------------------------------------
if [[ ! -f "$CONF" ]]; then
	{
		echo "# acme-manager config (sourced by bash; keep KEY=value lines)"
		printf 'ACME_EMAIL=%q\n' "${ACME_EMAIL:-$DEFAULT_EMAIL}"
		printf 'ACME_HOME=%q\n' "/root/.acme.sh"
		printf 'SSL_BASE=%q\n' "/etc/ssl/acme-managed"
		echo "# CA used first, and the one tried when it fails (CA choice 'auto')"
		echo "PRIMARY_CA=letsencrypt"
		echo "FALLBACK_CA=zerossl"
		echo "# Force renewal when fewer days than max(lifetime/4, this) are left"
		echo "SAFETY_MIN_DAYS=10"
		echo "# Optional. Empty = use CF_TOKEN / ACCOUNT_ID from the environment or /root/.bashrc"
		echo "CONF_CF_TOKEN=''"
		echo "CONF_CF_ACCOUNT_ID=''"
	} >"$CONF"
	echo "Created $CONF"
elif [[ -n "${ACME_EMAIL:-}" ]]; then
	tmp_conf="$(mktemp "$CONF_DIR/.conf.XXXXXX")"
	grep -vE '^ACME_EMAIL=' "$CONF" >"$tmp_conf" || true
	printf 'ACME_EMAIL=%q\n' "$ACME_EMAIL" >>"$tmp_conf"
	mv -f "$tmp_conf" "$CONF"
	echo "Updated ACME_EMAIL in $CONF"
else
	echo "Kept existing $CONF"
fi
chmod 600 "$CONF"

touch "$LOG"
chmod 600 "$LOG"

cat >"$LOGROTATE" <<'EOF_LOGROTATE'
/var/log/acme-manager.log {
    monthly
    rotate 6
    compress
    missingok
    notifempty
    create 600 root root
}
EOF_LOGROTATE

# -----------------------------------------------------------------------------
# 3. Dependencies, acme.sh, single cron line, import existing certificates
# -----------------------------------------------------------------------------
echo ""
"$MANAGER" --setup || echo "WARN: setup finished with errors; run: acme-manager --status" >&2

echo ""
echo "Installed: $MANAGER"
echo "Config:    $CONF"
echo "Registry:  $CONF_DIR/domains.tsv"
echo "Log:       $LOG"
echo ""
echo "Next:"
echo "  acme-manager            # menu; option 2 issues a new certificate"
echo "  acme-manager --status"
