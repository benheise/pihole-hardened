#!/usr/bin/env bash
# Install pihole-hardened on this machine in one run.
#
#   sudo bash -c "$(curl -fsSL https://github.com/benheise/pihole-hardened/releases/latest/download/install.sh)"
#   sudo bash deploy/install.sh                         # from a clone of the repository
#   sudo bash install.sh --repo benheise/pihole-hardened   # this file alone, another repository
#
# The first form runs the installer of the latest release, which is listed in
# that release's signed SHA256SUMS. To check it before running it, see the
# README ("Deploy on a Raspberry Pi") or the release's VERIFY.md.
#
# What it does, asking before every change outside its own folder:
#   1. checks the platform, the machine's own DNS and port 53
#   2. installs what is missing: curl, jq, openssl, iproute2, Docker with the compose
#      plugin, and cosign (the version pinned below, checked against the
#      hashes in this file)
#   3. puts the compose file, update.sh and verify-release.sh in /opt/pihole,
#      taking them from the clone this script sits in or, when run alone, from
#      the latest release, after checking the release's signed checksum list
#      and each file against it
#   4. creates the admin password file and a small override file with this
#      machine's time zone
#   5. verifies the signed release, pulls the image and starts Pi-hole
#      (update.sh does this, and rolls back if the container is not healthy)
#   6. installs the daily update timer and, when asked, failure notifications
# A Pi-hole container that already runs here (for example a Portainer stack)
# is replaced, and its data folder and password are taken over.
#
# Safe to run again: it keeps the existing password, data, override file and
# the settings below unless given again.
#
# options:
#   --repo OWNER/REPO   GitHub repository that publishes the releases
#   --dir PATH          install folder (default /opt/pihole)
#   --yes               no questions: take the default answer to each
#   --no-timer          do not install the daily update timer
#   --listen ADDR       publish DNS (port 53) on this IPv4 address only, for
#                       example the Pi's LAN address; "all" publishes it on
#                       every interface, IPv6 included. Asked when not given.
#   --soak-hours N      install a release only once it is N hours old
#                       (default 48). With two Pi-holes, give one a shorter
#                       soak than the other, so it is the canary.
#   --update-time HH:MM when the nightly update check runs (default 04:30)
#   --notify URL        ntfy-style URL that gets a message after each update
#                       and each failed update (for example https://ntfy.sh/<topic>)
#   --healthcheck URL   dead-man's switch pinged after each run (healthchecks.io)
set -euo pipefail

DEFAULT_REPO="benheise/pihole-hardened"
# cosign verifies everything else, so it is not taken from "latest" with the
# checksum file that sits next to it: this version's hashes were checked
# against Sigstore's own signatures on the three binaries (2026-12-15).
# upstream-watch.yml opens an issue when a newer cosign exists; to move the
# pin, verify the new binaries the same way and update the version and the
# three hashes:
#   cosign verify-blob --bundle cosign-linux-arm64.sigstore.json \
#     --certificate-identity keyless@projectsigstore.iam.gserviceaccount.com \
#     --certificate-oidc-issuer https://accounts.google.com cosign-linux-arm64
COSIGN_VERSION=v3.1.6
cosign_sha256() { # <arch as in the release file names>
  case "$1" in
    amd64) echo 318a99ade4156a0c4113aa983b46c0a0830fa7896a096c63121ee47b610a94c6 ;;
    arm64) echo bbb2ebc765f483cf9fac42da8763dddc2b55b350ee12ea0c44a520a6d6d52334 ;;
    arm) echo f64110015b4dc491a116f7887c12f0c09f8f91e64b9ec0820e3b423549dc64c4 ;;
  esac
}
REPO=${REPO:-}
DIR=/opt/pihole
YES=0
TIMER=1
LISTEN="" SOAK="" UPDATE_TIME="" NOTIFY="" HCURL=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO=${2:?--repo needs a value}; shift 2 ;;
    --dir) DIR=${2:?--dir needs a value}; shift 2 ;;
    --yes | -y) YES=1; shift ;;
    --no-timer) TIMER=0; shift ;;
    --listen) LISTEN=${2:?--listen needs an address or "all"}; shift 2 ;;
    --soak-hours) SOAK=${2:?--soak-hours needs a number}; shift 2 ;;
    --update-time) UPDATE_TIME=${2:?--update-time needs HH:MM}; shift 2 ;;
    --notify) NOTIFY=${2:?--notify needs a URL}; shift 2 ;;
    --healthcheck) HCURL=${2:?--healthcheck needs a URL}; shift 2 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done

# Never stop without saying why
trap 'printf "\nSTOPPED: unexpected error at line %s of install.sh (command: %s)\n" "$LINENO" "$BASH_COMMAND" >&2' ERR
n=0
step() { n=$((n + 1)); printf '\n[%d] %s\n' "$n" "$*"; }
ok() { printf '    ok   %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '    !    %s\n' "$*" >&2; }
die() { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# ask "question" [y|n]  -> true for yes. --yes takes the default.
ask() {
  local def=${2:-y} hint a
  [ "$def" = y ] && hint="[Y/n]" || hint="[y/N]"
  if [ "$YES" = 1 ]; then
    printf '    ?    %s %s -> %s (--yes)\n' "$1" "$hint" "$def"
    [ "$def" = y ]; return
  fi
  [ -r /dev/tty ] || die "this step needs an answer and there is no terminal. Run again with --yes to accept the defaults."
  printf '    ?    %s %s ' "$1" "$hint" >/dev/tty
  read -r a </dev/tty || a=""
  case "${a:-$def}" in [Yy]*) return 0 ;; *) return 1 ;; esac
}

# ---------------------------------------------------------------- platform
[ "$(uname -s)" = Linux ] || die "this installer is for Linux."
if [ "$(id -u)" -ne 0 ]; then
  [ -f "$0" ] || die "run this as root: sudo bash install.sh"
  args=(--dir "$DIR")
  [ -n "$REPO" ] && args+=(--repo "$REPO")
  [ "$YES" = 1 ] && args+=(--yes)
  [ "$TIMER" = 0 ] && args+=(--no-timer)
  [ -n "$LISTEN" ] && args+=(--listen "$LISTEN")
  [ -n "$SOAK" ] && args+=(--soak-hours "$SOAK")
  [ -n "$UPDATE_TIME" ] && args+=(--update-time "$UPDATE_TIME")
  [ -n "$NOTIFY" ] && args+=(--notify "$NOTIFY")
  [ -n "$HCURL" ] && args+=(--healthcheck "$HCURL")
  exec sudo bash "$0" "${args[@]}"
fi
case "$(uname -m)" in
  aarch64 | arm64) ARCH=arm64 ;;
  armv7l) ARCH=arm ;;
  x86_64) ARCH=amd64 ;;
  *) die "unsupported CPU '$(uname -m)'. The image is built for arm64, arm/v7 and amd64." ;;
esac
case "$DIR" in /*) ;; *) die "--dir must be an absolute path" ;; esac
is_ipv4() { [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] && for o in "${BASH_REMATCH[@]:1}"; do [ "$o" -le 255 ] || return 1; done; }
[ -z "$LISTEN" ] || [ "$LISTEN" = all ] || is_ipv4 "$LISTEN" || die "--listen takes an IPv4 address or \"all\""
[ -z "$SOAK" ] || [[ "$SOAK" =~ ^[0-9]+$ ]] || die "--soak-hours takes a whole number of hours"
[ -z "$UPDATE_TIME" ] || [[ "$UPDATE_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--update-time takes HH:MM (24-hour)"
for u in "$NOTIFY" "$HCURL"; do
  [ -z "$u" ] || [[ "$u" =~ ^https?://[^[:space:]\'\"]+$ ]] || die "--notify and --healthcheck take an http(s) URL"
done

step "Checking this machine"
ok "Linux on $ARCH, running as root"

# Where the deployment files come from: the clone this script is in, or GitHub
HERE=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "")
SRC=""
if [ -n "$HERE" ] && [ -f "$HERE/docker-compose.yml" ] && [ -f "$HERE/update.sh" ] && [ -f "$HERE/../scripts/verify-release.sh" ]; then
  SRC=$(cd "$HERE/.." && pwd)
  ok "using the files in $SRC"
fi
if [ -z "$REPO" ] && [ "$DEFAULT_REPO" != "OWNER""/pihole-hardened" ]; then REPO=$DEFAULT_REPO; fi
if [ -z "$REPO" ] && [ -n "$SRC" ] && have git; then
  url=$(git -c safe.directory='*' -C "$SRC" remote get-url origin 2>/dev/null || true)
  REPO=$(printf '%s' "$url" | sed -n 's#.*github\.com[:/]\([^/]*/[^/]*\)$#\1#p' | sed 's/\.git$//')
fi
[ -n "$REPO" ] || die "which repository publishes the releases? Run again with --repo OWNER/REPO"
printf '%s' "$REPO" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || die "'$REPO' is not an OWNER/REPO name"
ok "releases come from github.com/$REPO"
IMG="ghcr.io/$(printf '%s' "$REPO" | tr '[:upper:]' '[:lower:]')"

# ---------------------------------------------------------------- DNS of this machine
step "Checking this machine's own DNS"
resolves() { getent hosts github.com >/dev/null 2>&1; }
own_addrs=$( (ip -o addr show 2>/dev/null || true) | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ')
ns=$( (awk '$1 == "nameserver" {print $2}' /etc/resolv.conf 2>/dev/null || true) | tr '\n' ' ')
self_dns=0
for s in $ns; do
  case "$s" in 127.0.0.53) ;; # systemd-resolved's stub, handled with port 53 below
    *) case " $own_addrs " in *" $s "*) self_dns=1 ;; esac ;;
  esac
done
fix_dns() {
  have nmcli || { warn "set a DNS server by hand (for example 'nameserver 1.1.1.1' in /etc/resolv.conf) and run this again."; return 1; }
  local dev con
  dev=$( (ip route show default 2>/dev/null || true) | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
  con=$(nmcli -g GENERAL.CONNECTION device show "$dev" 2>/dev/null || true)
  [ -n "$con" ] || { warn "could not find the NetworkManager connection for the default route."; return 1; }
  nmcli con mod "$con" ipv4.dns "1.1.1.1 9.9.9.9" ipv4.ignore-auto-dns yes
  nmcli con up "$con" >/dev/null
  sleep 2
  ok "connection '$con' now uses 1.1.1.1 and 9.9.9.9"
}
if resolves; then
  ok "names resolve (DNS servers: ${ns:-none listed})"
  if [ "$self_dns" = 1 ]; then
    warn "this machine uses itself as its DNS server. Whenever the Pi-hole container"
    warn "is stopped it cannot look up names, so image pulls and updates can fail."
    if ask "Point this machine's own DNS at 1.1.1.1 and 9.9.9.9 instead? (other devices are not affected)" n; then fix_dns || true; fi
  fi
else
  warn "this machine cannot resolve names (DNS servers: ${ns:-none listed})."
  [ "$self_dns" = 1 ] && warn "It uses itself as its DNS server and no Pi-hole is answering yet."
  if ask "Point this machine's own DNS at 1.1.1.1 and 9.9.9.9? (other devices are not affected)"; then fix_dns || true; fi
  resolves || die "still no DNS. Fix name resolution on this machine and run this again."
fi

# ---------------------------------------------------------------- prerequisites
step "Checking prerequisites"
cosign_ver() { cosign version 2>/dev/null | sed -n 's/^GitVersion:[[:space:]]*v\{0,1\}//p'; }
cosign_ok() { have cosign && case "$(cosign_ver)" in [3-9].* | [1-9][0-9].*) true ;; *) false ;; esac; }

pkgs=""
have curl || pkgs="$pkgs curl"
have jq || pkgs="$pkgs jq"
have openssl || pkgs="$pkgs openssl"
[ -e /etc/ssl/certs/ca-certificates.crt ] || pkgs="$pkgs ca-certificates"
{ have ip && have ss; } || pkgs="$pkgs iproute2"
if [ -n "$pkgs" ]; then
  note "missing packages:$pkgs"
  have apt-get || die "install these with your package manager and run this again:$pkgs"
  ask "Install them with apt-get?" || die "these are required:$pkgs"
  apt-get update -qq
  # shellcheck disable=SC2086  # word splitting wanted: a list of package names
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs >/dev/null
fi
ok "curl, jq, openssl, iproute2"

if ! have docker; then
  note "Docker is not installed."
  ask "Install Docker with Docker's official script (https://get.docker.com)?" || die "Docker is required."
  t=$(mktemp)
  curl -fsSL https://get.docker.com -o "$t"
  sh "$t" >/dev/null
  rm -f "$t"
fi
if ! docker info >/dev/null 2>&1; then
  have systemctl && systemctl start docker >/dev/null 2>&1 || true
  docker info >/dev/null 2>&1 || die "Docker is installed but its service is not running. Start it (sudo systemctl start docker) and run this again."
fi
if ! docker compose version >/dev/null 2>&1; then
  note "Docker's compose plugin is missing."
  have apt-get || die "install the Docker compose plugin and run this again."
  ask "Install it with apt-get (docker-compose-plugin)?" || die "the compose plugin is required."
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-compose-plugin >/dev/null 2>&1 ||
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-compose-v2 >/dev/null 2>&1 ||
    die "could not install the compose plugin. See https://docs.docker.com/compose/install/linux/"
fi
ok "Docker $(docker version -f '{{.Server.Version}}' 2>/dev/null) with compose $(docker compose version --short 2>/dev/null)"

if ! cosign_ok; then
  if have cosign; then note "cosign $(cosign_ver) is too old: releases are signed in cosign 3's format."
  else note "cosign is not installed (it verifies the release signatures)."; fi
  ask "Download cosign $COSIGN_VERSION from github.com/sigstore/cosign and install it to /usr/local/bin?" || die "cosign 3.x is required."
  t=$(mktemp -d)
  curl -fsSL --retry 3 -o "$t/cosign-linux-$ARCH" "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-$ARCH" ||
    die "could not download cosign $COSIGN_VERSION."
  echo "$(cosign_sha256 "$ARCH")  $t/cosign-linux-$ARCH" | sha256sum -c - >/dev/null 2>&1 ||
    die "the downloaded cosign is not the $COSIGN_VERSION binary this installer was reviewed with (SHA-256 differs). Nothing was installed."
  install -m 0755 "$t/cosign-linux-$ARCH" /usr/local/bin/cosign
  rm -rf "$t"
  hash -r
  cosign_ok || die "cosign was installed but 'cosign version' does not report 3.x or newer."
fi
ok "cosign $(cosign_ver)"

# ---------------------------------------------------------------- port 53 and an existing Pi-hole
step "Checking port 53 and for an existing Pi-hole"
OLD=none OLD_DATA="" OLD_DATA_TYPE="" OLD_PW=""
if docker inspect pihole >/dev/null 2>&1; then
  wd=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' pihole 2>/dev/null || true)
  if [ "$wd" = "$DIR" ]; then
    OLD=ours
    ok "a Pi-hole installed in $DIR is already here; it will be updated in place"
  else
    OLD=foreign
    OLD_DATA=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/etc/pihole"}}{{.Source}}{{end}}{{end}}' pihole)
    OLD_DATA_TYPE=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/etc/pihole"}}{{.Type}}{{end}}{{end}}' pihole)
    OLD_PW=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/run/secrets/webpassword"}}{{.Source}}{{end}}{{end}}' pihole)
    note "a container named 'pihole' already exists:"
    note "  image  $(docker inspect -f '{{.Config.Image}}' pihole)"
    note "  data   ${OLD_DATA:-not kept outside the container}"
    [ -n "$wd" ] && note "  started from $wd"
    ask "Replace it with the release from $REPO, keeping its data and password?" ||
      die "left the existing container alone. Nothing was changed in $DIR."
  fi
fi
if [ "$OLD" = none ]; then
  listening=$(ss -Hlntu 'sport = :53' 2>/dev/null || true)
  users=$( (ss -Hlntup 'sport = :53' 2>/dev/null || true) | (grep -o 'users:(("[^"]*"' || true) | cut -d'"' -f2 | sort -u | tr '\n' ' ')
  if [ -n "$listening" ]; then
    [ -n "$users" ] || users="an unidentified process "
    case " $users " in
      *" systemd-resolve"*)
        note "systemd-resolved's stub listener holds port 53."
        ask "Turn the stub listener off (DNSStubListener=no) and restart systemd-resolved?" ||
          die "port 53 must be free for Pi-hole."
        mkdir -p /etc/systemd/resolved.conf.d
        printf '[Resolve]\nDNSStubListener=no\n' >/etc/systemd/resolved.conf.d/pihole-hardened.conf
        [ -e /run/systemd/resolve/resolv.conf ] && ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
        systemctl restart systemd-resolved
        sleep 1
        resolves || die "name resolution stopped working after that change. Check /etc/resolv.conf."
        ;;
      *) die "port 53 is in use by: $users. Stop that service (it would conflict with Pi-hole) and run this again." ;;
    esac
  fi
  ok "port 53 is free"
fi

# ---------------------------------------------------------------- files
step "Installing files into $DIR"
install -d -m 0755 "$DIR"
TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD"' EXIT
if [ -n "$SRC" ]; then
  cp "$SRC/deploy/docker-compose.yml" "$SRC/deploy/update.sh" "$SRC/scripts/verify-release.sh" \
    "$SRC/deploy/pihole-update.service" "$SRC/deploy/pihole-update-notify.service" "$SRC/deploy/pihole-update.timer" "$TMPD/"
else
  # Run alone: everything comes from the latest release. Its checksum list is
  # signed by the repository's release workflow; that signature is checked
  # first, and every file is checked against the list before it is used.
  rel=${PIHOLE_RELEASE_BASE:-https://github.com/$REPO/releases}   # (the variable is for tests; the signature check still applies)
  for f in SHA256SUMS SHA256SUMS.sigstore.json image-digests.json; do
    curl -fsSL --retry 3 -o "$TMPD/$f" "$rel/latest/download/$f" ||
      die "could not read the latest release of $REPO. Is the repository public and does it have a release?"
  done
  cosign verify-blob --bundle "$TMPD/SHA256SUMS.sigstore.json" \
    --certificate-identity "https://github.com/$REPO/.github/workflows/release.yml@refs/heads/main" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com "$TMPD/SHA256SUMS" >/dev/null 2>"$TMPD/cosign.err" || {
    tail -5 "$TMPD/cosign.err" | sed 's/^/    /' >&2
    die "the checksum list of the latest release is not signed by the release workflow of $REPO. Nothing was installed."
  }
  listed() { awk -v f="$1" '$2 == f {print $1}' "$TMPD/SHA256SUMS"; }
  matches() { local want; want=$(listed "$1"); [ -n "$want" ] && [ "$want" = "$(sha256sum "$TMPD/$1" | cut -d' ' -f1)" ]; }
  matches image-digests.json || die "image-digests.json of the latest release does not match its signed checksum list (a release may have been published while it was being read: run this again). Nothing was installed."
  tag=$(jq -r .version "$TMPD/image-digests.json")
  printf '%s' "$tag" | grep -Eq '^[A-Za-z0-9._-]+$' || die "unexpected release name '$tag'"
  files="docker-compose.yml update.sh verify-release.sh pihole-update.service pihole-update-notify.service pihole-update.timer"
  if [ -n "$(listed update.sh)" ]; then
    for f in $files; do
      curl -fsSL --retry 3 -o "$TMPD/$f" "$rel/download/$tag/$f" || die "could not download $f of release $tag"
      matches "$f" || die "$f of release $tag does not match the release's signed checksum list. Nothing was installed."
    done
    ok "release $tag: checksum list signed by $REPO, six files match it"
  else
    # Releases before 2026-12-15 did not attach the deployment files. The
    # signed list says so, which is why this path can't be forced on a newer
    # release from outside.
    raw="https://raw.githubusercontent.com/$REPO/$tag"
    for f in deploy/docker-compose.yml deploy/update.sh scripts/verify-release.sh deploy/pihole-update.service deploy/pihole-update-notify.service deploy/pihole-update.timer; do
      curl -fsSL --retry 3 -o "$TMPD/$(basename "$f")" "$raw/$f" || die "could not download $f from $raw"
    done
    note "release $tag has no signed deployment files; they were taken from the repository at that tag"
  fi
fi
sed -i "s#benheise/pihole-hardened#$REPO#g" "$TMPD/docker-compose.yml"
install -m 0644 "$TMPD/docker-compose.yml" "$DIR/docker-compose.yml"
install -m 0755 "$TMPD/update.sh" "$DIR/update.sh"
install -m 0755 "$TMPD/verify-release.sh" "$DIR/verify-release.sh"
ok "docker-compose.yml, update.sh, verify-release.sh"

NEW_PW=0
if [ -s "$DIR/webpassword" ]; then
  ok "keeping the existing admin password ($DIR/webpassword)"
elif [ -n "$OLD_PW" ] && [ -s "$OLD_PW" ]; then
  install -m 0600 "$OLD_PW" "$DIR/webpassword"
  ok "took over the admin password from $OLD_PW"
else
  (umask 077 && openssl rand -base64 24 >"$DIR/webpassword")
  NEW_PW=1
  ok "generated an admin password ($DIR/webpassword, readable by root only)"
fi
chmod 600 "$DIR/webpassword"

tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
[ -n "$tz" ] || tz=$(cat /etc/timezone 2>/dev/null || true)
[ -n "$tz" ] || tz=$( (readlink /etc/localtime 2>/dev/null || true) | sed -n 's#.*/zoneinfo/##p')
[ -n "$tz" ] || tz=UTC
DATA="$DIR/etc-pihole"

# ---------------------------------------------------------------- registry access
step "Checking access to $IMG"
[ -d "$DIR/.docker" ] && export DOCKER_CONFIG="$DIR/.docker"
if docker manifest inspect "$IMG:latest" >/dev/null 2>&1; then
  ok "the image can be pulled"
else
  warn "cannot read $IMG. The package is probably still private"
  warn "(GitHub: your profile > Packages > pihole-hardened > Package settings > Change visibility)."
  if [ "$YES" = 1 ] || ! [ -r /dev/tty ]; then die "make the package public, or run this again without --yes to log in."; fi
  ask "Log in to ghcr.io now with a GitHub token that has read:packages? (stored in $DIR/.docker, readable by root only)" ||
    die "make the package public and run this again."
  printf '         GitHub username: ' >/dev/tty; read -r gh_user </dev/tty
  printf '         Token (not shown): ' >/dev/tty; read -rs gh_token </dev/tty; echo >/dev/tty
  install -d -m 0700 "$DIR/.docker"
  export DOCKER_CONFIG="$DIR/.docker"
  printf '%s' "$gh_token" | docker login ghcr.io -u "$gh_user" --password-stdin >/dev/null 2>&1 || die "login to ghcr.io failed."
  unset gh_token
  docker manifest inspect "$IMG:latest" >/dev/null 2>&1 || die "logged in, but $IMG still cannot be read. Does the token have read:packages?"
  ok "logged in to ghcr.io"
fi

# ---------------------------------------------------------------- verify and pull before touching anything
if [ "$OLD" = ours ]; then
  ref="" ver=""   # update.sh verifies, pulls and replaces in one go below
else
step "Verifying the signed release and pulling the image"
out=$("$DIR/verify-release.sh" "$REPO" latest 2>"$TMPD/verify.log") || { sed 's/^/    /' "$TMPD/verify.log" >&2; die "the release did not verify. Nothing was started or replaced."; }
grep '^ok' "$TMPD/verify.log" | sed 's/^/    /' || true
ref=$(printf '%s\n' "$out" | tail -1)
ver=$(printf '%s\n' "$out" | sed -n 's/^version //p')
docker pull -q "$ref" >/dev/null || die "could not pull $ref"
ok "release $ver verified and pulled"
fi

# ---------------------------------------------------------------- take over an existing container
# The old container is only stopped and renamed here. It is removed after the
# new one is healthy, and put back (with its data) if the new one is not.
MOVED=0
rollback_old() {
  [ "$OLD" = foreign ] || return 0
  warn "putting the previous container back"
  (cd "$DIR" && docker compose down >/dev/null 2>&1) || true
  if [ "$MOVED" = 1 ]; then mv "$DIR/etc-pihole" "$OLD_DATA"; fi
  docker rename pihole-replaced pihole >/dev/null 2>&1 || true
  docker start pihole >/dev/null 2>&1 || true
}
if [ "$OLD" = foreign ]; then
  step "Replacing the existing container"
  docker stop pihole >/dev/null
  docker rm -f pihole-replaced >/dev/null 2>&1 || true
  docker rename pihole pihole-replaced
  if [ "$OLD_DATA" != "$DATA" ]; then
    if [ -e "$DATA" ] && [ -n "$(ls -A "$DATA" 2>/dev/null)" ]; then
      warn "$DATA already has content; the old container's data (${OLD_DATA:-inside the container}) is not used."
    elif [ "$OLD_DATA_TYPE" = bind ] && ask "Move its data from $OLD_DATA to $DATA? (no: keep using it where it is)"; then
      rmdir "$DATA" 2>/dev/null || true
      mv "$OLD_DATA" "$DATA"
      MOVED=1
      ok "data moved to $DATA"
    elif [ "$OLD_DATA_TYPE" = bind ]; then
      DATA=$OLD_DATA
      ok "data stays in $DATA"
    else
      install -d "$DATA"
      docker cp -a pihole-replaced:/etc/pihole/. "$DATA/"
      ok "data copied out of the old container to $DATA"
    fi
  fi
fi

if [ -e "$DIR/docker-compose.override.yml" ]; then
  ok "keeping the existing docker-compose.override.yml"
else
  {
    echo "# Written by install.sh: settings of this machine. Docker Compose reads this"
    echo "# file together with docker-compose.yml, and updates never overwrite it."
    echo "services:"
    echo "  pihole:"
    echo "    environment:"
    echo "      TZ: \"$tz\""
    if [ "$DATA" != "$DIR/etc-pihole" ]; then
      echo "    volumes:"
      echo "      - $DATA:/etc/pihole"
    fi
  } >"$DIR/docker-compose.override.yml"
  ok "docker-compose.override.yml (time zone $tz)"
fi

set_kv() { # KEY value, in $DIR/.env
  if grep -q "^$1=" "$DIR/.env" 2>/dev/null; then sed -i "s|^$1=.*|$1=$2|" "$DIR/.env"; else echo "$1=$2" >>"$DIR/.env"; fi
}
envval() { sed -n "s/^$1=//p" "$DIR/.env" 2>/dev/null | tail -1; }
touch "$DIR/.env"
chmod 600 "$DIR/.env"

# ---------------------------------------------------------------- where DNS is published
# Docker publishes "53:53" on every interface, IPv6 included, ahead of ufw's
# rules; with listeningMode ALL that answers anyone who can reach the Pi.
step "Where DNS is published"
addr=$( (ip route get 1.1.1.1 2>/dev/null || true) | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)
[ -n "$LISTEN" ] || LISTEN=$(envval PIHOLE_LISTEN)
if [ -z "$LISTEN" ]; then
  static=n
  if have nmcli; then
    dev=$( (ip route show default 2>/dev/null || true) | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    con=$(nmcli -g GENERAL.CONNECTION device show "$dev" 2>/dev/null || true)
    [ "$(nmcli -g ipv4.method con show "$con" 2>/dev/null || true)" = manual ] && static=y
  fi
  note "Pi-hole can answer DNS on every interface of this machine (IPv6 included),"
  note "or only on its LAN address ${addr:-(not found)}. The address must not change:"
  note "give the machine a fixed address or a DHCP reservation first."
  if [ -n "$addr" ] && ask "Publish DNS only on $addr?" "$static"; then LISTEN=$addr; else LISTEN=all; fi
fi
LISTEN_FILE="$DIR/docker-compose.listen.yml"
if [ "$LISTEN" = all ]; then
  rm -f "$LISTEN_FILE"
  sed -i '/^COMPOSE_FILE=/d' "$DIR/.env"
  ok "DNS is published on every interface"
else
  cv=$(docker compose version --short 2>/dev/null | sed 's/^v//')
  if [ "$(printf '%s\n%s\n' "$cv" 2.24.4 | sort -V | head -1)" != 2.24.4 ]; then
    warn "Docker Compose $cv cannot replace a port list (needs 2.24.4 or newer); DNS stays published on every interface."
    LISTEN=all
  else
    {
      echo "# Written by install.sh (--listen): DNS on $LISTEN only, admin page on this"
      echo "# machine only. Your own port changes belong in docker-compose.override.yml,"
      echo "# which is read after this file."
      echo "services:"
      echo "  pihole:"
      echo "    ports: !override"
      echo "      - \"$LISTEN:53:53/tcp\""
      echo "      - \"$LISTEN:53:53/udp\""
      echo "      - \"127.0.0.1:8443:443/tcp\""
    } >"$LISTEN_FILE"
    set_kv COMPOSE_FILE "docker-compose.yml:docker-compose.listen.yml:docker-compose.override.yml"
    ok "DNS is published on $LISTEN only (docker-compose.listen.yml)"
  fi
fi
set_kv PIHOLE_LISTEN "$LISTEN"
[ -z "$SOAK" ] || set_kv MIN_RELEASE_AGE_HOURS "$SOAK"
[ -z "$NOTIFY" ] || set_kv NOTIFY_URL "$NOTIFY"
[ -z "$HCURL" ] || set_kv HEALTHCHECK_URL "$HCURL"

# ---------------------------------------------------------------- start
step "Starting Pi-hole"
health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' pihole 2>/dev/null || echo missing; }
wait_healthy() {
  local s=starting
  for _ in $(seq 60); do
    s=$(health)
    case "$s" in healthy | unhealthy) break ;; esac
    sleep 5
  done
  echo "$s"
}
set_kv PIHOLE_REPO "$REPO"
if [ "$OLD" = ours ]; then
  # An install that is already running: update.sh replaces it, checks it and
  # rolls back by itself. Running the installer is a deliberate act, so the
  # release soak time does not apply here.
  if ! REPO="$REPO" PIHOLE_DIR="$DIR" MIN_RELEASE_AGE_HOURS=0 "$DIR/update.sh" 2>&1 | sed 's/^/    /'; then
    die "the update did not go through; update.sh's message is above. The previous version keeps running."
  fi
  # Apply changed settings (ports, compose file) even when the release is unchanged
  (cd "$DIR" && docker compose up -d pihole >/dev/null 2>&1) || true
  ver=$(sed -n 's/^PIHOLE_VERSION=//p' "$DIR/.env")
else
  # The release was verified and pulled above; start exactly that digest
  set_kv PIHOLE_IMAGE "$ref"
  set_kv PIHOLE_VERSION "$ver"
  if ! (cd "$DIR" && docker compose config -q && docker compose up -d pihole >/dev/null 2>"$TMPD/up.log"); then
    grep -v '^ *\(Network\|Container\) [^ ]* \(Creating\|Created\|Starting\) *$' "$TMPD/up.log" | tail -3 | cut -c1-400 | sed 's/^/    /' >&2 || true
    rollback_old
    die "could not start the container."
  fi
fi
status=$(wait_healthy)
if [ "$status" != healthy ]; then
  docker logs --tail 15 pihole 2>&1 | sed 's/^/    /' >&2 || true
  rollback_old
  die "the new container is '$status' (its last log lines are above)."
fi
ok "Pi-hole $ver is running and healthy"
if [ "$OLD" = foreign ]; then
  docker rm pihole-replaced >/dev/null
  ok "old container removed"
  note "If it was a Portainer stack, delete that stack in Portainer; it no longer has a container."
fi

# ---------------------------------------------------------------- timer
if [ "$TIMER" = 1 ]; then
  step "Daily automatic updates"
  if [ -d /run/systemd/system ] && have systemctl; then
    if ask "Install the timer that checks for a new verified release every night at about ${UPDATE_TIME:-04:30}?"; then
      sed -e "s|^Environment=REPO=.*|Environment=REPO=$REPO|" -e "s|/opt/pihole|$DIR|g" "$TMPD/pihole-update.service" >/etc/systemd/system/pihole-update.service
      sed -e "s|/opt/pihole|$DIR|g" "$TMPD/pihole-update-notify.service" >/etc/systemd/system/pihole-update-notify.service
      install -m 0644 "$TMPD/pihole-update.timer" /etc/systemd/system/pihole-update.timer
      if [ -n "$UPDATE_TIME" ]; then
        install -d /etc/systemd/system/pihole-update.timer.d
        printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* %s\n' "$UPDATE_TIME" >/etc/systemd/system/pihole-update.timer.d/time.conf
      fi
      systemctl daemon-reload
      systemctl enable --now pihole-update.timer >/dev/null 2>&1
      ok "pihole-update.timer enabled (see: systemctl list-timers pihole-update.timer)"
    else
      note "skipped. Update by hand with: sudo $DIR/update.sh"
    fi
  else
    note "no systemd here, so no timer. Update by hand with: sudo $DIR/update.sh"
  fi
fi

# ---------------------------------------------------------------- notifications and listeners
if [ -n "$NOTIFY" ]; then   # a URL given in this run: prove it works
  if curl -fsS -m 20 -H "Title: pihole-hardened on $(hostname)" --data-binary "Pi-hole $ver installed on $(hostname). Updates and failed updates will be reported here." \
    "$(envval NOTIFY_URL)" >/dev/null 2>&1; then ok "test notification sent"
  else warn "could not send a test notification to $(envval NOTIFY_URL)"; fi
fi
wide=$( (ss -Hlntup 'sport = :53' 2>/dev/null || true) | awk '{print $5}' | (grep -E '^(0\.0\.0\.0|\[::\]|\*):53$' || true) | sort -u | paste -sd, -)
if [ -n "$wide" ]; then
  warn "DNS listens on every interface ($wide). Anyone who can reach this machine can use it;"
  warn "on a host with a public IPv6 address that may include the internet. Re-run with --listen <LAN address>."
fi

# ---------------------------------------------------------------- summary
echo
echo "Done. Pi-hole $ver is running."
echo
echo "  DNS server for your network:  ${addr:-the address of this machine}   (set it in your router's DHCP settings)"
echo "  Admin page:                   https://127.0.0.1:8443/admin   (on this machine only)"
echo "      from another computer:    ssh -L 8443:127.0.0.1:8443 <user>@${addr:-<this machine>}"
echo "                                then open https://localhost:8443/admin"
if [ "$NEW_PW" = 1 ]; then
  echo "  Admin password:               $(cat "$DIR/webpassword")"
  echo "                                (shown once; it is kept in $DIR/webpassword)"
else
  echo "  Admin password:               sudo cat $DIR/webpassword"
fi
echo "  Files:                        $DIR   (data in $DATA)"
echo "  Updates:                      a release is installed once it is $(envval MIN_RELEASE_AGE_HOURS | grep . || echo 48) hours old;"
echo "                                notifications: $(envval NOTIFY_URL | grep . || echo "none (--notify URL)")"
echo "  Update now:                   sudo $DIR/update.sh"
echo "  Check a release yourself:     $DIR/verify-release.sh $REPO latest"
