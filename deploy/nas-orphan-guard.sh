#!/bin/bash
# nas-orphan-guard.sh — clear unit processes a systemd re-exec inside the `nas`
# instance left behind, then start their units again.
#
# Inside an unprivileged container the kernel refuses signals across the
# user-namespace boundary, so a unit whose processes predate a systemd re-exec
# can be neither stopped nor killed from inside the instance:
#
#   systemctl stop <unit>     -> "Failed to kill control group ... Permission denied"
#   kill -TERM/-KILL <pid>    -> "Operation not permitted"
#   avahi-daemon -k           -> "Failed to kill daemon: Permission denied"
#
# systemd then reports the unit failed while the orphan keeps serving, and the
# next start dies on the socket the orphan holds — the 2026-12-05 shape: nginx
# failed with the desktop still up, because PID 146 held :80 across a
# `systemd --system --deserialize=17` re-exec.
#
# The host *can* signal those processes, so this guard maps every container PID
# still in a failed unit's cgroup to its host PID through /proc/<pid>/status
# NSpid (checked against the lxc.payload.<instance> cgroup, so equal inner PIDs
# in two instances cannot be confused), terminates it here, then resets and
# starts the unit inside the instance. It never restarts the instance: that
# would also drop the SMB share and the desktop for everyone.
#
# A unit that stayed *active* is not exempt, because that is the other half of
# the same fault. On 2026-12-13 five `nmbd` processes held :137 — the unit was
# active with one MainPID and four copies it had failed to kill were still in
# the cgroup, so `\\orion-nas` was answered by processes no unit owned. Only
# failed units were swept then, and the duplicates survived every deploy. The
# sweep below reaps a process in one of ACTIVE_UNITS when all of these hold:
#
#   * it is in the unit's cgroup but is not the MainPID,
#   * its parent is the instance's init (it was re-parented, so the daemon that
#     forked it is gone — a live daemon's own workers still have it as parent),
#   * it started before the current MainPID, so it cannot belong to the
#     incarnation the unit is running now.
#
# Nothing is restarted for that case: the unit is already serving with a live
# main process, and only the strays are removed.
#
# Usage:
#   nas-orphan-guard.sh            repair and report
#   nas-orphan-guard.sh --report   report only, change nothing
#   INSTANCE=nas nas-orphan-guard.sh
#   ACTIVE_UNITS="nmbd smbd" nas-orphan-guard.sh
#
# Exit: 0 nothing wrong or everything repaired, 1 something is still wrong.
set -uo pipefail

INSTANCE=${INSTANCE:-nas}
INCUS=${INCUS:-/usr/bin/incus}
# Daemons that keep a socket open and must never run twice in the instance.
ACTIVE_UNITS=${ACTIVE_UNITS:-nmbd smbd wsdd avahi-daemon}
REPORT_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --report) REPORT_ONLY=1 ;;
    -h|--help) sed -n '2,52p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

LOG() { echo "nas-orphan-guard: $*"; }

instance_running() {
  [ "$("$INCUS" list "$INSTANCE" --format csv -c s 2>/dev/null)" = "RUNNING" ]
}

# stdin is closed so the guard can run from cron or a heredoc without the
# container's payload swallowing the caller's input.
in_instance() { "$INCUS" exec "$INSTANCE" -- "$@" </dev/null 2>/dev/null; }

candidate_units() {
  in_instance systemctl list-units --all --plain --no-legend --no-pager \
    --state=failed --state=activating |
    awk '{ print $1 }' | grep -E '\.service$' | sort -u
}

leftover_pids() { # <unit> — container PIDs still in its cgroup
  local unit=$1
  case "$unit" in *.service) ;; *) unit="$unit.service" ;; esac
  in_instance cat "/sys/fs/cgroup/system.slice/$unit/cgroup.procs" |
    grep -E '^[0-9]+$'
}

host_pid_map() { # inner-pid host-pid, for this instance only
  local proc inner cg
  for proc in /proc/[0-9]*; do
    inner=$(sed -n 's/^NSpid:[[:space:]]*//p' "$proc/status" 2>/dev/null | awk '{ print $NF }')
    [ -n "$inner" ] || continue
    cg=$(cat "$proc/cgroup" 2>/dev/null) || continue
    case "$cg" in
      *"/lxc.payload.$INSTANCE/"*) printf '%s %s\n' "$inner" "${proc#/proc/}" ;;
    esac
  done
}

proc_field() { # <host-pid> <field-number> — one field of /proc/<pid>/stat
  local stat
  stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  stat=${stat#*) }              # drop "pid (comm) "; comm may contain spaces
  printf '%s\n' "$(awk -v n="$2" '{ print $(n - 2) }' <<<"$stat")"
}

host_of() { # <map> <inner-pid>
  awk -v want="$2" '$1 == want { print $2; exit }' <<<"$1"
}

terminate_host_pid() { # <host-pid>
  local host=$1
  kill -TERM "$host" 2>/dev/null
  for _ in $(seq 1 40); do kill -0 "$host" 2>/dev/null || break; sleep 0.25; done
  if kill -0 "$host" 2>/dev/null; then
    LOG "host PID $host ignored SIGTERM — SIGKILL"
    kill -KILL "$host" 2>/dev/null
    sleep 0.5
  fi
  if kill -0 "$host" 2>/dev/null; then
    LOG "host PID $host survived SIGKILL"
    return 1
  fi
  return 0
}

repair_unit() { # <unit> <map>
  local unit=$1 map=$2 pids pid host state sub main
  sub=$(in_instance systemctl show -p SubState --value "$unit")
  case "$sub" in
    # A unit that is merely starting has a live process it means to keep.
    failed|auto-restart) ;;
    *) return 0 ;;
  esac
  pids=$(leftover_pids "$unit")
  if [ -z "$pids" ]; then
    LOG "$unit: $sub with no left-over process — left alone"
    return 0
  fi
  main=$(in_instance systemctl show -p MainPID --value "$unit")
  case "$main" in
    ''|0) ;;                                   # no live main: the cgroup holds orphans
    *) LOG "$unit: live main process $main — left alone"; return 0 ;;
  esac
  if [ "$REPORT_ONLY" -eq 1 ]; then
    LOG "$unit: left-over process(es) $(echo $pids) — would be terminated from the host"
    return 1
  fi

  for pid in $pids; do
    host=$(host_of "$map" "$pid")
    if [ -z "$host" ]; then
      LOG "$unit: container PID $pid has no host PID — not signalable from here"
      return 1
    fi
    LOG "$unit: terminating container PID $pid (host PID $host)"
    terminate_host_pid "$host" || return 1
  done

  in_instance systemctl reset-failed "$unit"
  if in_instance systemctl is-enabled --quiet "$unit"; then
    LOG "$unit: starting again"
    in_instance systemctl start "$unit"
  fi
  state=$(in_instance systemctl is-active "$unit")
  [ -n "$state" ] || state=unknown
  LOG "$unit: now $state"
  [ "$state" != "failed" ]
}

reap_active_duplicates() { # <unit> <map> <init-host-pid>
  local unit=$1 map=$2 init=$3 main main_host main_start pid host ppid start
  local strays="" state
  [ -n "$(in_instance systemctl list-unit-files --no-legend "$unit.service")" ] || return 0
  state=$(in_instance systemctl is-active "$unit")
  [ "$state" = "active" ] || return 0
  main=$(in_instance systemctl show -p MainPID --value "$unit")
  main=${main//[[:space:]]/}
  case "$main" in ''|0) return 0 ;; esac
  main_host=$(host_of "$map" "$main")
  [ -n "$main_host" ] || return 0
  main_start=$(proc_field "$main_host" 22) || return 0

  for pid in $(leftover_pids "$unit"); do
    [ "$pid" = "$main" ] && continue
    host=$(host_of "$map" "$pid")
    [ -n "$host" ] || continue
    ppid=$(proc_field "$host" 4) || continue
    start=$(proc_field "$host" 22) || continue
    [ "$ppid" = "$init" ] || continue          # still a child of the live daemon
    [ "$start" -lt "$main_start" ] || continue # younger than this incarnation
    strays="$strays $pid"
  done
  [ -n "$strays" ] || return 0

  if [ "$REPORT_ONLY" -eq 1 ]; then
    LOG "$unit: active on main PID $main, but process(es)$strays predate it — would be reaped"
    return 1
  fi
  for pid in $strays; do
    host=$(host_of "$map" "$pid")
    LOG "$unit: active on main PID $main — reaping re-parented PID $pid (host PID $host)"
    terminate_host_pid "$host" || return 1
  done
  # The unit was serving through this PID's socket before; make sure it still is.
  state=$(in_instance systemctl is-active "$unit")
  if [ "$state" != "active" ]; then
    LOG "$unit: no longer active after reaping — left for the next run"
    return 1
  fi
  LOG "$unit: still active on main PID $main"
  return 0
}

if ! instance_running; then
  LOG "instance $INSTANCE is not running — nothing to do"
  exit 0
fi

map=$(host_pid_map)
init=$(host_of "$map" 1)

rc=0
for unit in $(candidate_units); do
  repair_unit "$unit" "$map" || rc=1
done
for unit in $ACTIVE_UNITS; do
  [ -n "$init" ] || { LOG "no host PID for $INSTANCE init — skipping active-unit sweep"; rc=1; break; }
  reap_active_duplicates "$unit" "$map" "$init" || rc=1
done
exit "$rc"
