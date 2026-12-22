# pihole-hardened

A hardened rebuild of the official [Pi-hole Docker image](https://github.com/pi-hole/docker-pi-hole) for Raspberry Pi (arm64, armv7) and amd64. GitHub Actions builds, tests, signs and publishes it with no manual steps, and each release ships with a compliance bundle: SBOMs, vulnerability reports, VEX, SLSA provenance and lab test results.

It stays close to upstream on purpose. It starts from the same Alpine base image, with its packages upgraded at build time, and uses unmodified FTL, Core and Web releases. Upstream's startup scripts are used with three small changes made at build (`scripts/patch-upstream.sh`; see *Root-run jobs* and *Runtime privileges* below); nothing else in Pi-hole's code is changed. The hardening comes from what's removed, how the container runs, and how the image is delivered.

## What's different from the official image

| | Official `pihole/pihole` | This image |
|---|---|---|
| Build inputs | Latest FTL, Core, Web and PADD fetched at build time | Exact versions pinned in `upstream.env`; FTL binary checked against its published checksum and, before each release, against the copy inside the official image; every release records what each tag resolved to, and the next release refuses to ship if a tag moved |
| Contents | Includes git, binutils, wget, unzip, bash-completion, PADD and apk; repository metadata in the web root | Those tools and the package manager removed (a small stand-in answers the version queries Pi-hole makes to git; `ADDITIONAL_PACKAGES` is not supported); base packages upgraded at build; `tini` added as PID 1; `.github`, `.devcontainer`, `package-lock.json` and other repository files removed from the web root (FTL serves them before login) |
| setuid/setgid binaries | 7 | 0 |
| Root-run jobs | Root's shell opens files in directories owned by the unprivileged `pihole` user (weekly gravity job, list file at start); the daily update checker and log rotation run as root | `scripts/patch-upstream.sh` changes them at build: the gravity job and the update checker run as `pihole`, log rotation switches to `pihole`, and the list file is created with `noclobber`; the smoke test plants symlinks and fails if root writes through them |
| Runtime privileges (as deployed) | Docker's 14 default capabilities; NTP server on 123/udp; admin password usually in the environment | 7 capabilities, `no-new-privileges`; FTL runs as a dedicated UID with no effective capabilities; NTP off; admin password from a Docker secret, stored as a hash without ever appearing in a process environment or on a command line (upstream keeps it in cleartext in the environment of FTL and every cron job); login sessions not kept on disk |
| Delivery | Tags on Docker Hub and GHCR | Signed index on GHCR and, optionally, the identical index on Docker Hub with its signatures and attestations; deployed by digest after verification |

The *Runtime privileges* row describes the image run with `deploy/docker-compose.yml`. The image does not enforce those settings by itself: run it with Docker's defaults and it has upstream's runtime privileges.

Measured on 2026-11-19 against upstream 2026.11.0 (amd64; vulnerability counts change with the scanner database, so each release carries its own report):

| | Official | Hardened |
|---|---|---|
| Known vulnerabilities (Trivy) | 11 (all MEDIUM, all fixable) | 0 |
| OS packages | 94 | 83 |
| Image size (uncompressed, amd64) | 147 MB | 118 MB |
| Functional tests (lab, 40 checks) | 40/40 | 40/40, identical results |

Full test record: [docs/verification/VERIFICATION.md](docs/verification/VERIFICATION.md). Security review of this repository's own code and configuration: [2026-11-08](docs/verification/SECURITY-REVIEW-2026-11-08.md). Two later reviews (2026-11-19: re-validation of the upstream findings and a second pass; 2026-11-20: web interface after login, DNS/DHCP/NTP under attack, fuzzing, embedded libraries, dynamic scanners) contain findings in Pi-hole itself that were reported to the Pi-hole project privately. They will be published here once upstream has released fixes; until then VERIFICATION.md summarizes what they tested and what changed in this image.

## Deploy on a Raspberry Pi

One command sets everything up:

```sh
sudo bash -c "$(curl -fsSL https://github.com/benheise/pihole-hardened/releases/latest/download/install.sh)"
```

That runs a script from the internet as root. It is the installer of the latest release, not whatever is on `main`: a release cannot be changed after it is published, and its installer is listed in the release's signed checksum file. To read it first, and to check that signature yourself (needs `cosign`), do the same in steps:

```sh
base=https://github.com/benheise/pihole-hardened/releases/latest/download
curl -fsSLO $base/install.sh -O $base/SHA256SUMS -O $base/SHA256SUMS.sigstore.json
cosign verify-blob --bundle SHA256SUMS.sigstore.json \
  --certificate-identity https://github.com/benheise/pihole-hardened/.github/workflows/release.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS    # install.sh: OK
less install.sh
sudo bash install.sh
```

From a clone of this repository it is `sudo bash deploy/install.sh`. To answer every question with its default, append `install.sh --yes` to the one-line form, or `--yes` to the others.

The one-line form downloads the whole script before running any of it, and runs nothing if the download fails. The shorter `curl ... | sudo bash` also works, but bash then executes the script while it is still arriving, so a dropped connection can run part of it.

`deploy/install.sh` asks before each change it makes outside `/opt/pihole`. It:

- checks the machine's own DNS and port 53, and offers to fix a machine that uses itself as its DNS server or has systemd-resolved's stub listener on the port;
- installs what is missing: `curl`, `jq`, `openssl`, `iproute2`, Docker with the compose plugin, and `cosign` (a pinned version, checked against hashes written into the installer);
- puts the compose file, `update.sh` and `verify-release.sh` in `/opt/pihole` (run without a clone, it takes them from the latest release and checks each against the release's signed checksum list first), generates the admin password file, and writes the machine's time zone to `docker-compose.override.yml`;
- checks that the image can be pulled, and offers a registry login if the GHCR package is still private (`docs/SETUP.md` step 5);
- asks whether DNS should be published only on the machine's LAN address (recommended once the address is fixed) or on every interface;
- verifies the signed release, pulls it, starts Pi-hole and waits until it is healthy;
- installs the nightly update timer and, with `--notify`, failure notifications.

If a container named `pihole` already runs on the machine (a Portainer stack, or the official image), the installer replaces it and takes over its data folder and password. The old container is removed only after the new one is healthy, and is put back if it is not. Run with `--yes` to accept every default without questions; `--help` lists the options. Running it again is safe: it keeps the password, the data and the override file.

Afterwards `sudo /opt/pihole/update.sh` updates by hand, and local changes (ports, DHCP, extra settings) belong in `/opt/pihole/docker-compose.override.yml`, which updates never overwrite.

Options worth setting (`--help` lists all of them):

| Option | What it does |
|---|---|
| `--listen 192.168.1.3` | Publish DNS on that address only. Docker otherwise publishes port 53 on every interface, IPv6 included, ahead of ufw's rules, and Pi-hole answers whoever reaches it. Needs a fixed address or a DHCP reservation. |
| `--notify https://ntfy.sh/<topic>` | A message after every update and every failed update. Any URL that accepts a plain-text POST works (ntfy, Gotify with its token in the URL). |
| `--healthcheck https://hc-ping.com/<uuid>` | A dead-man's switch: pinged after each run, so you also hear about it when updates stop running at all. |
| `--soak-hours 48` | Install a release only once it is this old (default 48). |
| `--update-time 04:30` | When the nightly check runs. |

<details>
<summary>Manual setup, if you prefer to do each step yourself</summary>

Prerequisites on the Pi: Docker with Compose v2, plus `cosign` 3.x, `curl` and `jq`. Port 53 must be free; on Debian or Ubuntu hosts, set `DNSStubListener=no` in `/etc/systemd/resolved.conf`. The machine must not depend on its own Pi-hole for DNS, or the first image pull fails.

```sh
sudo mkdir -p /opt/pihole && cd /opt/pihole
# copy deploy/docker-compose.yml, deploy/update.sh and scripts/verify-release.sh here
openssl rand -base64 24 | sudo tee webpassword >/dev/null   # admin password, mounted as a Docker secret
sudo chmod 600 webpassword
sudo REPO=benheise/pihole-hardened ./update.sh   # verifies the latest release, writes .env, starts Pi-hole
```

To update automatically, install `deploy/pihole-update.service` and `deploy/pihole-update.timer`: set `REPO=` in the service, then run `systemctl enable --now pihole-update.timer`.

</details>

**Quick start with one file.** [deploy/docker-compose.dockerhub.yml](deploy/docker-compose.dockerhub.yml) is self-contained and carries the same hardening: copy that one file to the host as `docker-compose.yml`, write the `webpassword` file as above, and run `docker compose up -d`. It pulls `ghcr.io/benheise/pihole-hardened:latest`, which trusts the registry and the tag and updates only when you run `docker compose pull`. The installer and `update.sh` verify signatures and pin the digest instead. **There is no Docker Hub copy of this image unless a release says so:** the pipeline can publish one (`docs/SETUP.md`, step 7), and a release that has one lists it under `mirrors` in its signed `image-digests.json`. A `pihole-hardened` image on Docker Hub that no release lists is not from this project. To pull a listed copy with the same verification, set `IMAGE_REPO=docker.io/<namespace>/pihole-hardened` for `update.sh` (in `pihole-update.service` for the timer).

**How updates behave.** The timer runs `update.sh` every night at about 04:30. Each run verifies the newest release (signature, checksums, attestations) and:

- installs it only once it is `MIN_RELEASE_AGE_HOURS` old (48 by default; `sudo MIN_RELEASE_AGE_HOURS=0 /opt/pihole/update.sh` installs an urgent fix at once). The delay is the time you have to notice an unexpected release, from a compromised account or upstream, before it reaches the Pi;
- refuses to move to an older release than the one running (`ALLOW_DOWNGRADE=1` overrides), since a re-published old release would still carry valid signatures;
- skips the update when the running Pi-hole can't resolve external names either, so an outage upstream isn't blamed on a release;
- saves a Teleporter backup of the settings to `/opt/pihole/backups` (the newest five are kept);
- after the switch, requires the container to be healthy, to resolve external names and to answer its API within a few minutes. The image's own health check only resolves `pi.hole`, which Pi-hole answers by itself even when nothing else resolves. If any check fails, the previous release comes back and the failed one is recorded as `SKIP_DIGEST` in `.env`, so it isn't retried every night;
- finishes a switch that was cut short (power loss, reboot) on the next run: the new release gets its checks then, and is rolled back if it fails them;
- keeps the image of the release it just left (`PREVIOUS_IMAGE` in `.env`), so going back by hand needs no download, and removes only the one before that. Other images on the machine are not touched.

Two things it reports without stopping (in its log, and to `--notify`):

- **The newest release is more than 21 days old** (`MAX_RELEASE_AGE_DAYS`). Releases are rebuilt weekly, so that means the pipeline has stopped and "up to date" no longer means patched.
- **The newest release ships a different `update.sh` or `verify-release.sh` than the ones installed.** They are never replaced automatically: scripts that run as root on the Pi change only when you re-run the installer, which keeps settings, data and password.

DNS is unavailable for a few seconds during a switch, and for a few minutes if a release fails its checks.

**Two Pi-holes.** With two machines, the network keeps DNS through every update and through a failed release. Install on both and have the router hand out both addresses. Give them different soak times so one is the canary, for example `--soak-hours 24` on the first and `--soak-hours 72` on the second. A release that fails on the first one is reported (with `--notify`) two days before the second would install it.

DHCP needs extra capabilities and host networking; see the comments at the end of `deploy/docker-compose.yml`.

**Portainer.** The simplest route is the installer: it replaces an existing Portainer stack's container, keeps its data and password, and the nightly timer then handles updates; delete the stack in Portainer afterwards. To keep managing Pi-hole as a Portainer stack instead, the pasted compose file needs three changes, because a stack in Portainer's web editor has no folder of its own: replace `./webpassword` and `./etc-pihole` with absolute paths that exist on the Docker host, and replace the whole `image:` value with `ghcr.io/benheise/pihole-hardened@sha256:...` (or set `PIHOLE_IMAGE` under the stack's environment variables). `update.sh` does not manage a Portainer stack; update it by changing the digest after running `scripts/verify-release.sh`.

**What the installer trusts.** The Pi-hole image is verified before anything is started: signature, signed checksum manifest and attestations. Run from the one-line command, the installer is the latest release's, and it checks the release's signed checksum list and each deployment file against it before installing any of them; you can check the installer itself the same way before running it (above). What remains trusted on first use: `cosign` is downloaded from its GitHub release and must match hashes written into the installer (they were checked against Sigstore's own signatures on those binaries when the version was pinned); Docker, when missing, is installed by Docker's own script from `get.docker.com`; and GitHub, which serves the release. If that is more trust than you want to extend, install Docker and cosign from sources you have verified and run the installer from a clone you have reviewed; it only installs what is missing. A registry token entered for a private package is stored in `/opt/pihole/.docker`, readable by root only.

## Verify a release yourself

```sh
scripts/verify-release.sh benheise/pihole-hardened latest
```

This checks the signed checksum manifest, the image signature, and the SBOM, vulnerability and VEX attestations on every platform. If `gh` is installed and logged in, it also checks SLSA provenance. Manual commands are in each release's `VERIFY.md`.

## How the pipeline works

```
Renovate PR (upstream bump, base digest, action SHA) ─ or ─ upstream-watch issue (daily)
  └─ ci.yml: lint, package drift check, build + smoke test on amd64 and arm64, vulnerability gate
       └─ merge to main: reviewed by a person (Alpine refreshes merge automatically)
            └─ release.yml (also weekly, to pick up Alpine fixes)
                 ├─ build.yml (reusable): amd64, arm64 native; armv7 emulated
                 │    └─ one index → SLSA provenance + keyless signature
                 ├─ scan × 3 platforms: Trivy + Grype gates → signed SBOM, vuln, VEX attestations
                 │    └─ embedded libraries scanned from the SBOM (reported, not a gate)
                 ├─ lab × 2 (amd64, arm64): official vs. hardened image, same tests;
                 │    └─ FTL binary identical to the one in the official image
                 └─ publish: upstream drift gate → GHCR tags (+ identical signed copy on
                      Docker Hub, if configured) → compliance bundle and deployment files,
                      signed SHA256SUMS, release
                 (any failure: nothing is published; an issue is opened)
```

The release workflow runs on every change to `main` that touches the image, pins, scripts, lab, workflows or `deploy/`, and every Monday. Changes to documentation alone do not start a release.

Some things are deliberately left to a person, each through a reviewed pull request:

- **Merging Pi-hole and GitHub Actions updates.** A merge produces a release signed with this repository's identity, and the Pis install it on their own. The signature proves the image was built by this pipeline from `main`, not that anyone looked at what went in. Automerging these would carry a compromised upstream release or a moved action tag to every Pi with nobody looking. Pi-hole releases come about monthly; action updates arrive as one grouped pull request a week.
- **Adding a VEX statement** to accept a vulnerability that doesn't apply.
- **Updating the pinned Trivy and ORAS download hashes** when a new version is proposed.
- **Updating `vex/EMBEDDED-TRIAGE.md`** when a release reports a CVE in an embedded library that isn't triaged yet.

`upstream-watch.yml` runs every day and keeps an issue open while any of these is true: Pi-hole, Trivy, ORAS or cosign has a release newer than the pins; the newest release is more than nine days old (the weekly run did not start, or GitHub switched the schedule off); the image name the one-file quick start pulls does not serve the newest release. It also re-enables the scheduled workflows on every run, because GitHub disables them after 60 days without repository activity. It works without Renovate. Its logic is in `scripts/upstream-watch.sh`, so it can be run and tested outside GitHub.

## What each release contains

| File | Purpose |
|---|---|
| `image-digests.json` | Index and per-platform digests, upstream versions with the commits and FTL hashes they resolved to, source commit |
| `build-inputs-*.txt` | The build's own record of every upstream input, copied out of the image |
| `sbom-*.spdx.json`, `sbom-*.cdx.json` | SBOMs (SPDX and CycloneDX), one per platform: Alpine packages, the Pi-hole components, the libraries compiled into `pihole-FTL` and the JavaScript bundled with the web interface |
| `vulnerabilities-*` | Trivy JSON and SARIF, Grype JSON, per platform; `vulnerabilities-embedded-*` are the informational scans of the embedded libraries |
| `vulnerability-report.md` | Human-readable summary, including known CVEs in the embedded libraries and what each means here |
| `vex.openvex.json` | Exploitability statements applied to the gating scan |
| `provenance.sigstore.jsonl` | SLSA build provenance (Sigstore bundle) |
| `lab-report-*.md` | Functional parity lab results, amd64 and arm64 |
| `licenses.csv` | Component license inventory |
| `control-mapping.md` | CMMC Level 1, NIST SP 800-190, SSDF and SLSA mapping |
| `RELEASE-NOTES.md` | The release description: digest, upstream versions, scan and lab summary |
| `install.sh`, `update.sh`, `verify-release.sh`, `docker-compose.yml`, `pihole-update.*` | The deployment files as of this release, covered by the signed checksums like everything else |
| `VERIFY.md`, `SHA256SUMS`, `SHA256SUMS.sigstore.json` | Verification instructions and signed checksums |

These are evidence for an assessment, not a compliance determination. This system is not authorized for CUI.

## Repository layout

```
Dockerfile             hardened image (multi-stage, pinned inputs)
upstream.env           upstream versions and tool pins (Renovate-managed)
.github/workflows/     ci, build (reusable), release, upstream-watch, scorecard
scripts/               scanning, SBOM completion, smoke test, package and tag drift, FTL second-channel check, daily watch, bundle, Docker Hub copy, verification
lab/                   functional parity lab (lab/LAB-PLAN.md); security test scripts (lab/security/)
deploy/                installer, compose files (by digest for the installer, by tag in one file), update script, systemd units
compliance/            control mapping
vex/                   OpenVEX statements; triage of CVEs in embedded libraries
docs/                  setup walkthrough (SETUP.md); test record, lab reports and security reviews (verification/)
SECURITY.md            how to report a vulnerability
```

Setting up your own copy of this pipeline: [docs/SETUP.md](docs/SETUP.md). Publishing to Docker Hub as well is step 7 there; it is off until you set one repository variable.

## Running the lab

```sh
lab/run-lab.sh            # about 15 minutes; writes lab/results/LAB-REPORT.md
```

The lab runs the official image and this image side by side on an isolated network, with a local DNS zone and blocklists, and compares 40 functional checks, 7 runtime posture checks and 9 deployment scenarios. Details: [lab/LAB-PLAN.md](lab/LAB-PLAN.md).

## License

EUPL-1.2, the same licence as Pi-hole. See [LICENSE](LICENSE). Pi-hole is a registered trademark of Pi-hole LLC. This project is not affiliated with or endorsed by Pi-hole.
