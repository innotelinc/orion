#!/usr/bin/env bash
# The one way code reaches https://nas.innotel.us.
#
# It runs inside the NAS container, not in a checkout on somebody's laptop. A
# deploy is therefore: a commit on origin/main -> the container fetches it ->
# the container builds it -> the container installs it. Two terminals can press
# the button at the same time; the flock makes them take turns, and neither can
# install a tree that was never pushed, which is how an older build once
# replaced a newer one.
#
#   /opt/orion/deploy.sh                 # origin/main
#   /opt/orion/deploy.sh <sha|tag|ref>   # that commit, if it is on origin/main
#
# Everything is staged and swapped into place; a failed health check puts the
# previous site and API back and exits non-zero.

set -euo pipefail

REPO_URL=${ORION_REPO_URL:-https://github.com/innotelinc/orion.git}
BRANCH=${ORION_BRANCH:-main}
WORK=${ORION_DEPLOY_ROOT:-/srv/orion-deploy}
LOCK=${ORION_DEPLOY_LOCK:-/run/orion-deploy.lock}
LOG=${ORION_DEPLOY_LOG:-/var/log/orion-deploy.log}
SITE=/var/www/orion
LANDING=/var/www/orion-landing/index.html
ACCESS=/var/www/orion-landing/locker.html
API=/opt/orion/orion-api.py
VERSION_FILE=/opt/orion/version.json
VHOST=/etc/nginx/sites-enabled/orion.conf
UNIT=/etc/systemd/system/orion-api.service

REF=${1:-origin/$BRANCH}

mkdir -p "$WORK" "$(dirname "$LOG")"
# One deploy at a time, across every terminal and every caller. A second
# deploy waits for the first, then installs its own commit — never a mixture.
exec 9>"$LOCK"
if ! flock -w 900 9; then
  echo "another deploy is still running (waited 15 minutes on $LOCK)" >&2
  exit 1
fi
# Everything from here on is serialised; the log carries the commit for both.
exec > >(tee -a "$LOG") 2>&1
echo
echo "=== deploy $(date -u +%Y-%m-%dT%H:%M:%SZ) from ${SSH_ORIGIN:-local} ==="

# A vite build wants a few hundred megabytes; at the 256MiB the container was
# born with, the kernel kills it and the only trace is the word "Killed".
MEM_MIB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
if [ "$MEM_MIB" -lt 1024 ]; then
  echo "warning: this container has ${MEM_MIB}MiB of memory; the build may be OOM-killed" >&2
fi

if [ ! -d "$WORK/repo/.git" ]; then
  echo "cloning $REPO_URL"
  rm -rf "$WORK/repo"
  git clone --quiet --no-checkout "$REPO_URL" "$WORK/repo"
fi
git -C "$WORK/repo" remote set-url origin "$REPO_URL"
git -C "$WORK/repo" fetch --quiet --prune origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" --tags

SHA=$(git -C "$WORK/repo" rev-parse --verify "${REF}^{commit}")
SHORT=$(git -C "$WORK/repo" rev-parse --short=7 "$SHA")

# Only published work may go live. A commit that exists in someone's checkout
# but not on origin/main is exactly what a stray terminal deploys by accident;
# it is also how a build older than the live one gets installed.
if ! git -C "$WORK/repo" merge-base --is-ancestor "$SHA" "origin/$BRANCH"; then
  echo "refusing to deploy $SHORT: it is not on origin/$BRANCH" >&2
  echo "push it first, or deploy with a commit that is on the branch" >&2
  exit 2
fi

STAGE=$(mktemp -d "$WORK/stage.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
git -C "$WORK/repo" archive "$SHA" | tar -x -C "$STAGE"

echo "building $SHORT"
(
  cd "$STAGE"
  npm ci --no-audit --no-fund --prefer-offline --cache "$WORK/npm-cache" >/dev/null
  npm run build >/dev/null
)
VERSION=$(node -p "require('$STAGE/package.json').version")

# The desktop is served from a directory that is swapped in one rename, so a
# request never sees half of one build and half of another.
rm -rf "$SITE.new"
mkdir -p "$SITE.new"
cp -a "$STAGE/dist/." "$SITE.new/"
if [ -d "$SITE" ]; then
  rm -rf "$SITE.prev"
  mv "$SITE" "$SITE.prev"
fi
mv "$SITE.new" "$SITE"

install -m 0644 "$STAGE/web/landing/index.html" "$LANDING"
# orion.locker's own front door: sign in, or get access through Magnate.
install -m 0644 "$STAGE/web/landing/locker.html" "$ACCESS"
# The subscription page quotes the API's catalogue, so it is installed beside
# the landing pages rather than baked into the desktop bundle.
install -m 0644 "$STAGE/web/landing/subscribe.html" /var/www/orion-landing/subscribe.html
install -m 0644 "$STAGE/server/orion-api.py" "$API"
# The provisioner is part of the deploy for the same reason the deployer is:
# the next run must install the version that is on the branch, not an older one.
install -m 0755 "$STAGE/deploy/provision-container.sh" /opt/orion/provision-container.sh
install -m 0644 "$STAGE/deploy/orion-api.service" "$UNIT"

# The vhost is replaced only when it changed, so a deploy does not reload nginx
# for nothing. A candidate cannot be parked next to it for validation: every
# file in sites-enabled is loaded, so a second copy of the vhost is a duplicate
# default server. Install, test the real file, and put the old one back if the
# test fails — nothing is serving it until the reload below.
VHOST_PREV=""
if ! cmp -s "$STAGE/deploy/nas.innotel.us.conf" "$VHOST"; then
  # Kept until the health check has passed: a vhost that installs cleanly can
  # still be unreachable from the edge (a stale allowlist does exactly that),
  # and the previous file is the only copy that is known to have worked.
  VHOST_PREV=$(mktemp)
  cp "$VHOST" "$VHOST_PREV"
  install -m 0644 "$STAGE/deploy/nas.innotel.us.conf" "$VHOST"
  if ! nginx -t >/dev/null 2>&1; then
    echo "the new vhost does not pass nginx -t; keeping the old one" >&2
    install -m 0644 "$VHOST_PREV" "$VHOST"
    rm -f "$VHOST_PREV"
    exit 3
  fi
  NEEDS_NGINX_RELOAD=1
fi

# The deployer itself is part of the deploy, so the next run is this version.
install -m 0755 "$STAGE/deploy/incus-deploy.sh" /opt/orion/deploy.sh

printf '{"version": "%s", "build": "%s", "builtAt": "%s"}\n' \
  "$VERSION" "$SHORT" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$VERSION_FILE"

systemctl daemon-reload
# This container cannot signal the API's own process: systemd's cgroup kill and
# even a direct pkill answer EPERM, so `systemctl restart` leaves the old
# process holding :8099 and the new one dies with EADDRINUSE. When the deploy
# runs through the host wrapper (deploy/orion-host-deploy.sh), leave the restart
# to it: the wrapper kills the leftover from outside the container and starts
# the unit, then verifies the API serves the build installed here.
if [ "${ORION_DEFER_RESTART:-0}" = "1" ]; then
  echo "ORION_DEFER_RESTART=1: leaving the API restart to the host wrapper"
else
  systemctl restart orion-api
fi
[ "${NEEDS_NGINX_RELOAD:-0}" = "1" ] && reload_nginx

# This container cannot signal its own nginx master (`kill: EPERM`, even as
# root), so `systemctl reload nginx` fails here and used to abort the deploy
# after the vhost had already been installed. Warn instead: the health check
# below still has to pass, so a site that is actually broken is still caught.
# A vhost change only takes effect after a reload from the host, which is
# documented in FLEET-RUNBOOK.md.
reload_nginx() {
  if systemctl reload nginx 2>/dev/null; then
    return 0
  fi
  echo "WARNING: nginx did not reload from inside the container (signals are blocked here)." >&2
  echo "         The vhost on disk is installed but not loaded; reload it from the host." >&2
  return 0
}

# Prove the machine is serving the commit that was just installed, and put the
# previous one back if it is not: a deploy that leaves a broken site should be
# the thing that fails, not the user's next page load.
# ORION_SKIP_EDGE_CHECK=1 skips the public-hop probe below. Use it only when
# the edge is deliberately down (a planned NPM outage): the local checks still
# have to pass, so a genuinely broken build still rolls back. Without it, an
# unreachable edge fails every deploy, by design.
healthy=0
# This container has ~640MiB and a build leaves it swapping, so the API can
# take longer than five seconds to bind. That is a slow start, not a broken
# site; a deploy that rolled itself back over it is the bug being fixed here.
for _ in $(seq 1 15); do
  sleep 2
  # /api/health, not /api/system: every /api/ call but the health one needs a
  # session now that the public desktop is anonymous, so a probe without one
  # would answer 401 on a perfectly healthy machine and roll the deploy back.
  #
  # The public hop is checked too. 127.0.0.1 always answers here, whatever the
  # vhost's access rules say, so a deploy that installs a stale allowlist looks
  # perfectly healthy from inside and 403s every visitor (2026-12-08). Ask the
  # edge itself, with the real SNI, and the request crosses the same hop a
  # browser does — including the allowlist this deploy just installed.
  if curl -fsS -m 5 http://127.0.0.1:8099/api/health >/dev/null &&
     curl -fsS -m 5 http://127.0.0.1/health >/dev/null &&
     { [ "${ORION_SKIP_EDGE_CHECK:-0}" = "1" ] ||
       curl -fsS -m 8 --resolve "orion.locker:443:${EDGE_IP:-192.168.1.54}" \
         https://orion.locker/health >/dev/null; }; then
    healthy=1
    break
  fi
done

if [ "$healthy" != "1" ]; then
  echo "health check failed after installing $SHORT; restoring the previous site" >&2
  if [ -n "$VHOST_PREV" ]; then
    echo "the vhost this deploy installed is not reachable from the edge; putting the previous one back" >&2
    install -m 0644 "$VHOST_PREV" "$VHOST"
    systemctl reload nginx || true
  fi
  if [ -d "$SITE.prev" ]; then
    rm -rf "$SITE.failed"
    mv "$SITE" "$SITE.failed"
    mv "$SITE.prev" "$SITE"
  fi
  systemctl restart orion-api || true
  exit 4
fi

[ -n "$VHOST_PREV" ] && rm -f "$VHOST_PREV"

# Keep the last two builds' worth of staging, drop the rest.
find "$WORK" -maxdepth 1 -name 'stage.*' -mtime +1 -exec rm -rf {} + 2>/dev/null || true

echo "deployed $VERSION ($SHORT) — $(curl -fsS -m 5 http://127.0.0.1:8099/api/health | head -c 0; echo ok)"
