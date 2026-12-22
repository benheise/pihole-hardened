#!/bin/sh
# Run once at image build (see Dockerfile). Changes up to five things in
# upstream's container scripts. Upstream fixed the first two itself in
# 2026.12.0 (the gravity job runs as pihole; adlists.list is no longer
# created), so on that release and later only 3 to 5 apply; the patterns for 1
# and 2 stay in case a line comes back.
#
# The first two close places where root writes through a path that belongs
# to the unprivileged "pihole" user. FTL runs as that user,
# so these paths are what a compromised FTL could tamper with to reach root
# inside the container:
#
#  1. /crontab.txt (root's crontab): the weekly gravity job redirects its
#     output to a log in /var/log/pihole, and root's shell opens that redirect
#     before anything drops privileges. Bare-metal Pi-hole runs the same job
#     as the pihole user; this does the same by wrapping the job in setpriv.
#
#  2. bash_functions.sh, migrate_gravity(): at every start root creates
#     /etc/pihole/adlists.list with a shell redirect when it is missing. With
#     noclobber the shell opens with O_EXCL, which refuses any symlink.
#
# Found 2026-11-19. This goes to Pi-hole as a private security report, and
# the full write-up stays out of this repository until upstream has released
# a fix.
#
# The other three take root, or the cleartext password, out of places that
# don't need them (red-team review of 2026-12-06, findings M3 and L2):
#
#  3. /crontab.txt: the daily update checker (curl to api.github.com, jq,
#     writes /etc/pihole/versions) runs as the pihole user, like gravity.
#
#  4. The logrotate config: upstream's "# su #" placeholder is filled in only
#     by the bare-metal installer, so in the container root rotated the logs
#     in pihole's own directory. "su pihole pihole" makes logrotate do that
#     work as pihole.
#
#  5. bash_functions.sh, setup_web_password(): upstream exports the password
#     from the Docker secret as FTLCONF_webserver_api_password, so it stays in
#     cleartext in the environment of FTL, crond and every cron job for the
#     life of the container. Instead it is stored as a hash in pihole.toml
#     before crond or FTL start. The hash is computed by one short-lived
#     pihole-FTL call that gets the password in its own environment (readable
#     by root only), and only the hash goes on a command line: command lines
#     are visible to every user of the Docker host in "ps". (The first version
#     of this patch, 2026-12-06, put the password itself on a command line for
#     a moment at every start.) Side effect: the password is no longer
#     read-only in the web interface; the next start sets it from the secret
#     again.
# The patches are pattern-based: when upstream changes or fixes a line, the
# pattern no longer matches and the file is left alone. The behaviour is what
# CI enforces, not the text: scripts/smoke-test.sh plants symlinks as the
# pihole user and fails if root writes through them.
#
# usage: patch-upstream.sh <crontab.txt> <bash_functions.sh> <logrotate config>
set -eu
CRON=${1:?crontab}; FUNCS=${2:?bash_functions.sh}; LOGROTATE=${3:?logrotate config}

# ---- 1 and 3. cron jobs that redirect into a pihole-owned directory, and the ----
# ----          update checker, run as pihole                                 ----
tmp=$(mktemp)
awk '
  /^[[:space:]]*#/ || NF < 6 { print; next }
  # a job whose command redirects output into /var/log/pihole or /etc/pihole
  ($0 ~ />[[:space:]]*\/(var\/log|etc)\/pihole\// || $0 ~ /pihole updatechecker/) && $0 !~ /setpriv/ && index($0, "\047") == 0 {
    # keep the five schedule fields exactly as written: start.sh randomizes
    # the times with sed patterns that depend on their spacing
    rest = $0; sched = ""
    for (i = 1; i <= 5; i++) {
      match(rest, /^[[:space:]]*[^[:space:]]+/)
      sched = sched substr(rest, 1, RLENGTH); rest = substr(rest, RLENGTH + 1)
    }
    sub(/^[[:space:]]+/, "", rest)
    print sched " setpriv --reuid=pihole --regid=pihole --init-groups -- sh -c \047" rest "\047"
    patched++; next
  }
  { print }
  END { printf "patch-upstream: %d cron job(s) now run as the pihole user\n", patched > "/dev/stderr" }
' "$CRON" >"$tmp"
cat "$tmp" >"$CRON"; rm -f "$tmp"

# ---- 2. root creates adlists.list only if nothing, not even a symlink, is there ----
if grep -Eq '^[[:space:]]*echo "[^"]*" >/etc/pihole/adlists\.list$' "$FUNCS"; then
  sed -i -E 's|^([[:space:]]*)(echo "[^"]*" >/etc/pihole/adlists\.list)$|\1(set -o noclobber; \2) 2>/dev/null \|\| echo "  [!] /etc/pihole/adlists.list exists as a link or could not be created; not writing through it"|' "$FUNCS"
  echo "patch-upstream: adlists.list is created with noclobber" >&2
else
  echo "patch-upstream: adlists.list redirect not found in $FUNCS (already changed upstream?)" >&2
fi

# ---- 4. logrotate works in pihole's log directory as pihole ----
if grep -q '# su #' "$LOGROTATE"; then
  sed -i 's/# su #/su pihole pihole/' "$LOGROTATE"
  echo "patch-upstream: logrotate rotates the pihole logs as the pihole user" >&2
else
  echo "patch-upstream: '# su #' not found in $LOGROTATE (already changed upstream?)" >&2
fi

# ---- 5. the password from the secret file is stored as a hash, not exported ----
if grep -Eq '^[[:space:]]*FTLCONF_webserver_api_password=\$\(<"/run/secrets/\$\{WEBPASSWORD_FILE\}"\)$' "$FUNCS" &&
   grep -Eq '^[[:space:]]*export FTLCONF_webserver_api_password$' "$FUNCS"; then
  sed -i -E \
    -e 's|^([[:space:]]*)FTLCONF_webserver_api_password=\$\(<"/run/secrets/\$\{WEBPASSWORD_FILE\}"\)$|\1setFTLConfigValue "webserver.api.pwhash" "$(FTLCONF_webserver_api_password="$(<"/run/secrets/${WEBPASSWORD_FILE}")" pihole-FTL --config -q webserver.api.pwhash)"|' \
    -e '/^[[:space:]]*export FTLCONF_webserver_api_password$/d' \
    -e 's|Setting FTLCONF_webserver_api_password from file|Setting the web interface password from file (stored as a hash)|' \
    "$FUNCS"
  echo "patch-upstream: the secret-file password is stored as a hash, not exported" >&2
else
  echo "patch-upstream: password export not found in $FUNCS (already changed upstream?)" >&2
fi
