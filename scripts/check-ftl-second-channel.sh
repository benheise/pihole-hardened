#!/usr/bin/env bash
# Second channel for the one binary this image takes on trust. pihole-FTL is
# downloaded from pi-hole/FTL's GitHub release and checked against the .sha1
# published next to it, which proves the download arrived intact, not that the
# release asset is still the one upstream published. The official image on
# Docker Hub holds the copy upstream's own pipeline fetched when it built that
# image, kept in a different registry under a different account. When both
# images carry the same FTL version, the two binaries must be byte-identical;
# an asset replaced on GitHub since upstream's build would not be.
#
# The drift gate (scripts/check-upstream-drift.sh) catches an asset that
# changes after this pipeline first used it. This also catches one that was
# replaced before that. Neither can see a binary that was wrong before
# upstream built its own image from it. Identical on amd64, arm64 and arm/v7
# for FTL v6.9 (checked by hand 2026-12-15).
#
# usage: scripts/check-ftl-second-channel.sh <this image> <official image>
#   Both must be runnable on this machine (the release runs this on amd64 and
#   arm64; arm/v7 is not covered).
# exit: 0 identical, or versions differ (nothing to compare; says so)
#       1 same version, different binary
set -euo pipefail
OURS=${1:?usage: check-ftl-second-channel.sh <this image> <official image>}
THEIRS=${2:?official image}

ftl_version() { docker run --rm --entrypoint pihole-FTL "$1" --version 2>/dev/null | head -1 | tr -d '[:space:]'; }
ftl_sha256() { docker run --rm --entrypoint sha256sum "$1" /usr/bin/pihole-FTL | cut -d' ' -f1; }

v1=$(ftl_version "$OURS"); v2=$(ftl_version "$THEIRS")
[ -n "$v1" ] && [ -n "$v2" ] || { echo "::error::could not read the FTL version of '$OURS' ('$v1') or '$THEIRS' ('$v2')" >&2; exit 1; }
if [ "$v1" != "$v2" ]; then
  echo "--  FTL $v1 here, $v2 in $THEIRS: different versions, nothing to compare"
  echo "    (the pinned FTL is newer or older than the one upstream built into that image)"
  exit 0
fi
h1=$(ftl_sha256 "$OURS"); h2=$(ftl_sha256 "$THEIRS")
if [ "$h1" = "$h2" ]; then
  echo "ok  FTL $v1 is byte-identical to the one in $THEIRS (sha256:$h1)"
else
  echo "::error::FTL $v1 differs from the one in $THEIRS: sha256:$h1 here, sha256:$h2 there. The GitHub release asset or the official image was replaced; refusing to release until a person has looked." >&2
  exit 1
fi
