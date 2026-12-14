#!/usr/bin/env bash
# Weekly NAS drill: restart the container the way a reboot does, then prove that
# everything the Windows clients depend on came back — both SMB daemons, the
# NetBIOS names, a live SMB listener, the app's own health, and the orphan guard.
#
# Run on the incus host (i2). Exit status is the number of failed checks, so a
# failed drill is a failed unit and pages through estate-notify@.
# Usage: ./nas-restart-drill.sh [-h]
set -uo pipefail

case "${1:-}" in
  -h|--help) sed -n '2,/^set -uo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
esac

CT=${ORION_CONTAINER:-nas}
GUARD=${GUARD:-/usr/local/sbin/nas-orphan-guard.sh}
fails=0

ok()  { printf '  \033[32mok\033[0m   %s\n' "$*"; }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; fails=$((fails + 1)); }

# Everything runs inside the container; capture output so a failing command is a
# verdict rather than a reason to abort (set -e is deliberately off).
in_ct() { incus exec "$CT" -- "$@" 2>&1; }

echo "== 1. restart $CT"
start=$(date +%s)
# `incus restart` reads stdin when it is not a tty and then never returns, which
# looks exactly like success: redirect it explicitly.
if incus restart "$CT" </dev/null >/dev/null 2>&1; then
  ok "restart returned in $(( $(date +%s) - start ))s"
else
  bad "incus restart $CT failed"
fi

echo "== 2. the container is running and the daemons are up"
state=""
for _ in $(seq 1 60); do
  state=$(incus list "$CT" --format csv -c s 2>/dev/null | tr -d '[:space:]')
  [ "$state" = RUNNING ] && break
  sleep 2
done
[ "$state" = RUNNING ] && ok "state RUNNING" || bad "state '${state:-unknown}'"

# smbd serves the shares, nmbd answers NetBIOS, wsdd advertises the share to
# Windows discovery. winbind is not in use on this box, so it is not asserted.
for d in smbd nmbd wsdd; do
  st=""
  for _ in $(seq 1 45); do
    st=$(in_ct systemctl is-active "$d" | head -1)
    [ "$st" = active ] && break
    sleep 2
  done
  [ "$st" = active ] && ok "$d active" || bad "$d is '${st:-unknown}'"
done

echo "== 3. SMB answers and the names are advertised"
# A refused anonymous tree connect is still an answer: the server has to be up to
# say NT_STATUS_ACCESS_DENIED, and that is what a Windows client with a bad
# password sees too. Silence is the failure.
probe=$(in_ct sh -c 'smbclient -L 127.0.0.1 -N 2>&1' | head -4)
case "$probe" in
  *NT_STATUS*) ok "smbd answered ($(printf '%s' "$probe" | grep -o 'NT_STATUS_[A-Z_]*' | head -1))" ;;
  *) bad "smbd did not answer: $(printf '%s' "$probe" | head -2 | tr '\n' ' ')" ;;
esac

names=$(in_ct nmblookup -A 127.0.0.1 | grep -c 'ORION-NAS')
[ "$names" -ge 3 ] && ok "NetBIOS advertises ORION-NAS (<00> <03> <20>)" ||
  bad "nmblookup shows $names ORION-NAS lines (want 3)"

echo "== 4. the app and the guard came back"
health=$(in_ct curl -sS -H 'Host: orion.locker' 'http://127.0.0.1/health?format=json' 2>/dev/null)
case "$health" in
  *'"status":"operational"'*|*'"status": "operational"'*) ok "app health operational" ;;
  *) bad "app health: $(printf '%s' "$health" | head -c 100)" ;;
esac

if "$GUARD" --report >/tmp/nas-drill-guard.out 2>&1; then
  ok "orphan guard reports clean"
else
  bad "orphan guard: $(tail -2 /tmp/nas-drill-guard.out | tr '\n' ' ')"
fi

echo
[ "$fails" -eq 0 ] && echo "drill passed: the NAS came back" || echo "$fails check(s) failed"
exit "$fails"
