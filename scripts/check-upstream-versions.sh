#!/usr/bin/env bash
# Compare the versions pinned in upstream.env (and the cosign version pinned
# in deploy/install.sh) with the newest stable release tags upstream. Works without Renovate and without a GitHub token: it reads
# tags with "git ls-remote". The upstream-watch workflow runs it daily and
# keeps an issue open while something is newer, so a Pi-hole security release
# can't go unnoticed (red-team review 2026-12-06, finding H1).
#
# Output: one line per pin, "KEY current newest repo status".
# Exit: 0 all pins current, 1 at least one newer release exists, 2 error.
#
# usage: scripts/check-upstream-versions.sh [upstream.env]
set -euo pipefail
cd "$(dirname "$0")/.."
ENV_FILE=${1:-upstream.env}
vars=$(bash scripts/upstream-env.sh "$ENV_FILE") || exit 2
# shellcheck source=/dev/null
source <(printf '%s\n' "$vars")
# The installer has to work as a single file, so its cosign pin lives there
# shellcheck disable=SC2034  # read through ${!key} below
COSIGN_VERSION=$(sed -n 's/^COSIGN_VERSION=\(v[0-9][0-9.]*\)$/\1/p' deploy/install.sh)

# KEY  repository  tag pattern (stable releases only; release candidates excluded)
pins=(
  "PIHOLE_DOCKER_TAG pi-hole/docker-pi-hole ^[0-9]{4}\.[0-9]{2}\.[0-9]+$"
  "FTL_VERSION pi-hole/FTL ^v[0-9]+\.[0-9]+(\.[0-9]+)?$"
  "CORE_VERSION pi-hole/pi-hole ^v[0-9]+\.[0-9]+(\.[0-9]+)?$"
  "WEB_VERSION pi-hole/web ^v[0-9]+\.[0-9]+(\.[0-9]+)?$"
  "TRIVY_VERSION aquasecurity/trivy ^v[0-9]+\.[0-9]+\.[0-9]+$"
  "ORAS_VERSION oras-project/oras ^v[0-9]+\.[0-9]+\.[0-9]+$"
  "COSIGN_VERSION sigstore/cosign ^v[0-9]+\.[0-9]+\.[0-9]+$"
)

newer=0
for p in "${pins[@]}"; do
  read -r key repo pattern <<<"$p"
  current=${!key:-}
  [ -n "$current" ] || { echo "$key is not set in $ENV_FILE (COSIGN_VERSION: in deploy/install.sh)" >&2; exit 2; }
  tags=$(git ls-remote --tags --refs "https://github.com/$repo" 2>/dev/null | sed 's#.*refs/tags/##' | grep -E "$pattern" || true)
  [ -n "$tags" ] || { echo "no release tags found for $repo" >&2; exit 2; }
  latest=$(sort -V <<<"$tags" | tail -1)
  # Trivy and ORAS are pinned without the leading v
  cmp_current=$current
  case "$latest" in v*) case "$current" in v*) ;; *) cmp_current="v$current" ;; esac ;; esac
  if [ "$latest" = "$cmp_current" ]; then
    status=current
  elif [ "$(printf '%s\n%s\n' "$cmp_current" "$latest" | sort -V | tail -1)" = "$latest" ]; then
    status=NEWER; newer=1
  else
    status="pin is ahead of the newest tag"
  fi
  printf '%s %s %s %s %s\n' "$key" "$current" "$latest" "$repo" "$status"
done
exit "$newer"
