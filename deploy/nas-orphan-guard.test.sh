#!/bin/bash
# One-off: prove the widened nas-orphan-guard reaps a duplicate that systemd
# left behind in a still-active unit, and that its alerting never fails a run.
# Runs on the incus host with a throwaway unit, then removes it. Safe to re-run.
set -uo pipefail
exec </dev/null          # every `incus exec` below must not eat the caller's stdin
INCUS=${INCUS:-incus}
CT=nas
GUARD=/usr/local/sbin/nas-orphan-guard.sh
UNIT=guard-test

cleanup() {
  "$INCUS" exec "$CT" -- systemctl stop "$UNIT" >/dev/null 2>&1
  for p in /proc/[0-9]*; do
    grep -q "lxc.payload.$CT" "$p/cgroup" 2>/dev/null || continue
    tr '\0' ' ' <"$p/cmdline" 2>/dev/null | grep -q '^sleep 900' || continue
    kill -TERM "${p#/proc/}" 2>/dev/null
  done
  sleep 1
  "$INCUS" exec "$CT" -- systemctl reset-failed "$UNIT" >/dev/null 2>&1
  "$INCUS" exec "$CT" -- systemctl disable --now "$UNIT" >/dev/null 2>&1
  "$INCUS" exec "$CT" -- rm -f "/etc/systemd/system/$UNIT.service"
  "$INCUS" exec "$CT" -- systemctl daemon-reload >/dev/null 2>&1
}
trap cleanup EXIT

echo "== baseline: real units =="
"$GUARD" --report; echo "baseline rc=$?"

"$INCUS" exec "$CT" -- bash -c "cat >/etc/systemd/system/$UNIT.service <<'EOF'
[Unit]
Description=orphan guard test
[Service]
Type=simple
ExecStart=/bin/sleep 900
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload; systemctl enable --now $UNIT >/dev/null"

"$INCUS" exec "$CT" -- systemctl restart "$UNIT" >/dev/null 2>&1
sleep 1

echo "== duplicate created =="
"$INCUS" exec "$CT" -- bash -c "systemctl is-active $UNIT; systemctl show -p MainPID --value $UNIT; cat /sys/fs/cgroup/system.slice/$UNIT.service/cgroup.procs | tr '\n' ' '; echo"

# NOTIFY=0 everywhere a duplicate exists: the throwaway unit must not page the
# estate channel.
echo "== report mode =="
NOTIFY=0 ACTIVE_UNITS="$UNIT" "$GUARD" --report; echo "report rc=$?"

# The alert is best-effort: with no credentials it logs and leaves the verdict
# alone. This runs while the duplicate still exists, so the notify path is
# actually entered.
echo "== report mode with no ntfy credentials =="
NOTIFY=1 NOTIFY_ENV=/nonexistent ACTIVE_UNITS="$UNIT" "$GUARD" --report
echo "no-credential rc=$?"

echo "== repair mode =="
NOTIFY=0 ACTIVE_UNITS="$UNIT" "$GUARD"; echo "repair rc=$?"

echo "== after =="
"$INCUS" exec "$CT" -- bash -c "systemctl is-active $UNIT; systemctl show -p MainPID --value $UNIT; cat /sys/fs/cgroup/system.slice/$UNIT.service/cgroup.procs | tr '\n' ' '; echo"

echo "== second repair is a no-op =="
NOTIFY=0 ACTIVE_UNITS="$UNIT" "$GUARD"; echo "noop rc=$?"
