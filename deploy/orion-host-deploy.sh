#!/usr/bin/env bash
# Run an orion deploy from the Incus host, and make the API actually restart.
#
# The container's systemd cannot kill the API's own cgroup: every restart logs
#   Failed to kill control group /system.slice/orion-api.service: Permission denied
#   Unit process <pid> (python3) remains running after unit stopped
# so the old process keeps :8099, the new one dies with EADDRINUSE, and the
# deploy either rolls back or (worse) passes its health check against the old
# code. AH00526 is not involved; this is a signal-permission bug in the nested
# systemd, not a bad unit file.
#
# This wrapper is the fix: it runs the deploy inside the container, then checks
# that the API is serving the build written to /opt/orion/version.json. If it is
# not, the leftover process is killed from the host — where the kill is allowed —
# and the unit is started again. Deploys then finish unattended.
#
#   orion-deploy                 # origin/main
#   orion-deploy <sha|tag|ref>   # passed through to /opt/orion/deploy.sh
#
# Exit status is the deploy's, except that an API still serving the wrong build
# exits 4 even if the deploy script called it healthy.

set -uo pipefail

CT=${ORION_CONTAINER:-nas}
DEPLOY=${ORION_DEPLOY_SCRIPT:-/opt/orion/deploy.sh}
HEALTH=http://127.0.0.1:8099/api/health

log() { printf '%s orion-deploy: %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }

# Kill any orion-api process from the host namespace. The cgroup match keeps
# this to the service's own processes; the command-line match keeps it to the
# API (not a shell that happens to mention it).
kill_leftovers() {
  local p pid cmd found=0
  for p in /proc/[0-9]*; do
    grep -q 'orion-api\.service' "$p/cgroup" 2>/dev/null || continue
    cmd=$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null) || continue
    case "$cmd" in
      *orion-api.py*) ;;
      *) continue ;;
    esac
    pid=${p#/proc/}
    log "killing leftover orion-api host pid $pid"
    kill -9 "$pid" 2>/dev/null || log "could not kill $pid"
    found=1
  done
  [ "$found" = 1 ] && sleep 1
  return 0
}

api_build() {
  incus exec "$CT" -- curl -fsS -m 5 "$HEALTH" 2>/dev/null |
    sed -n 's/.*"build": *"\([^"]*\)".*/\1/p'
}

# The API serves `build` from /opt/orion/version.json, and the deploy writes
# that file before anything is restarted — so a matching build is not proof the
# new code is running. On 2026-12-14 this wrapper reported "API is serving the
# deployed build" while a process started the previous day still answered on
# :8099 with its old code. A process is current only if it started after the
# file it executes was written.
api_is_current() {
  local pid age etimes
  pid=$(incus exec "$CT" -- systemctl show orion-api -p MainPID --value 2>/dev/null |
    tr -d '[:space:]')
  case "$pid" in ''|0) return 1 ;; esac
  age=$(incus exec "$CT" -- sh -c 'echo $(( $(date +%s) - $(stat -c %Y /opt/orion/orion-api.py) ))' 2>/dev/null |
    tr -d '[:space:]')
  etimes=$(incus exec "$CT" -- ps -o etimes= -p "$pid" 2>/dev/null | tr -d '[:space:]')
  case "$age" in ''|*[!0-9]*) return 1 ;; esac
  case "$etimes" in ''|*[!0-9]*) return 1 ;; esac
  # Two seconds of slack for a start that races the install of the file.
  [ "$etimes" -le $((age + 2)) ]
}

api_ok() {
  local want got
  want=$(incus exec "$CT" -- cat /opt/orion/version.json 2>/dev/null |
    sed -n 's/.*"build": *"\([^"]*\)".*/\1/p')
  got=$(api_build)
  [ -n "$want" ] && [ "$want" = "$got" ] && api_is_current
}

# Replace a stale process and wait for the unit to come back on the new build.
restart_api() {
  local i
  kill_leftovers
  incus exec "$CT" -- systemctl reset-failed orion-api >/dev/null 2>&1 || true
  incus exec "$CT" -- systemctl start orion-api >/dev/null 2>&1 || true
  for i in $(seq 1 20); do
    sleep 1
    api_ok && return 0
  done
  return 1
}

# A unit left in auto-restart from an earlier attempt cannot be trusted to
# start cleanly, and its leftover owns the port. Clear it before building.
if ! incus exec "$CT" -- systemctl is-active --quiet orion-api; then
  log "orion-api is not active; clearing any leftover process first"
  restart_api || log "pre-flight restart did not come up; the deploy will try again"
fi

rc=0
# The restart is deliberately deferred: the container cannot stop its own API,
# and a restart attempted there rolls the deploy back on a 503 from the stale
# process. The wrapper restarts it below, where the signal is allowed.
incus exec "$CT" -- env ORION_DEFER_RESTART=1 "$DEPLOY" "$@" || rc=$?

if api_ok; then
  log "API is serving the deployed build"
  exit "$rc"
fi

log "API is not serving the build in /opt/orion/version.json from a current process; replacing it from the host"
if restart_api; then
  log "API now serves the deployed build"
  exit "$rc"
fi

log "API still does not serve the deployed build after a host-side restart"
incus exec "$CT" -- systemctl status orion-api --no-pager -l 2>&1 | sed -n '1,20p' >&2 || true
exit 4
