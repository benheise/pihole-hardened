# Verification record — pihole-hardened

This is a dated log. Each section records what was tested on its date and is
not rewritten afterwards, so earlier sections describe earlier versions. Where
a later section supersedes an earlier statement, the earlier one says so.

**Current state (2026-12-06):** pins are docker-pi-hole 2026.11.0, FTL v6.9,
Core v6.6, Web v6.6.1 on Alpine 3.24.3. The smoke test has 13 checks. Five
releases have been published from GitHub, the latest `2026.11.0-h5`. The last
section records the changes from the 2026-12-06 design review, which ship with
the next release.

## Initial verification (2026-11-08)

Tested 2026-11-08 (UTC) against upstream docker-pi-hole **2026.10.1** (FTL v6.8,
Core v6.5, Web v6.6.1, Alpine 3.24.3 digest `be265606…2c9a`).
Environment: Docker Engine 29.9.2, overlayfs, linux/amd64. Containers ran on a
bridge network with a fresh `/etc/pihole` volume per run.

## Upstream Dockerfile vs. the earlier reconstruction

The upstream `src/Dockerfile` was read from a git clone (GitHub's web page and
API were not reachable from the test environment). Corrections it forced:

| Earlier reconstruction | Upstream reality | Effect if left as-is |
|---|---|---|
| `prefix-time.sh` not copied | `start_cron` pipes crond output through it | cron output pipe breaks |
| prestart/poststop templates not installed | `start.sh` runs both on every start | container exits at start |
| `/macvendor.db` not added | `bash_functions.sh` chowns it (ERR trap) | container exits at start |
| `sudo` removed | `gravity.sh` re-execs via `sudo -u pihole` (true for Core v6.5; Core v6.6 uses `setpriv`, and `sudo` left the image on 2026-11-19) | gravity update fails |
| build-time `setcap … +eip` incl. SYS_TIME/NET_ADMIN | `start.sh` re-applies caps at runtime from what's available | redundant; risk of exec failure if caps absent |
| `USER pihole` (first sketch) | `start.sh` needs root (usermod, crond, setcap, capsh) | container cannot start |
| ENTRYPOINT `start.sh` assumed | confirmed `["start.sh"]`, no init | tini added here deliberately |

## Runtime capability matrix (hardened image)

| Configuration | Result |
|---|---|
| Docker default caps | healthy |
| drop ALL + CHOWN, SETUID, SETGID, NET_BIND_SERVICE + no-new-privileges (earlier compose) | **exits**: setcap needs SETFCAP |
| + SETFCAP, KILL (no file-access caps) | **exits**: root can't read pihole-owned files / chmod pid file |
| + FOWNER, DAC_READ_SEARCH | healthy, **but log rotation fails silently** |
| + FOWNER, DAC_OVERRIDE (final, minus NET_BIND_SERVICE) | healthy, all paths pass |
| final set without KILL | shutdown hangs 30 s, FTL SIGKILLed (exit 137) |
| final set + no-new-privileges (bridge) | healthy; FTL has 0 effective caps, binds :53 via Docker's `ip_unprivileged_port_start=0` |
| final set + read-only rootfs | **exits**: start.sh writes a capability xattr on `/usr/bin/pihole-FTL` |

Final set: `CHOWN, DAC_OVERRIDE, FOWNER, SETUID, SETGID, SETFCAP, KILL` (7 of
Docker's 14 defaults), `no-new-privileges`, `PIHOLE_UID/GID=1999`.
The upstream image also passes every runtime check under this set; it fails
only the "no setuid files, no apk" check.

`scripts/smoke-test.sh` covered, on this date: health, DNS, FTL running as `pihole`, API
login, gravity update (cron path), log rotation, update checker, no setuid/apk,
clean shutdown (12 checks after the review of the same day, 13 since 2026-11-20). Gravity is exercised for permissions and DB swap; list
downloads depend on network access.

## Image comparison (Trivy 0.69.3, checksum-verified)

| | upstream `pihole/pihole:2026.10.1` | hardened |
|---|---|---|
| OS packages | 93 | 84 |
| Size (uncompressed) | 148.8 MB | 112.5 MB |
| Vulnerabilities | 5 (4 HIGH, 1 MEDIUM), all fixable | 0 |
| setuid/setgid files | present | 0 |
| apk binary | present | absent |

The 4 HIGH findings were `libexpat` (CVE-2026-113351, -115506, -117610,
-118370), pulled in only by `git`. The MEDIUM was `zlib` CVE-2026-4738 in the
base layer, cleared by `apk upgrade` (Alpine 3.24.4 packages were available).
Vulnerability counts depend on the database date; this is a point-in-time
comparison.

## Lint gates
hadolint 2.15.1 (DL3018 ignored with reason), `trivy config` (DS-0002 ignored
with reason and expiry), actionlint 1.7.12, zizmor 1.32.0 (pedantic), and
shellcheck all pass.

## Functional parity lab (`lab/`)

`lab/run-lab.sh` runs the official image (control) and the hardened image
(subject) side by side on an isolated network with a local test zone and
blocklists. Full run 2026-11-08, 14 minutes, verdict **PASS**
(copy: [LAB-REPORT-2026-11-08.md](LAB-REPORT-2026-11-08.md)):

- **Core capabilities:** 40/40 pass on both images, 40/40 identical. Covers
  forwarding (A, AAAA, TXT, MX, TCP), caching, NXDOMAIN, RFC 6761 names,
  gravity in domain/hosts/ABP formats, exact and regex deny, exact and
  list-based allow, CNAME inspection, per-group policy, timed disable, block
  TTL, local A/CNAME records, query-log statuses, search (API and CLI), API
  auth, web UI, statistics, gravity, cron, log rotation, long-term database,
  rate limiting, NTP, Teleporter export and persistence across restart.
- **Runtime posture:** 7/7 on the subject. FTL runs as UID 1999 with no
  effective capabilities, `NoNewPrivs=1`, only the 7 configured
  capabilities, no setuid files and no package manager.
- **Variants:** 9/9.
  - Migration from the official image to the hardened one on the same volume works, and so does rollback.
  - A Teleporter export from the official image restores fully into the hardened one.
  - DHCP works with the documented settings.
  - DHCP and host networking both fail under `no-new-privileges`, exactly as the compose file warns.

Upstream behavior found by the lab (identical on both images): if DHCP is
enabled but the container lacks NET_ADMIN, FTL stops on a config error and
**DNS goes down too**. `start.sh` intends to fall back to "DHCP will not be
started", but it can't change `dhcp.active` when that came from an
`FTLCONF_` variable (read-only), and the fallback never runs when DHCP was
enabled in `pihole.toml`.

## Not tested here
- arm64 / arm/v7 runtime (arm64 has since run on GitHub: smoke test in CI and the lab in the first release, see the last section; arm/v7 is built and scanned but never run)
- DHCP across a physical LAN (the lab proves the server on a Docker bridge)
- release, signing, attestation and compliance-bundle workflows (since run, see the last section)
- Test-environment differences: the subject image's base had this sandbox's
  proxy CA appended to its trust store (needed to build here; irrelevant on
  the offline lab network), and the control image came from the
  `mirror.gcr.io` Docker Hub mirror because Docker Hub rate-limited the sandbox.

## Pipeline validation (2026-11-08)

On this date the workflows had not run on GitHub (they have since; see the
last section). Everything that could be checked locally was:

| Check | Result |
|---|---|
| actionlint 1.7.12, zizmor 1.32.0 (default and pedantic), shellcheck | clean |
| Renovate config (`renovate-config-validator --strict`) | valid; regex managers find all 7 tracked versions |
| Action versions | resolved to commit SHAs from their release tags; inputs checked against each `action.yml` |
| `scripts/scan-image.sh` | hardened image: 0 findings; official image: same 5 findings as above (empty VEX hides nothing) |
| SBOMs after adding Pi-hole components | SPDX 2.3 valid (spdx-tools), CycloneDX 1.6 valid (strict schema); FTL SHA-256 matches the binary in the image |
| `scripts/build-compliance-bundle.sh` | 15-file bundle from real scan and lab output for one platform; `SHA256SUMS` verifies (the first three-platform release lists 28 files) |
| Re-tagging with `buildx imagetools create` | index digest unchanged, with and without annotations (local registry), so signatures stay valid |
| `deploy/update.sh` | first install, upgrade, no-op, and automatic rollback from an unhealthy image (DNS back within 19 s) |

Found and fixed during this check:

- Trivy's SBOMs omitted Pi-hole itself (FTL, Core, Web). `scripts/sbom-add-pihole.py`
  now adds them, with versions, commits and the FTL hash. (FTL's statically
  linked libraries and the bundled JavaScript were added on 2026-11-20; see
  the last section.)
- zizmor fails CI on `uses: ./…` for reusable workflows (it now prefers
  GitHub's `$/` syntax, which actionlint 1.7.12 rejects). Suppressed inline with
  a reason.

Not verified on this date: GHCR push and package creation,
keyless signing and attestations, `scripts/verify-release.sh` against a real
release, and the lab on GitHub's arm64 runners. On GitHub-hosted runners, lab
variants V07/V08 will be skipped because the runner's DNS stub uses port 53.

## Security review (2026-11-08)

A review of everything this repository ships found 13 items (2 reported to
upstream as PRs, 11 fixed here): repository metadata served before login,
no detection of moved upstream tags, Trivy installer trusting the release's
own checksum, signed downgrades accepted by the updater, unvalidated
`source upstream.env`, the admin password in the container environment, an
NTP listener, versions showing N/A, and smaller items. Findings, fixes and
the re-verification are in
[SECURITY-REVIEW-2026-11-08.md](SECURITY-REVIEW-2026-11-08.md). The smoke
test enforces every runtime fix on each pull request.

## Docker Hub mirror (2026-11-19)

The release workflow can copy each release to Docker Hub
(`scripts/mirror-image.sh`, steps marked "Docker Hub" in `release.yml`).
Tested between two local registries without a referrers API (`registry:2`),
with a two-platform index signed and attested by cosign 3.1.4 in its default
bundle format:

| Copy method | Index digest preserved | Signature verifies on the copy | Platform attestation verifies on the copy |
|---|---|---|---|
| `oras cp -r` (ORAS 1.3.0 and 1.3.6) | yes | yes | yes |
| `docker buildx imagetools create` | yes | no (attachments not copied) | no |
| `cosign copy` (3.1.4) | copy fails ("already exists") | no | no |

`mirror-image.sh` passed in the order the workflow calls it (version tag
first, then the upstream-version and `latest` tags), rejects a malformed
digest or tag, and the mirrored tag pulls with Docker. `install-oras.sh`
installs the pinned release and is a no-op on the second run. The bundle
records the copy in the signed `image-digests.json` (`mirrors`), and
`verify-release.sh` refuses an `IMAGE_REPO` that the release does not name.

Not verified until a release runs with the variables set: the login and push
against the real Docker Hub (the tests used local registries), and whether
Docker Hub serves the copied attachments through its referrers API or the
tag fallback (ORAS and cosign handle both).

`deploy/docker-compose.dockerhub.yml` (the self-contained Docker Hub compose
file) was started as-is with only `PIHOLE_IMAGE` pointed at the local build:
healthy, DNS answers on the published port 53, the UI answers on
127.0.0.1:8443, API login works with the secret-file password, and the
container has the 7 capabilities and `no-new-privileges`.
`scripts/check-compose-parity.sh` passes, and fails when one setting is changed
in only one of the two files.

## Re-validation on upstream 2026.11.0 (2026-11-19)

The pins moved to docker-pi-hole 2026.11.0, FTL v6.9 and Core v6.6 (Web
v6.6.1 unchanged), `sudo` left the image (upstream now drops privileges with
`setpriv`), and `scripts/patch-upstream.sh` closes two root-writes-through-a-
`pihole`-owned-path cases in upstream's container scripts. Findings and method:
[SECURITY-REVIEW-2026-11-19.md](SECURITY-REVIEW-2026-11-19.md).

| Check | Result |
|---|---|
| `scripts/smoke-test.sh` | PASS, 12 checks, including the new one: symlinks planted as the `pihole` user, every job in root's crontab run as crond runs it, restart; root wrote through none of them. The same test **fails** on a build without the patch. |
| Functional parity lab vs. `pihole/pihole:2026.11.0` | **PASS**: core 40/40 on both images, 40/40 identical; posture 7/7; variants 9/9 ([LAB-REPORT-2026-11-20.md](LAB-REPORT-2026-11-20.md)) |
| Image comparison (Trivy 0.69.3) | official: 94 packages, 147 MB, 11 findings (MEDIUM, fixable: OpenSSL, zlib), 7 setuid files; hardened: 83 packages, 118 MB, 0 findings, 0 setuid files |
| Package drift check | 20 upstream packages, 16 here; only `tini` added |
| Linters | hadolint, actionlint, zizmor (pedantic), shellcheck, `trivy config`: clean |

The numbers in the sections above are from 2026-11-08 and upstream 2026.10.1.
The first table's 2026-11-08 comparison (93 and 84 packages, 148.8 and
112.5 MB, 5 findings) is likewise for 2026.10.1.
One caution from this run: an image built from an 11-day-old local layer
cache scanned with 31 findings, because the cached `apk upgrade` layer
predated new krb5 and OpenSSL fixes. A build without the cache scanned clean.
The GitHub workflows don't use a layer cache.

## 2026-11-20: web application and network service review

Method, findings and what remains untested:
[SECURITY-REVIEW-2026-11-20.md](SECURITY-REVIEW-2026-11-20.md). The scripts
are in `lab/security/`.

| Check | Result |
|---|---|
| Web interface and API after login, sessions, 2FA, Teleporter, TLS | No authentication bypass, script injection or code execution. Nine lower-severity upstream weaknesses, reported privately |
| DNS, DHCP, NTP and web port under hostile traffic | No crash or restart; amplification at most 2.8x; rate limits work; web port can be held busy by slow connections (DNS unaffected) |
| FTL v6.9 built with AddressSanitizer and UndefinedBehaviorSanitizer | 119,680 malformed DNS packets, 60,000 malformed NTP packets, 10,000 hostile API requests, 400 mutated Teleporter uploads: no sanitizer report |
| OWASP ZAP (baseline and authenticated API scan), nuclei (12,323 templates), nikto | Nothing above low severity; details in the review |
| Embedded libraries and bundled JavaScript | Now in both SBOM formats (33 components) and scanned at every release; 7 CVE IDs match, triaged in `vex/EMBEDDED-TRIAGE.md` |
| `scripts/smoke-test.sh` after the changes | PASS, 13 checks. New: the API refuses web-root and dnsmasq-line changes and answers no configuration read without a session |
| `scripts/scan-image.sh` and `scripts/build-compliance-bundle.sh` on the rebuilt image | 0 findings in the gating scan; embedded scan and triage appear in `vulnerability-report.md`; SBOMs validate (SPDX 2.3, CycloneDX 1.6 strict) |
| New compose settings | `webserver.session.restore=false`: no session rows on disk, old session refused after a restart. `dns.dnssec` and `stop-dns-rebind` accepted by FTL when enabled |

Not done here: coverage-guided fuzzing, the TLS path under sanitizers, IPv6
and DHCPv6, ARM at runtime, a physical LAN.

## First release on GitHub (2026-11-21)

`benheise/pihole-hardened` published `2026.10.1-h1`
(`ghcr.io/benheise/pihole-hardened@sha256:d446108c…b8ae`, workflow run
44865449594, commit `9db3cdc`). This is the first time the workflows ran on
GitHub. Read from the published release assets:

| Item | Result |
|---|---|
| Build | amd64, arm64 and arm/v7 images under one index; per-platform digests and FTL hashes in `image-digests.json` |
| Scan gates | Trivy 0.69.3 and Grype: 0 findings on all three platforms |
| Lab on GitHub's amd64 runner | PASS: core 40/40, parity 40/40, posture 7/7, variants 7 pass and 2 skipped (V07, V08: "host port 53 in use", as predicted) |
| Lab on GitHub's arm64 runner | PASS with the same numbers. First runtime test on ARM hardware |
| Bundle | 28 files listed in `SHA256SUMS`, plus `SHA256SUMS.sigstore.json`; the seven files downloaded for this check match their checksums |
| Time from push to release | about 20 minutes |

What this does and does not confirm:

- That commit predates the 2026-11-19 and 2026-11-20 changes. The release was
  built from upstream 2026.10.1, FTL v6.8 and Core v6.5. It does not contain
  `scripts/patch-upstream.sh` (the two root-write fixes), the 13th smoke-test
  check, the embedded-component SBOM entries or the session setting. Those
  ship with the next release from the current tree.
- The signatures and attestations were not verified for this record: the
  environment it was written in cannot reach Sigstore. Run
  `scripts/verify-release.sh benheise/pihole-hardened latest` on a machine
  with cosign 3.x to check them.
- Still not exercised on GitHub: the Docker Hub copy, the drift gate against
  a previous release (the first release has nothing to compare with), the
  embedded-component scan step, Renovate, and the Pi-side updater.
- Deployment through Portainer needed absolute paths in place of
  `./webpassword` and `./etc-pihole` and a literal image reference; the README
  and the compose files now say so.

## Second release on GitHub (2026-11-21)

`2026.11.0-h2` (`ghcr.io/benheise/pihole-hardened@sha256:32d04d8a…1a3a`,
workflow run 44926814756, commit `73110df`), built from the current tree
through a pull request. Read from the published release assets:

| Item | Result |
|---|---|
| CI on the pull request | `lint`, `smoke (amd64)` and `smoke (arm64)` passed: first run on GitHub of the 13-check smoke test (including the root-write test) and the compose-parity check |
| Upstream inputs | docker-pi-hole 2026.11.0, FTL v6.9, Core v6.6, Web v6.6.1; `scripts/patch-upstream.sh` applied at build |
| Scan gates | Trivy and Grype: 0 findings on all three platforms |
| Embedded-component scan | Ran on all three platforms and did not block. The report lists 8 matches (7 CVE IDs), the same set triaged in `vex/EMBEDDED-TRIAGE.md`. The step raises a warning annotation ("Failed minimum severity level") on each scan job; that is Grype's wording for "found something", not a failure |
| SBOM | 33 embedded components recorded in `build-inputs-*.txt` and present in the CycloneDX SBOM with CPEs (checked on arm64) |
| Upstream drift gate | Passed against the previous release (a version bump) |
| Lab, amd64 and arm64 | PASS on both: core 40/40, parity 40/40, posture 7/7, variants 7 pass and 2 skipped |
| Bundle | 34 files in `SHA256SUMS`; the seven downloaded for this check match |

Still not exercised: the Docker Hub copy, Renovate, the Pi-side updater, and
signature verification from an independent machine.

## Installer (2026-11-21)

`deploy/install.sh` was written after the first real deployments needed too
many manual steps (file copies, a missing `cosign`, a host that used itself
for DNS, relative paths in Portainer). Tested on amd64 in a container host
with Docker 29.9 and compose 5.7, against the published `2026.11.0-h2`:

| Case | Result |
|---|---|
| Fresh machine, run from a clone, `--yes` | Installed a missing package with apt, wrote the files, started the verified digest, healthy; admin login works with the generated password |
| Run again on the same machine | Kept the password, data and override file; `update.sh` reported "up to date" |
| `update.sh` with no arguments afterwards | Works: reads the repository name the installer stored in `.env` |
| Existing `pihole/pihole:2026.10.1` container with data and password elsewhere | Replaced; data moved to `/opt/pihole/etc-pihole`, a custom DNS record and the old password still valid afterwards |
| Existing container that kept its data only inside the container | Data copied out to `/opt/pihole/etc-pihole`; custom DNS record still present |
| Answer "n" to the replace question at a terminal | Stopped; existing container untouched |
| New container cannot start (port 8443 held by another process) | Old container and its data put back, installer exits with an error |
| Script alone, no clone, `--repo` given | Fetched the deployment files at the latest release tag and installed |
| Script alone, no `--repo` | Stops and asks for it |

Not tested: the signature checks inside this run (a stand-in for `cosign`
was used, because the test host cannot reach Sigstore or download cosign);
the cosign and Docker installation steps; the NetworkManager and
systemd-resolved fixes; the registry login for a private package; the
systemd timer; ARM. `scripts/verify-release.sh` now names a missing or outdated
`cosign` and prints cosign's own error instead of "SHA256SUMS signature".

## Design review changes (2026-12-06)

An adversarial review of the design (supply chain, update path, deployment)
found that the container itself held up and that the weak points were around
it. These changes address the first part of its plan. Tested on amd64 with
Docker 29.9 and Compose 5.7, on an image built from this tree
(`pihole-hardened:rt`) and the published `2026.11.0-h5`.

**Image (`scripts/patch-upstream.sh`, three more changes)**

| Change | Test | Result |
|---|---|---|
| The password from the secret file is stored as a hash, not exported to FTL and crond | Smoke test reads `/proc/<pid>/environ` of FTL (as `pihole`) and crond (as root) | Patched image: absent. `2026.11.0-h5`: the smoke test **fails** ("the password is in the environment of pihole-FTL") |
| | Existing data from `-h5`, then the patched image | Login with the same password works; log shows "Password already set in config file" |
| | Password changed in the running container, then a restart | The secret file's password is valid again; the changed one is not |
| The daily update checker runs as `pihole` | Smoke test: every root cron job except logrotate goes through `setpriv`; the checker run as crond runs it writes `/etc/pihole/versions` as `pihole` | Pass |
| Log rotation switches to `pihole` (`su pihole pihole`) | Smoke test: the line is present; after rotation nothing in `/var/log/pihole` belongs to root | Pass |
| | DAC_OVERRIDE dropped as well, to see whether rotation was its only use | Container stops after 30 s (`start.sh` cannot read `FTL.log`), so it stays; the compose comment now gives that reason |
| All three | `scripts/smoke-test.sh pihole-hardened:rt` | **PASS**, 13 checks |
| All three | Functional parity lab against `pihole/pihole:2026.11.0` | **PASS**: core 40/40, 40/40 identical to the official image, posture 7/7, variants 9/9 (14 min) |

**Updates on the Pi (`deploy/update.sh`)**, tested with a local registry
holding the old release, a new one and a deliberately broken one (the new one
with an unreachable upstream baked in: healthy, but nothing external
resolves), and a stub standing in for `verify-release.sh`:

| Case | Result |
|---|---|
| Latest release is what runs | "up to date", exit 0 |
| New release built minutes ago | Not installed: "0 h old; it will be installed once it is 48 h old" |
| Older release offered as latest | Refused, exit 1 |
| New release, 3 days old | Teleporter backup saved, switched, "healthy; external names resolve and the API answers"; notification received |
| Broken release | Healthy, but none of the check names resolves: rolled back in 228 s, previous release healthy, `SKIP_DIGEST` recorded, exit 1 |
| The broken release is still latest the next night | Not tried again, exit 0 |
| Running Pi-hole cannot resolve (upstream down) when a release is due | Not updated: "a network or upstream DNS problem, not a release problem", exit 1 |
| `HEALTHCHECK_URL` | Pinged after a successful run, `/fail` after a failed one |
| `--notify-failure` (the `OnFailure=` unit) | Message posted to `NOTIFY_URL` |

`scripts/verify-release.sh` now also prints the signed build time, which the
soak time is measured from.

**Installer (`deploy/install.sh`)**, with a stand-in for `cosign` as before:

| Case | Result |
|---|---|
| Fresh, `--listen <host address> --soak-hours 24 --notify <url>` | Ports published on that address only (`docker port`), settings in `.env`, test notification received |
| Run again with no options | Settings kept; `update.sh` (soak bypassed for a deliberate run) "up to date"; ports unchanged |
| Run again with `--listen all` | Listen file and `COMPOSE_FILE` removed; ports on `0.0.0.0`; the installer warns that DNS listens on every interface |
| Existing official container with data and password elsewhere, `--listen` | Replaced; custom DNS record and old password still valid; ports on the given address |

**Pipeline**

| Change | Test | Result |
|---|---|---|
| `renovate.json`: Pi-hole and action updates no longer automerge; minimum ages 3 and 7 days; actions grouped weekly | `renovate-config-validator --strict` (Renovate 41) | Valid |
| `scripts/check-upstream-versions.sh` | Real pins; a pin set one FTL release back; a pin file with shell metacharacters | Pi-hole pins current; Trivy (0.69.3 vs v0.77.0) and ORAS (1.3.6 vs v1.4.0) newer; FTL flagged when behind; the bad file refused (exit 2) |
| `upstream-watch.yml` | The job's script with a stand-in for `gh` | Opens the issue; edits it and comments when the list changes; closes it when everything is current |
| Workflows | actionlint, zizmor (pedantic, offline) | Clean |

Changed from the plan: `oom_score_adj: -500` is not in the compose files. A
negative value made the container fail to start here ("failed to update
/proc/self/oom_score_adj: Permission denied"), as it does under rootless or
nested Docker. The compose files now explain how to protect Pi-hole by giving
the other containers on the host a positive value instead.

Not tested: the systemd timer drop-in from `--update-time` and the
`OnFailure=` hook under real systemd (`systemd-analyze verify` passes on the
units); real signature verification (Sigstore is unreachable from the test
host); ARM; Renovate itself, which is still not installed on the repository.
