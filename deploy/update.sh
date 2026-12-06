#!/usr/bin/env bash
# Verify the latest release and move the running Pi-hole to it. Run by
# deploy/pihole-update.timer; also safe to run by hand. Needs docker compose,
# cosign 3.x, curl, jq, and verify-release.sh next to this script.
#
# Before switching it checks that the running Pi-hole resolves external names
# (so a network or upstream outage is not blamed on a release) and saves a
# Teleporter backup. After switching, the new container must be healthy AND
# resolve external names AND answer its API within a few minutes, or the
# previous release is restored and the new one is never tried again on this
# machine. A release is installed only once it is MIN_RELEASE_AGE_HOURS old,
# which leaves time to notice an unexpected or bad release before it lands
# (see the README, "Two Pi-holes").
#
# Settings, from the environment or from .env (the environment wins):
#   REPO / PIHOLE_REPO      owner/repo of the releases (install.sh writes it)
#   MIN_RELEASE_AGE_HOURS   default 48; 0 installs at once (an urgent fix)
#   CHECK_NAMES             external names that must resolve after an update
#                           (default "github.com cloudflare.com quad9.net";
#                           one answering is enough)
#   NOTIFY_URL              ntfy-style URL: a successful update and every
#                           failure (via pihole-update-notify.service) are
#                           POSTed there as plain text
#   HEALTHCHECK_URL         dead-man's switch such as healthchecks.io: pinged
#                           after every successful run, "<url>/fail" after a
#                           failed one, and it alerts when the pings stop
#   IMAGE_REPO              pull the Docker Hub copy instead of GHCR (same
#                           digest and signatures; verify-release.sh checks
#                           that the signed release names that copy)
#   ALLOW_DOWNGRADE=1       move to an older release on purpose. Without it a
#                           "latest" older than what runs is refused: every
#                           release is signed, so a re-published old release
#                           would otherwise verify fine.
#   PIHOLE_DIR              default /opt/pihole
# State it keeps in .env: PIHOLE_IMAGE, PIHOLE_VERSION, SKIP_DIGEST.
#
# usage: update.sh                   check, and update when a release is due
#        update.sh --notify-failure  send the last log lines of the update
#                                    service to NOTIFY_URL (OnFailure= hook)
set -euo pipefail
DIR=${PIHOLE_DIR:-/opt/pihole}
cd "$DIR"
# Registry login made by install.sh for a private package (root-only folder)
if [ -d "$DIR/.docker" ]; then export DOCKER_CONFIG="$DIR/.docker"; fi

envval() { sed -n "s/^$1=//p" .env 2>/dev/null | tail -1; }
set_kv() { # KEY value
  if grep -q "^$1=" .env 2>/dev/null; then sed -i "s|^$1=.*|$1=$2|" .env
  else echo "$1=$2" >>.env; fi
}
REPO=${REPO:-$(envval PIHOLE_REPO)}
MIN_AGE=${MIN_RELEASE_AGE_HOURS:-$(envval MIN_RELEASE_AGE_HOURS)}; MIN_AGE=${MIN_AGE:-48}
CHECK_NAMES=${CHECK_NAMES:-$(envval CHECK_NAMES)}; CHECK_NAMES=${CHECK_NAMES:-github.com cloudflare.com quad9.net}
NOTIFY_URL=${NOTIFY_URL:-$(envval NOTIFY_URL)}
HEALTHCHECK_URL=${HEALTHCHECK_URL:-$(envval HEALTHCHECK_URL)}
[[ "$MIN_AGE" =~ ^[0-9]+$ ]] || { echo "MIN_RELEASE_AGE_HOURS must be a whole number of hours" >&2; exit 1; }
[[ "$CHECK_NAMES" =~ ^[A-Za-z0-9.\ -]+$ ]] || { echo "CHECK_NAMES may contain only host names" >&2; exit 1; }
for u in "$NOTIFY_URL" "$HEALTHCHECK_URL"; do
  [ -z "$u" ] || [[ "$u" =~ ^https?://[^[:space:]]+$ ]] || { echo "NOTIFY_URL and HEALTHCHECK_URL must be http(s) URLs" >&2; exit 1; }
done

notify() { # text
  [ -n "$NOTIFY_URL" ] || return 0
  curl -fsS -m 20 -H "Title: pihole-update on $(hostname)" --data-binary "$1" "$NOTIFY_URL" >/dev/null 2>&1 ||
    echo "could not send the notification to NOTIFY_URL" >&2
}
ping_hc() { # [/fail]
  [ -n "$HEALTHCHECK_URL" ] || return 0
  curl -fsS -m 20 --retry 2 -o /dev/null "${HEALTHCHECK_URL%/}${1:-}" 2>/dev/null || true
}

if [ "${1:-}" = --notify-failure ]; then
  log=$(journalctl -u pihole-update.service -n 15 --no-pager -o cat 2>/dev/null || echo "(no journal access)")
  notify "The Pi-hole update on $(hostname) failed. Last lines of its log (journalctl -u pihole-update):

$log"
  exit 0
fi

if [ -z "$REPO" ]; then
  echo "REPO is not set. Run: sudo REPO=owner/repo $0   (or run deploy/install.sh once)" >&2
  exit 1
fi
# shellcheck disable=SC2329  # called by the EXIT trap
on_exit() { local rc=$?; [ "$rc" -eq 0 ] || ping_hc /fail; }
trap on_exit EXIT

health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' pihole 2>/dev/null || echo missing; }
wait_healthy() { # prints the final state
  local s=starting
  for _ in $(seq 60); do
    s=$(health)
    case "$s" in healthy | unhealthy | missing) break ;; esac
    sleep 5
  done
  echo "$s"
}
# The image's own health check only resolves pi.hole, a record FTL answers
# itself: it stays healthy when nothing external resolves. This checks what
# the network relies on: external names, through the container's resolver,
# and the API the web interface uses.
service_ok() {
  local dport wport num scheme n a
  dport=$(docker exec pihole pihole-FTL --config dns.port 2>/dev/null) || return 1
  [[ "$dport" =~ ^[0-9]+$ ]] || dport=53
  local resolved=0
  for n in $CHECK_NAMES; do
    a=$(docker exec pihole dig +short +time=3 +tries=2 -p "$dport" @127.0.0.1 "$n" A 2>/dev/null || true)
    if grep -Eq '^[0-9]+(\.[0-9]+){3}$' <<<"$a" && ! grep -qx '0\.0\.0\.0' <<<"$a"; then resolved=1; break; fi
  done
  [ "$resolved" = 1 ] || { echo "   none of $CHECK_NAMES resolves through the container" >&2; return 1; }
  wport=$(docker exec pihole pihole-FTL --config webserver.port 2>/dev/null | cut -d, -f1 || true)
  num=$(sed -E 's/^.*:([0-9]+)[a-z]*$/\1/; s/^([0-9]+)[a-z]*$/\1/' <<<"$wport")
  [[ "$num" =~ ^[0-9]+$ ]] || num=80
  case "$wport" in *[0-9]*s*) scheme=https ;; *) scheme=http ;; esac
  [ "$(docker exec pihole curl -sk -o /dev/null -m 5 -w '%{http_code}' "$scheme://127.0.0.1:$num/api/info/login" 2>/dev/null)" = 200 ] ||
    { echo "   the API does not answer on $scheme://127.0.0.1:$num" >&2; return 1; }
}
service_ok_within() { # seconds
  local end=$((SECONDS + $1))
  while [ "$SECONDS" -lt "$end" ]; do service_ok 2>/dev/null && return 0; sleep 5; done
  service_ok   # once more, printing why it fails
}
backup() { # Teleporter archive of the running Pi-hole, kept in backups/ (root only)
  install -d -m 0700 backups
  local f
  f="backups/teleporter-${1:-unknown}-$(date -u +%Y%m%dT%H%M%SZ).zip"
  # Created by root in a private temporary folder inside the container and
  # streamed out, so nothing is written through a path the pihole user owns.
  if docker exec pihole sh -c 'd=$(mktemp -d) && cd "$d" && pihole-FTL --teleporter >/dev/null 2>&1; set -- "$d"/*.zip; [ -f "$1" ] && cat "$1"; rc=$?; rm -rf "$d"; exit $rc' >"$f.part" &&
     [ -s "$f.part" ]; then
    mv "$f.part" "$f"; chmod 600 "$f"
    # keep the newest five
    find backups -maxdepth 1 -name 'teleporter-*.zip' -printf '%T@ %p\n' | sort -rn | tail -n +6 | cut -d' ' -f2- | xargs -r rm -f
    echo "$f"
  else
    rm -f "$f.part"; return 1
  fi
}

out=$("$DIR/verify-release.sh" "$REPO" latest)
new=$(tail -1 <<<"$out")
new_ver=$(sed -n 's/^version //p' <<<"$out")
built=$(sed -n 's/^built //p' <<<"$out")
cur=$(envval PIHOLE_IMAGE)
cur_ver=$(envval PIHOLE_VERSION)
if [ "$new" = "$cur" ]; then echo "up to date: $cur_ver $cur"; ping_hc; exit 0; fi

if [ "$new" = "$(envval SKIP_DIGEST)" ]; then
  echo "not installing $new_ver: it failed the checks after an update on this machine before."
  echo "Staying on ${cur_ver:-the current release}. Remove SKIP_DIGEST from $DIR/.env to try it again."
  ping_hc; exit 0
fi

# Versions look like 2026.10.1-h42: upstream tag, then this pipeline's run number
if [ -n "$cur_ver" ] && [ "${ALLOW_DOWNGRADE:-0}" != 1 ] &&
   [ "$(printf '%s\n%s\n' "$cur_ver" "$new_ver" | sort -V | tail -1)" != "$new_ver" ]; then
  echo "refusing to downgrade from $cur_ver to $new_ver (set ALLOW_DOWNGRADE=1 to override)" >&2
  exit 1
fi

if [ "$MIN_AGE" -gt 0 ]; then
  built_s=$(date -d "$built" +%s 2>/dev/null) || {
    echo "verify-release.sh did not report when $new_ver was built; install the verify-release.sh from the same release as this script" >&2
    exit 1
  }
  age_h=$(( ($(date +%s) - built_s) / 3600 ))
  if [ "$age_h" -lt "$MIN_AGE" ]; then
    echo "$new_ver is ${age_h} h old; it will be installed once it is ${MIN_AGE} h old (MIN_RELEASE_AGE_HOURS)."
    ping_hc; exit 0
  fi
fi

# A Pi-hole that can't resolve anything now would fail the checks after any
# update, and the release would be blamed for a network or upstream problem.
if [ -n "$cur" ] && [ "$(health)" = healthy ] && ! service_ok; then
  echo "the running Pi-hole cannot resolve external names or answer its API either;" >&2
  echo "that is a network or upstream DNS problem, not a release problem. Not updating." >&2
  exit 1
fi
bk=""
if [ -n "$cur" ] && [ "$(health)" != missing ]; then
  bk=$(backup "${cur_ver:-unknown}") && echo "settings saved to $DIR/$bk" ||
    echo "warning: could not save a Teleporter backup; updating anyway" >&2
fi

echo "updating: ${cur_ver:-<none>} -> $new_ver ($new)"
# Pull before touching the running container, so a pull failure changes nothing
docker pull -q "$new" >/dev/null
set_kv PIHOLE_IMAGE "$new"; set_kv PIHOLE_VERSION "$new_ver"
docker compose up -d pihole

status=$(wait_healthy)
reason=""
if [ "$status" != healthy ]; then
  reason="the container is $status"
elif ! service_ok_within 120; then
  reason="it is healthy but does not resolve external names or answer its API"
fi
if [ -z "$reason" ]; then
  echo "healthy on $new_ver; external names resolve and the API answers"
  docker image prune -f >/dev/null
  notify "Pi-hole on $(hostname) updated: ${cur_ver:-<none>} -> $new_ver"
  ping_hc; exit 0
fi

echo "$new_ver failed after the update: $reason" >&2
set_kv SKIP_DIGEST "$new"
if [ -n "$cur" ]; then
  echo "rolling back to $cur_ver; $new_ver will not be tried again on this machine" >&2
  set_kv PIHOLE_IMAGE "$cur"; set_kv PIHOLE_VERSION "$cur_ver"
  docker compose up -d pihole
  echo "previous release after the rollback: $(wait_healthy)" >&2
  [ -z "$bk" ] || echo "settings from before the update: $DIR/$bk (Settings > Teleporter > Import, if needed)" >&2
fi
exit 1
