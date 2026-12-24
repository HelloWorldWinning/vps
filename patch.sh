#!/usr/bin/env bash
# patch.sh — run inside the "vps" repo folder. Modifies ONLY pre_tcpx.sh.
#
# Fixes:
#   1. Root cause: echo_To_bashrc.txt contains
#        export PATH="/root/anaconda3/bin:/usr/local/sbin:...:/bin"
#      which WIPES PATH. When appended at the bottom of ~/.bashrc it removes
#      ~/.autojump/bin, ~/.fzf/bin, ~/.local/bin (zoxide), ~/.cargo/bin
#      -> autojump/fzf/zoxide break. pre_tcpx.sh now:
#        a) rewrites that line in ~/.bashrc to PREPEND instead of replace
#        b) appends a PATH guard at the very end of ~/.bashrc (idempotent)
#   2. zram step "|| exit 1" would abort before the ~/.bashrc marker block
#      and reboot -> changed to warn-and-continue.
#
# Usage:  cd /path/to/vps && bash patch.sh
set -euo pipefail

TARGET="pre_tcpx.sh"
TAG="pre_tcpx_path_fix"

[ -f "$TARGET" ] || { echo "[ERR] $TARGET not found. Run me inside the vps folder." >&2; exit 1; }

if grep -qF "$TAG" "$TARGET"; then
	echo "[SKIP] $TARGET already patched ($TAG found). Nothing to do."
	exit 0
fi

grep -qE '^reboot[[:space:]]*$' "$TARGET" || { echo "[ERR] no 'reboot' line found in $TARGET; aborting." >&2; exit 1; }

# ---------- backup ----------
BAK="${TARGET}.bak.$(date +%Y%m%d_%H%M%S)"
cp -p "$TARGET" "$BAK"
echo "[OK]   backup: $BAK"

restore() {
	echo "[ERR] patch failed, restoring backup" >&2
	cp -p "$BAK" "$TARGET"
}
trap restore ERR

# ---------- fix 2: zram '|| exit 1' -> warn (skip commented lines) ----------
sed -i -E '/^[[:space:]]*#/! { /install_zram\.sh/ s/\|\| exit 1[[:space:]]*$/|| echo "[WARN] zram step failed, continuing" >\&2/ }' "$TARGET"

# ---------- fix 1: insert PATH fix block before the LAST 'reboot' line ----------
BLOCK=$(mktemp)
cat >"$BLOCK" <<'BLOCK_EOF'
# >>> pre_tcpx_path_fix >>>
# echo_To_bashrc.txt hard-resets PATH; turn it into a prepend (idempotent)
sed -i 's|^export PATH="/root/anaconda3/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"[[:space:]]*$|export PATH="/root/anaconda3/bin:$PATH"|' ~/.bashrc
# PATH guard at the very end of ~/.bashrc: keep user tool dirs reachable
if ! grep -qF 'bashrc_path_guard' ~/.bashrc; then
	cat >>~/.bashrc <<'GUARD_EOF'
# >>> bashrc_path_guard >>>
for _p in "$HOME/.autojump/bin" "$HOME/.fzf/bin" "$HOME/.local/bin" "$HOME/.cargo/bin"; do
	[ -d "$_p" ] || continue
	case ":$PATH:" in *":$_p:"*) ;; *) PATH="$PATH:$_p" ;; esac
done
unset _p
export PATH
# <<< bashrc_path_guard <<<
GUARD_EOF
fi
# <<< pre_tcpx_path_fix <<<

BLOCK_EOF

LAST=$(grep -nE '^reboot[[:space:]]*$' "$TARGET" | tail -1 | cut -d: -f1)
OUT=$(mktemp)
awk -v n="$LAST" -v bf="$BLOCK" '
	NR == n { while ((getline l < bf) > 0) print l; close(bf) }
	{ print }
' "$TARGET" >"$OUT"
cat "$OUT" >"$TARGET" # keep original perms/owner
rm -f "$OUT" "$BLOCK"

# ---------- verify ----------
bash -n "$TARGET"
grep -qF "$TAG" "$TARGET"
if grep -nE '^[^#]*install_zram\.sh.*\|\| exit 1' "$TARGET"; then
	echo "[ERR] zram exit 1 still present" >&2
	false
fi
trap - ERR

echo "[OK]   $TARGET patched, syntax OK"
echo "---------------- diff ----------------"
diff -u "$BAK" "$TARGET" || true
echo "--------------------------------------"
echo "Revert with:  cp -p '$BAK' '$TARGET'"
