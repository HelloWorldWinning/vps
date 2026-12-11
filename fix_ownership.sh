#!/usr/bin/env bash
# Run from the directory containing docker-compose.yml
#   sudo ./fix_ownership.sh            dry-run
#   sudo ./fix_ownership.sh --apply    apply
set -uo pipefail

APPLY=0
case "${1:-}" in
  "") ;;
  --apply) APPLY=1 ;;
  *) echo "usage: $0 [--apply]"; exit 1 ;;
esac

[ "$(id -u)" -eq 0 ] || { echo "run as root"; exit 1; }
for b in docker find stat xargs awk grep; do
  command -v "$b" >/dev/null || { echo "missing: $b"; exit 1; }
done
found=0
for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
  [ -f "$f" ] && found=1
done
[ $found = 1 ] || { echo "no compose file in $(pwd)"; exit 1; }
if docker compose version >/dev/null 2>&1; then DC="docker compose"
elif command -v docker-compose >/dev/null; then DC="docker-compose"
else echo "docker compose not found"; exit 1; fi

ROOT=$(pwd -P)
TS=$(date +%Y%m%d-%H%M%S)
LOG="$ROOT/own_fix_$TS.log"
UNDO="$ROOT/own_fix_$TS.undo.sh"
exec > >(tee -a "$LOG") 2>&1
echo "mode=$([ $APPLY = 1 ] && echo APPLY || echo DRY-RUN)  root=$ROOT  $(date -Is)"

# scan_mount SRC UID GID -> lines: KIND<TAB>old_uid:gid<TAB>path
#   CHOWN = unusable by UID:GID, fixed by chown alone
#   CHMOD = unusable even if owned by UID (mode problem; reported only)
# Pure mode-bit evaluation as root: works even when SRC is under /root (0700).
scan_mount() {
  find "$1" -xdev \( -type f -o -type d \) ! -name $'*\n*' \
       -printf '%U\t%G\t%m\t%y\t%p\n' 2>/dev/null |
  awk -F'\t' -v u="$2" -v g="$3" '
    function okc(d,y){ return (d%4>=2) && (y!="d" || d%2==1) }
    { m=$3%1000; o=int(m/100)%10; gr=int(m/10)%10; ot=m%10
      cls = ($1==u) ? o : (($2==g) ? gr : ot)
      if (!okc(cls,$4)) print (okc(o,$4) ? "CHOWN" : "CHMOD") "\t" $1 ":" $2 "\t" $5 }'
}

RECREATE=" "; n_prob=0; n_fixed=0
CIDS=$($DC ps -aq 2>/dev/null)
[ -n "$CIDS" ] || { echo "no containers for this project; run: $DC up -d"; exit 1; }

for c in $CIDS; do
  name=$(docker inspect -f '{{.Name}}' "$c"); name=${name#/}
  svc=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c")
  state=$(docker inspect -f '{{.State.Status}}' "$c")
  pid=$(docker inspect -f '{{.State.Pid}}' "$c")
  echo; echo "== $name  service=$svc  state=$state"
  if [ "$state" != running ] || [ "$pid" = 0 ]; then
    echo "   SKIP: not running (runtime uid unknown). Start it, re-run."; continue
  fi
  uid=$(awk '/^Uid:/{print $3}' "/proc/$pid/status")
  gid=$(awk '/^Gid:/{print $3}' "/proc/$pid/status")
  echo "   pid1 uid:gid = $uid:$gid"

  mounts=$(docker inspect -f '{{range .Mounts}}{{.Type}}|{{.Source}}|{{.Destination}}|{{.RW}}{{"\n"}}{{end}}' "$c")
  while IFS='|' read -r t src dst rw; do
    [ "$t" = bind ] || continue
    case "$src" in "$ROOT"/?*) ;; *) echo "   skip $src (not strictly under $ROOT)"; continue ;; esac
    echo "   bind $src -> $dst  rw=$rw"

    # [A] file mount that Docker auto-created as a directory
    if [ -d "$src" ] && [[ $dst =~ \.(conf|cfg|ini|json|ya?ml|toml|env|pem|key|crt|cer|txt|sh|properties|xml|lua|js)$ ]]; then
      if [ -z "$(ls -A "$src")" ]; then
        n_prob=$((n_prob+1))
        echo "   [A] empty directory where a file is expected"
        if [ $APPLY = 1 ]; then
          if rmdir "$src" && : > "$src" && chmod 644 "$src"; then
            n_fixed=$((n_fixed+1)); RECREATE="$RECREATE$svc "
            echo "       -> replaced by empty file; $svc will be recreated"
          fi
        else
          echo "       -> would replace by empty file and recreate $svc"
        fi
      else
        echo "   [A?] non-empty directory where a file is expected: manual check"
      fi
      continue
    fi

    [ -d "$src" ]      || { echo "   file mount: skipped"; continue; }
    [ "$rw" = true ]   || { echo "   read-only: skipped"; continue; }
    [ "$uid" != 0 ]    || { echo "   pid1 is root: nothing to check"; continue; }

    # [B] entries the runtime uid cannot write
    scan=$(scan_mount "$src" "$uid" "$gid")
    nchown=$(printf '%s\n' "$scan" | grep -c '^CHOWN' || true)
    nchmod=$(printf '%s\n' "$scan" | grep -c '^CHMOD' || true)
    if [ "$nchown" -eq 0 ] && [ "$nchmod" -eq 0 ]; then
      echo "   OK: every entry usable by $uid:$gid"; continue
    fi
    n_prob=$((n_prob+1))
    echo "   [B] chown-fixable: $nchown | mode problems (not touched): $nchmod"
    printf '%s\n' "$scan" | awk -F'\t' 'NF{print "       " $1 "  was " $2 "  " $3}' | head -8

    if [ $APPLY = 1 ] && [ "$nchown" -gt 0 ]; then
      [ -f "$UNDO" ] || echo '#!/usr/bin/env bash' > "$UNDO"
      printf '%s\n' "$scan" | awk -F'\t' '$1=="CHOWN"' |
        while IFS=$'\t' read -r _ old p; do printf 'chown -h %s %q\n' "$old" "$p" >> "$UNDO"; done
      if printf '%s\n' "$scan" | awk -F'\t' '$1=="CHOWN"{print $3}' | xargs -d '\n' -r chown -h "$uid:$gid"; then
        n_fixed=$((n_fixed+nchown))
      fi
      left=$(scan_mount "$src" "$uid" "$gid" | grep -c . || true)
      echo "       after fix: $left entries still unusable by $uid:$gid"
    fi
  done <<< "$mounts"
done

if [ $APPLY = 1 ] && [ -n "${RECREATE// /}" ]; then
  for s in $(printf '%s\n' $RECREATE | sort -u); do
    echo; echo "recreating service: $s"
    $DC up -d --no-deps --force-recreate "$s"
  done
fi

echo
for f in docker.env .env; do
  [ -f "$f" ] && [ -n "$(find "$f" -maxdepth 0 -perm /o+r)" ] &&
    echo "NOTE: $f is world-readable and holds secrets; consider: chmod 600 $f"
done
echo "problems=$n_prob  fixed=$n_fixed  log=$LOG$( [ -f "$UNDO" ] && echo "  undo=$UNDO")"
[ $APPLY = 1 ] || { [ "$n_prob" -gt 0 ] && echo "dry-run only. re-run with: sudo ./fix_ownership.sh --apply"; }
