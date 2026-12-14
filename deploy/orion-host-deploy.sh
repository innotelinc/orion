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
# The container's checkout, and the host-side files that are not part of the
# site the deploy installs: the orphan guard and its units, plus this wrapper.
REPO_DIR=${ORION_REPO_DIR:-/srv/orion-deploy/repo}
HOST_FILES="
  deploy/nas-orphan-guard.sh:/usr/local/sbin/nas-orphan-guard.sh:0755
  deploy/nas-orphan-guard.service:/etc/systemd/system/nas-orphan-guard.service:0644
  deploy/nas-orphan-guard.timer:/etc/systemd/system/nas-orphan-guard.timer:0644
  deploy/nas-restart-drill.sh:/usr/local/sbin/nas-restart-drill.sh:0755
  deploy/nas-restart-drill.service:/etc/systemd/system/nas-restart-drill.service:0644
  deploy/nas-restart-drill.timer:/etc/systemd/system/nas-restart-drill.timer:0644
  deploy/orion-host-deploy.sh:/usr/local/sbin/orion-deploy:0755
"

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

# The orphan guard runs on the host, outside the tree a deploy installs, so it
# was copied there by hand once and could keep an old version for ever while the
# repository moved on. Install it — and this wrapper — from the commit that just
# went live, so the next run is the version on the branch.
#
# Each file is written next to its destination and renamed into place: a running
# bash script is read as it executes, and rewriting it in place would have it
# read a mixture of the old and the new file. A rename leaves the running
# process on the old inode.
install_host_files() {
  local ref spec name dest mode tmp changed=0
  ref=$(incus exec "$CT" -- cat /opt/orion/version.json 2>/dev/null |
    sed -n 's/.*"build": *"\([^"]*\)".*/\1/p' | tr -d '[:space:]')
  ref=${ref:-origin/main}
  for spec in $HOST_FILES; do
    name=${spec%%:*}
    dest=$(printf '%s' "${spec#*:}" | sed 's/:[0-9]*$//')
    mode=${spec##*:}
    tmp=$(mktemp) || return 1
    if ! incus exec "$CT" -- git -C "$REPO_DIR" show "$ref:$name" >"$tmp" 2>/dev/null ||
       [ ! -s "$tmp" ]; then
      rm -f "$tmp"
      log "no $name at $ref; leaving $dest alone"
      continue
    fi
    case "$name" in
      *.sh)
        if ! bash -n "$tmp" 2>/dev/null; then
          rm -f "$tmp"
          log "$name at $ref does not parse; not installing it"
          continue
        fi ;;
    esac
    if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
      rm -f "$tmp"
      continue
    fi
    if install -m "$mode" "$tmp" "$dest.new.$$" 2>/dev/null && mv -f "$dest.new.$$" "$dest"; then
      changed=1
      log "installed $dest from $ref"
    else
      log "could not install $dest"
    fi
    rm -f "$tmp" "$dest.new.$$"
  done
  [ "$changed" = 1 ] && { systemctl daemon-reload || log "systemctl daemon-reload failed"; }
  # A host that predates the guard has no timer to rely on; enabling an already
  # enabled timer is a no-op, and --now starts it if it was never started.
  systemctl enable --now nas-orphan-guard.timer >/dev/null 2>&1 ||
    log "could not enable nas-orphan-guard.timer"
  systemctl enable --now nas-restart-drill.timer >/dev/null 2>&1 ||
    log "could not enable nas-restart-drill.timer"
  return 0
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
# Runs whatever the deploy's own outcome: the guard is independent of the site,
# and a deploy that failed still should not leave an old guard behind.
install_host_files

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
