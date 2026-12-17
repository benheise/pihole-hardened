#!/usr/bin/env bash
# The daily watch (.github/workflows/upstream-watch.yml). Three jobs, each
# keeping one issue open while its condition holds and closing it afterwards
# (the third only acts):
#
#   1. Pins: Pi-hole, Trivy, ORAS or the installer's cosign has a release
#      newer than the pin (scripts/check-upstream-versions.sh).
#   2. Release age: the newest release is older than MAX_RELEASE_AGE_DAYS.
#      The weekly release reports its own failures, but not a run that never
#      started (a "startup failure" skipped the release of 2026-12-07 without
#      a word) or a schedule GitHub switched off.
#   3. Schedules: GitHub disables scheduled workflows in a public repository
#      after 60 days without repository activity. Re-enabling them through
#      the API counts as activity, so this does that on every run.
#   4. The by-tag image: deploy/docker-compose.dockerhub.yml tells people to
#      pull a name by tag, without verification. That name must serve the
#      newest release's signed digest. (Until 2026-12-15 it named a Docker
#      Hub copy that no release had published.)
#
# This file exists so the logic can be run and tested outside GitHub (the
# first version lived in the workflow file, was never run, and failed every
# day: GitHub starts steps with "bash -e", which ended the step at the first
# "something is newer" result).
#
# env:   GH_TOKEN, GH_REPO (owner/repo); RUN_URL for the issue text
#        MAX_RELEASE_AGE_DAYS  default 9 (weekly schedule plus two days)
#        KEEP_ENABLED          workflow files to keep enabled, default
#                              "release.yml upstream-watch.yml scorecard.yml"
# needs: gh, jq, git, docker buildx
# exit:  0 when every check could be made (whatever it found), 1 otherwise
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
: "${GH_REPO:?set GH_REPO=owner/repo}"
RUN_URL=${RUN_URL:-a local run}
MAX_AGE=${MAX_RELEASE_AGE_DAYS:-9}
KEEP_ENABLED=${KEEP_ENABLED:-release.yml upstream-watch.yml scorecard.yml}
errors=0
problem() { echo "::error::$*" >&2; errors=$((errors + 1)); }

open_issue() { # <exact title> -> number of the open issue with that title, or nothing
  gh issue list --state open --limit 100 --json number,title |
    jq -r --arg t "$1" '[.[] | select(.title == $t)][0].number // empty'
}

# sync_issue <title> <wanted: yes|no> <body> <closing comment>
# The lines of the body that start with "|" are its facts: the issue is edited,
# and a comment added, only when those change.
sync_issue() {
  local title=$1 wanted=$2 body=$3 closing=$4 n cur
  n=$(open_issue "$title") || { problem "could not list issues"; return; }
  if [ "$wanted" = no ]; then
    [ -z "$n" ] || gh issue close "$n" --comment "$closing ($RUN_URL)" || problem "could not close issue #$n"
    return
  fi
  if [ -z "$n" ]; then
    gh issue create --title "$title" --body "$body" || problem "could not open the issue '$title'"
    return
  fi
  cur=$(gh issue view "$n" --json body --jq .body) || { problem "could not read issue #$n"; return; }
  if [ "$(grep '^|' <<<"$cur" || true)" != "$(grep '^|' <<<"$body" || true)" ]; then
    gh issue edit "$n" --body "$body" && gh issue comment "$n" --body "This changed: $RUN_URL" ||
      problem "could not update issue #$n"
  fi
}

# ---- 1. pins ----
echo "== pins"
out=$(bash scripts/check-upstream-versions.sh) && rc=0 || rc=$?
echo "$out"
if [ "$rc" -gt 1 ]; then
  problem "scripts/check-upstream-versions.sh failed (exit $rc)"
else
  table=$(awk 'BEGIN { print "| Pin | Pinned | Newest | Repository |"; print "|---|---|---|---|" }
               $5 == "NEWER" { printf "| `%s` | %s | %s | [%s](https://github.com/%s/releases) |\n", $1, $2, $3, $4, $4 }' <<<"$out")
  body="Newer upstream releases than the pins in \`upstream.env\` (and \`deploy/install.sh\` for cosign):

$table

Pi-hole bumps are reviewed, not merged automatically: read the release notes (security fixes first), then merge Renovate's pull request or change \`upstream.env\` in one. Trivy, ORAS and cosign bumps also need their download hashes updated (see the comments next to each pin).

Checked by $RUN_URL"
  wanted=no; [ "$rc" -eq 1 ] && wanted=yes
  sync_issue "Upstream update available" "$wanted" "$body" "All pins match the newest upstream releases again"
fi

# ---- 2. age of the newest release ----
echo "== release age"
latest=$(gh api "repos/$GH_REPO/releases/latest" --jq '[.tag_name, .published_at] | @tsv' 2>/dev/null) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] || [ -z "$latest" ]; then
  # no release at all is normal for a new copy of the pipeline; anything else is an error
  count=$(gh api "repos/$GH_REPO/releases?per_page=1" --jq length 2>/dev/null) || count=error
  if [ "$count" = 0 ]; then echo "no release yet"; else problem "could not read the newest release of $GH_REPO"; fi
else
  tag=$(cut -f1 <<<"$latest"); when=$(cut -f2 <<<"$latest")
  if pub=$(date -u -d "$when" +%s 2>/dev/null); then
    age=$(( ($(date -u +%s) - pub) / 86400 ))
    echo "$tag was published $when ($age days ago; limit $MAX_AGE)"
    body="The release workflow runs every Monday, and the newest release is older than $MAX_AGE days:

| Newest release | Published |
|---|---|
| $tag | $when |

The Pis keep running that image, without the Alpine fixes published since. Likely causes, in the order to check them:

1. **Actions → release**: the last scheduled run did not start (\"startup failure\") or failed. Start one with **Run workflow**.
2. **Actions** shows a banner that scheduled workflows were disabled (GitHub does this after 60 days without repository activity). Enable them again.
3. A \"Release pipeline failing\" issue is open: a gate is refusing to publish.

Checked by $RUN_URL"
    wanted=no; [ "$age" -gt "$MAX_AGE" ] && wanted=yes
    sync_issue "No release for more than $MAX_AGE days" "$wanted" "$body" "A release was published again: $tag"
  else
    problem "the newest release has no usable date: '$when'"
  fi
fi

# ---- 3. keep the scheduled workflows enabled ----
echo "== schedules"
for wf in $KEEP_ENABLED; do
  if gh api -X PUT "repos/$GH_REPO/actions/workflows/$wf/enable" >/dev/null 2>&1; then
    echo "enabled: $wf"
  else
    # needs "actions: write"; a copy of this pipeline without that workflow file is fine
    echo "::warning::could not re-enable $wf (missing, or the token lacks actions: write)"
  fi
done

# ---- 4. the image name the by-tag compose file pulls ----
echo "== by-tag image"
img=$(sed -n 's/^[[:space:]]*image: \${PIHOLE_IMAGE:-\([^}]*\)}[[:space:]]*$/\1/p' deploy/docker-compose.dockerhub.yml)
want=$(gh api "repos/$GH_REPO/releases/latest" --jq '.assets[] | select(.name == "image-digests.json") | .browser_download_url' 2>/dev/null |
  xargs -r curl -fsSL --retry 3 2>/dev/null | jq -r '.index_digest // empty' 2>/dev/null) || want=""
if [ -z "$img" ]; then
  problem "could not read the default image from deploy/docker-compose.dockerhub.yml"
elif [ -z "$want" ]; then
  echo "no release digest to compare with (no release yet, or it could not be read)"
else
  got=$(docker buildx imagetools inspect "$img" --format '{{json .Manifest}}' 2>/dev/null | jq -r '.digest // empty' 2>/dev/null) || got=""
  echo "$img -> ${got:-nothing}; newest release: $want"
  body="\`deploy/docker-compose.dockerhub.yml\` and the README tell people to pull this name by tag, with no signature check:

| Name | Serves | Newest release |
|---|---|---|
| \`$img\` | ${got:-nothing (not found)} | $want |

If the name serves nothing, anyone who registers it can publish under it; if it serves something else, people following the README are not getting this project's image. Publish the release there (docs/SETUP.md, step 7) or change the default in the compose file to a name this pipeline publishes.

Checked by $RUN_URL"
  wanted=no; [ "$got" = "$want" ] || wanted=yes
  sync_issue "The by-tag image name does not serve the newest release" "$wanted" "$body" "The name serves the newest release again"
fi

[ "$errors" -eq 0 ] || { echo "$errors check(s) could not be completed" >&2; exit 1; }
echo "done"
