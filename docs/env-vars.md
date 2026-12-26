# Env-var reference

Single-table inventory of every environment variable the stack reads.
Each row points at the canonical consumer (compose, entrypoint, installer
template, or one of the bundled scripts) and notes whether the name
overlaps with naming conventions other webtrees Docker stacks use.

The full hand-roll docblocks live in [`.env.dist`](../.env.dist); this
file is the at-a-glance map, not the source of truth.

**Scope.** Variables the official `php:*-fpm-alpine` and `nginx:*-alpine`
base images inject (`PHP_INI_DIR`, `NGINX_VERSION`, etc.) are not in
this table — they are upstream-image plumbing, not knobs this repo
asks operators to set. The entrypoint reads `PHP_INI_DIR` to locate
the bundled ini fragment but doesn't expect operators to override it.

CI-only provenance build args (`BUILD_DATE`, `VCS_REF` — injected by
`compose.development.yaml`'s build block and the GitHub Actions
workflow into the Dockerfile's OCI labels) are also out of scope for
the same reason.

## First-boot-only semantics

A subset of the runtime variables is consumed only on the first
container start, when `setup_webtrees_bootstrap` (in
`rootfs/docker-entrypoint.sh`) writes `config.ini.php` and creates the
admin user. Once written, the entrypoint drops a marker file
(`/var/www/html/.webtrees-bootstrapped`) and short-circuits the
bootstrap on every subsequent start — editing the matching `.env`
value and restarting the container has **no effect** on the running
stack. Rows tagged `(first-boot only)` below carry this semantic.
With an external database the health check of phpfpm reads
`MARIADB_HOST` and `MARIADB_PORT` as well until `config.ini.php` exists.

To re-apply a first-boot-only variable, the operator must wipe the
marker so the bootstrap re-runs:

```bash
docker compose exec phpfpm rm /var/www/html/.webtrees-bootstrapped
docker compose up -d --force-recreate phpfpm
```

After a marker wipe, the *DB / table-prefix / rewrite-urls* settings
re-render in `config.ini.php` from the current `.env`. The accounts
depend on `WT_ADMIN_USER`:

- An existing admin of that name keeps password, email and real name.
- An account that a broken first start left behind is completed and
  becomes admin. An account counts as such when it has the password
  `WT_ADMIN_PASSWORD` and its stored settings are only those that
  `user --create` writes. A sign-in, a registration, a role in a tree
  and a withdrawn approval all rule it out. An unused account that you
  made with `user --create` fits as well.
- Any other account of that name stops the container start with an
  error.
- A name that no account has adds a further admin. It needs a
  `WT_ADMIN_EMAIL` that no account uses, otherwise the start stops
  with an error.

An installation that an early image set up without a browser can lack
the default rows of webtrees. The next container start adds them and
needs no marker wipe. A tree copies the default privacy rules when it is
created, so a tree from before that start stays without the rules for
`SSN`, `SOUR`, `REPO`, `SUBM` and `SUBN`. When a tree has no rule for
`SSN`, the start that adds the rows asks in the container log to check
the trees. Open the privacy page of each tree in the control panel and
add the rules that you want.
After a marker wipe with `WT_ADMIN_USER` set, the log does not ask, so
check the trees yourself.

`ENFORCE_HTTPS` is the only env var in this table that re-applies on
every container start (the entrypoint truncates / restores
`/etc/nginx/includes/enforce-https.conf` based on the value each
boot), so it does not carry the first-boot tag.

## Runtime variables (compose-substituted or entrypoint-consumed)

| Variable | Default / fallback | Consumer | Purpose |
|---|---|---|---|
| `WEBTREES_VERSION` | image build-arg, no runtime fallback | `compose.yaml`, `Dockerfile`, `rootfs/docker-entrypoint.sh` | Pins the webtrees release the image bundles; the entrypoint also reads it for the AUTO_SEED state machine. |
| `PHP_VERSION` | image build-arg, no runtime fallback | `compose.yaml`, `Dockerfile` | Selects the `php:X.Y-fpm-alpine` base image. |
| `WEBTREES_NGINX_VERSION` | image build-arg, no runtime fallback | `compose.yaml`, `Dockerfile` | Selects the prebuilt nginx image tag (`<base>-r<config-revision>`). |
| `DOCKER_SERVER` | `ghcr.io/magicsunday` | `compose.yaml`, `compose.development.yaml`, `Dockerfile` | Registry namespace for all `${DOCKER_SERVER}/webtrees-*` image pulls. |
| `ENVIRONMENT` | entrypoint defaults to `production` if unset | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Selects the PHP ini bundle (`development` / `production`). |
| `ENFORCE_HTTPS` | entrypoint defaults to disabled if unset | `compose.yaml`, `rootfs/docker-entrypoint.sh`, `rootfs/etc/nginx/...` | Case-insensitive `TRUE` enables the nginx HTTP→HTTPS redirect. See `docs/customizing.md` → *HTTPS trust gate* for which proxies are allowed to flip the redirect off via `X-Forwarded-Proto`. |
| `NGINX_TRUSTED_PROXIES` | empty (only the baked default CIDRs are trusted) | `compose.yaml`, `rootfs/docker-entrypoint.d/35-trust-proxy-extra.sh`, `rootfs/etc/nginx/includes/trust-proxy-extra.conf` | Comma-separated CIDR list extending the X-Forwarded-Proto trust gate; the entrypoint rewrites `trust-proxy-extra.conf` on every container start. Wildcards (`*/0`) and characters outside the CIDR alphabet are refused. See `docs/customizing.md` → *HTTPS trust gate*. |
| `APP_PORT` | compose default `28080` (in `compose.publish.yaml`); installer wizard default lives in `installer/webtrees_installer/flow.py` | `compose.publish.yaml` | Host port nginx binds when the publish overlay is active. The 28k range stays out of the 80/8080 drive-by-scan band. |
| `PMA_PORT` | compose default `50011` (in `compose.development.yaml`) | `compose.development.yaml` | Host port the phpMyAdmin overlay binds (dev-mode only). `compose.pma.yaml` only sets an in-container `PMA_PORT` for phpMyAdmin to use as the DB port; that's a different knob. |
| `MARIADB_HOST` | compose substitution defaults to `db` (the bundled service) | `compose.yaml`, `compose.external.yaml`, `compose.pma.yaml`, `rootfs/docker-entrypoint.sh` | DB hostname (first-boot only); also overloaded as the external Docker network name when `compose.external.yaml` is in the chain. |
| `MARIADB_PORT` | compose default `3306` | `compose.yaml`, `compose.external.yaml`, `compose.pma.yaml`, `rootfs/docker-entrypoint.sh` | DB port (first-boot only). |
| `MARIADB_DATABASE` | `webtrees` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | DB name (first-boot only). |
| `MARIADB_USER` | `webtrees` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | App DB user (first-boot only). |
| `MARIADB_PASSWORD` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` | App DB password (first-boot only). Plaintext source; combine with `MARIADB_PASSWORD_FILE` for file-backed secrets. |
| `MARIADB_PASSWORD_FILE` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` (`*_FILE` expansion) | Docker-secrets-style path to a file whose content becomes `MARIADB_PASSWORD` (first-boot only). |
| `MARIADB_ROOT_PASSWORD` | none | `compose.yaml` | Root password for the bundled MariaDB container; required for the `db` service to start. |
| `MARIADB_ROOT_PASSWORD_FILE` | none | `compose.yaml` (bundled MariaDB image) | Docker-secrets-style path to a file whose content becomes `MARIADB_ROOT_PASSWORD`. Preferred over the plaintext form when the operator drives secrets via compose `secrets:` blocks. |
| `SQLITE_DBNAME` | unset | `compose.yaml` (rendered when `--db sqlite`), `rootfs/docker-entrypoint.sh` | Basename of the SQLite database webtrees should use (`webtrees` by default). NOT a path — webtrees' `DB::connect` resolves it to `data/<value>.sqlite` under its own `ROOT_DIR`, which the image redirects to `/var/www/html/data/` via a symlink. The resolved on-disk path is therefore `/var/www/html/data/<SQLITE_DBNAME>.sqlite`, inside the `app` volume. When this variable is present the entrypoint switches `config.ini.php` to `dbtype = sqlite` and ignores the `MARIADB_*` variables. Mutually exclusive with the MariaDB / external-db paths — `--db sqlite` is the wizard-side switch that activates it. |
| `WT_SMTP_HOST` | none (entrypoint skips site_setting write) | `compose.yaml`, `rootfs/docker-entrypoint.sh` | SMTP relay hostname for webtrees' built-in SMTP transport (Symfony Mailer). Needs webtrees 2.2 or later, a 2.1 container stops with an error. Drives `SMTP_HOST` + flips `SMTP_ACTIVE=external` in the `site_setting` table. Handles auth + STARTTLS + connection pooling. Unset leaves existing site_setting rows untouched (operators who configured via the Control panel UI keep their config). |
| `WT_SMTP_PORT` | none → site_setting omitted | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Numeric SMTP port. Common values: 25 (plaintext / opportunistic STARTTLS), 465 (SMTPS), 587 (submission with STARTTLS). The container refuses to start on a value outside of 1 to 65535. |
| `WT_SMTP_HELO` | container hostname | `compose.yaml`, `rootfs/docker-entrypoint.sh` | HELO/EHLO identity sent to the relay. Set when the relay enforces strict-HELO policy. |
| `WT_SMTP_FROM_NAME` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Visible-name portion of the From: header webtrees sets on outgoing mail (e.g. `"webtrees genealogy"`). |
| `WT_SMTP_AUTH_USER` | none → SMTP_AUTH=0 in site_setting | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Username for SMTP auth. Setting this auto-flips `SMTP_AUTH=1` in the database; clearing it sets `SMTP_AUTH=0` so an old auth config from a previous boot doesn't survive against a new auth-less relay. |
| `WT_SMTP_AUTH_PASSWORD` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Plaintext SMTP password — prefer `WT_SMTP_AUTH_PASSWORD_FILE` for the Docker-secrets pattern. |
| `WT_SMTP_AUTH_PASSWORD_FILE` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` (`*_FILE` expansion) | Docker-secrets-style path to a file whose content becomes `WT_SMTP_AUTH_PASSWORD`. |
| `WT_SMTP_SSL` | `none` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Transport encryption: `ssl` (SMTPS / implicit TLS on 465), `tls` (STARTTLS on 587), or `none` (cleartext — not for credentialed relays). Webtrees compares strictly to `ssl`; anything else falls through to STARTTLS-if-available. |
| `PHP_MAX_EXECUTION_TIME` | entrypoint default `30` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | PHP ini setting. |
| `PHP_MEMORY_LIMIT` | entrypoint default `128M` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | PHP ini setting. The wizard ships `256M`. |
| `PHP_MAX_INPUT_VARS` | entrypoint default `1000` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | PHP ini setting. |
| `PHP_UPLOAD_MAX_FILESIZE` | bundled php.ini value | `compose.yaml`, `rootfs/docker-entrypoint.sh` | PHP ini setting. The wizard ships `128M`. |
| `PHP_POST_MAX_SIZE` | bundled php.ini value | `compose.yaml`, `rootfs/docker-entrypoint.sh` | PHP ini setting. The wizard ships `128M`. |
| `UPLOAD_LIMIT` | `.env.dist` ships `32M`; phpMyAdmin's own default applies when unset | `compose.pma.yaml` | phpMyAdmin's max SQL-file upload size. |
| `WEBTREES_TABLE_PREFIX` | entrypoint default `wt_` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | DB table prefix (first-boot only). Translates to webtrees' `tblpfx` config-ini key (different spelling, identical meaning). |
| `WEBTREES_REWRITE_URLS` | `.env.dist` ships `0`; the production installer renders `1`/`0` from `--pretty-urls` | `scripts/configuration` (dev install path), `rootfs/docker-entrypoint.sh` (production headless bootstrap, forwards `--rewrite-urls` / `--no-rewrite-urls` to webtrees' `config-ini` CLI) | URL-rewrite toggle (first-boot only). Both paths write the value into `config.ini.php`'s `rewrite_urls=` so tree pages serve as `/tree/.../individual/...` rather than `?route=...`. |
| `WEBTREES_BASE_URL` | unset; the production installer renders it in Traefik mode from `--domain` and the HTTPS setting, in standalone mode from `--base-url` | `rootfs/docker-entrypoint.sh` (production headless bootstrap, forwards `--base-url` to webtrees' `config-ini` CLI) | Public base URL (first-boot only), `http://` or `https://` without whitespace, anything else stops the bootstrap. It lands in `config.ini.php`'s `base_url=`, which webtrees uses for absolute links such as those in mails. Without `--base-url` the standalone installer mode leaves it unset because it only knows a host port. |
| `WEBTREES_AUTO_SEED` | `compose.yaml` sets `true`; `compose.development.yaml` overrides to `false` | `rootfs/docker-entrypoint.sh` | Triggers the first-run seed of `/var/www/html` from the bundled webtrees-dist. The wizard pins the value via the chosen compose chain. |
| `WT_ADMIN_USER` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Headless admin bootstrap: username (first-boot only). Needs webtrees 2.2 or later, a 2.1 container stops with an error. Consumed only by this stack's `setup_webtrees_bootstrap` entrypoint step, which feeds the value to webtrees' upstream `php index.php user --create` CLI. |
| `WT_ADMIN_PASSWORD` | none — prefer `WT_ADMIN_PASSWORD_FILE` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Headless admin bootstrap: password (first-boot only, same lineage as `WT_ADMIN_USER`). |
| `WT_ADMIN_PASSWORD_FILE` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` (`*_FILE` expansion) | Docker-secrets-style path to a file whose content becomes `WT_ADMIN_PASSWORD` (first-boot only). |
| `WT_ADMIN_EMAIL` | `admin@example.org` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Headless admin bootstrap: email (first-boot only). |
| `WT_ADMIN_REAL_NAME` | derived from `WT_ADMIN_USER` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Headless admin bootstrap: display name (first-boot only). |
| `COMPOSE_FILE` | none | Docker Compose itself (chain selection) | The dev-mode wizard writes the desired overlay chain. The production wizard renders a single self-contained `compose.yaml` and leaves this empty. Same semantic as Compose's own variable. |
| `COMPOSE_PROJECT_NAME` | `webtrees` | Docker Compose itself, interpolated into `compose.development.yaml`, `compose.traefik.yaml`, `Make/application.mk`, `Make/docker.mk`, plus the `install` / `switch` launchers | Project name for container/volume naming. Same semantic as Compose's own variable. |

## Dev-only or buildbox-scope

| Variable | Default / fallback | Consumer | Purpose |
|---|---|---|---|
| `APP_DIR` | `./app` | buildbox-side scripts only (`scripts/*.sh`, `rootfs/opt/user-entrypoint.sh`) | Local checkout path the buildbox container mounts. Not consumed by the production stack. |
| `MEDIA_DIR` | `./persistent/media`, written as an absolute path by the dev-mode wizard | `compose.development.yaml`, `compose.external.yaml` | Host path for the media bind-mount. Wizard-rendered standalone production stacks use a named Docker volume instead. |
| `NGINX_CONFIG_REVISION` | `1` | `compose.development.yaml` build-arg | Bumped when nginx config under `rootfs/etc/nginx/` changes; production runtime pulls the prebuilt image and ignores this. |
| `DEV_DOMAIN` | none | `compose.traefik.yaml`, `scripts/configuration`, `switch` (launcher), `Make/application.mk` (display), `Make/docker.mk` (PROJECT_URL substitution) | Reverse-proxy hostname (Traefik) AND the dev-install's `base_url`. Name is historical — see "Naming notes" below. |
| `LOCAL_USER_ID` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` (UID remap on bind-mounts), `rootfs/opt/user-entrypoint.sh` (buildbox user creation), buildbox scripts | Operator UID. Remap fires whenever this is set; wizard-rendered production stacks typically leave it unset. |
| `LOCAL_USER_NAME` | none | `rootfs/opt/user-entrypoint.sh` (buildbox `useradd`), `Make/application.mk` (display) | Operator username. Buildbox-only. |
| `LOCAL_GROUP_ID` | `82` | `compose.yaml`, `rootfs/docker-entrypoint.sh`, `rootfs/opt/user-entrypoint.sh`, buildbox scripts | Operator GID, paired with `LOCAL_USER_ID`. |
| `LOCAL_GROUP_NAME` | `www-data` | `rootfs/opt/user-entrypoint.sh` (buildbox `groupadd`), `scripts/build/update-languages.sh` (setfacl), `Make/application.mk` (display) | Operator group name. Buildbox-only. |
| `USE_EXISTING_DB` | unset → scripts treat as `1` | `scripts/build/install-application.sh` | Dev-mode toggle: assume an already-initialised DB, write `config.ini.php` from `.env`. |
| `WORK_DIR` | `$PWD` host-side | `compose.development.yaml`, `installer/webtrees_installer/*`, `install` / `switch` launchers, `.github/workflows/build.yml` | Host cwd used as the bind-mount source. |
| `DEV_DB_ROOT_PASSWORD` | none | `install` / `switch` launchers, `installer/webtrees_installer/cli.py` | Password of the root user of the dev database for a run of the installer with `--non-interactive`. Unlike `--mariadb-root-password`, which wins if both are set, it does not show up in the process list of the host. The installer writes it to `.env` as `MARIADB_ROOT_PASSWORD`. |
| `DEV_DB_PASSWORD` | none | same as `DEV_DB_ROOT_PASSWORD` | Password of the application user of the dev database, with the same rules for `--mariadb-password` and `MARIADB_PASSWORD`. |
| `HOST_SSH_DIR` | `~/.ssh` | `compose.development.yaml`, `installer/webtrees_installer/dev_flow.py`, `install` launcher | SSH folder that the buildbox mounts read-only. The launcher passes the one of the caller, or `/dev/null` if there is none, and the dev-mode wizard stores the value in `.env`. Change it there if you create the folder later. |
| `HOST_GITCONFIG` | `~/.gitconfig` | same as `HOST_SSH_DIR` | Git configuration that the buildbox mounts read-only, with the same rules. |
| `HOST_LAN_IP` | auto-detected from the interface of the default route, then `hostname -I` (Linux), then `ipconfig getifaddr` for `en0` to `en9` (macOS); under WSL2 + Docker Desktop the Windows host's DHCP IPv4 is probed via `powershell.exe` (Get-NetIPAddress) since Docker Desktop publishes ports on the Windows network stack — empty under WSL2 without `powershell.exe` interop / remote-daemon (`DOCKER_HOST=ssh://...`) | `install` launcher (detection + `-e` pass-through), `installer/webtrees_installer/flow.py` (env read at `_print_banner`), `installer/webtrees_installer/_banner.py` (post-install banner LAN URL line, downstream display) | Host's primary LAN IPv4. Surfaced into the standalone+no-HTTPS post-install banner so an operator browsing from a different machine (WSL→NAS, SSH-into-server) sees a URL that resolves on the right host. Auto-detection filters out loopback, docker bridges (172.16/12), CGNAT/Tailscale (100.64/10), and link-local (169.254/16). **Set vs unset matters**: the launcher only runs auto-detection when `HOST_LAN_IP` is **unset** (not when it is set-to-empty). Any `export HOST_LAN_IP=<anything-including-empty>` in `.bashrc` / `.profile` / a wrapper script is treated as a deliberate opt-out — a failing `export HOST_LAN_IP="$(some-detect-cmd)"` in shell init silently suppresses LAN-URL detection. **Operator override** (`HOST_LAN_IP=<ip> ./install`): bypasses the WSL2/remote-daemon skip and the auto-detect block-list — the value is forwarded into the installer container after IPv4-shape **and** semantic re-validation (the same loopback/link-local/multicast/broadcast/docker-bridge/CGNAT block-list applies, so `HOST_LAN_IP=127.0.0.1` or `HOST_LAN_IP=172.17.0.1` still produces the localhost-only fallback). Setting an empty string forces the localhost-only fallback explicitly. |
| `BROWSER_PORT` | `3000` | `compose.development.yaml` | Host port the headless-Chrome CDP exposes for Playwright-from-host tests. |
| `WEBTREES_HELPER_IMAGE` | unset → `installer/webtrees_installer/_alpine.py::ALPINE_BASE_IMAGE` (canonical Alpine pin) | `installer/webtrees_installer/_alpine.py` (resolver), `installer/webtrees_installer/ports.py` (port probe), `installer/webtrees_installer/_volumes.py` (`_write_admin_password_secret`), `.github/actions/installer-run/action.yml`, `.github/workflows/build.yml` (`dev` + `demo` smoke cells), `install` launcher | Override image for the wizard's two short-lived helper `docker run` calls — the port-conflict probe and the admin-password pre-seed. The `install` launcher and the CI smoke matrix point this at the installer image (already pulled from GHCR), so neither has to pull `alpine:3.25` from Docker Hub for each install. The rendered compose.yaml `init` service is **not** covered — end users always see the canonical Alpine pin in their compose.yaml regardless. **Contract**: any override image must declare or accept `--entrypoint=true` (probe) / `--entrypoint=sh` (admin-seed); the call sites force the entrypoint explicitly so an image whose own ENTRYPOINT differs (e.g. the installer image's `python -m webtrees_installer`) still works. **Set vs unset**: `install` honours a pre-existing operator export (resolved with `${WEBTREES_HELPER_IMAGE:-$INSTALLER_IMAGE}` into a local variable, never mutating the caller's environment so a `readonly` shell init stays intact); GHA cells always pin to the installer image. **Empty string**: the launcher treats an explicitly-empty `WEBTREES_HELPER_IMAGE=""` the same as unset and resolves it to the (already-pulled) installer image — deliberately, so the launcher path never falls back to a fresh `alpine:3.25` pull. A bare `python -m webtrees_installer` run (no launcher) instead sees the empty string and falls back to the canonical Alpine pin via the resolver; the two entry points differ here by design because only the launcher knows it has a local image to reuse. |
| `INSTALLER_CIDFILE` | unset | `install` launcher | File that receives the ID of the installer container. `switch` sets it, so that it can stop an installer that is still running before it puts the old files back. |

## Naming notes

This section is the second half of [issue #36](https://github.com/magicsunday/webtrees-docker/issues/36) — for every name that overlaps with conventions other webtrees / general container stacks use, either confirm the semantics align or note the divergence so a migrating operator isn't caught by surprise.

* **`MARIADB_*` block** — aligned with the MariaDB official image's own envs (`MARIADB_USER`, `MARIADB_PASSWORD`, `MARIADB_DATABASE`, `MARIADB_ROOT_PASSWORD`). Webtrees itself reads DB settings from `config.ini.php` (`dbhost`, `dbuser`, `dbpass`, `dbname`); the entrypoint translates the `MARIADB_*` envs into those keys via `php index.php config-ini`. Operators migrating from stacks that talk to the MariaDB image directly keep their secret names.
* **`WT_ADMIN_*` block** — this stack's own spelling, not an upstream webtrees convention. The variables are consumed only by `setup_webtrees_bootstrap` in `rootfs/docker-entrypoint.sh`, which passes them to webtrees' `php index.php user --create` CLI. Operators migrating from stacks that talk to webtrees directly (via `config.ini.php` or the upstream HTTP setup wizard) won't have these names pre-existing.
* **`WEBTREES_TABLE_PREFIX`** — aligned with webtrees' `tblpfx` config-ini key (different spelling, identical meaning).
* **`ENFORCE_HTTPS`** — case-insensitive `TRUE` enables the nginx redirect, anything else disables. Compatible with the common pattern in nginx-fronted webtrees stacks.
* **`COMPOSE_FILE` / `COMPOSE_PROJECT_NAME`** — these ARE Docker Compose's own variables, used here for their stock semantics. No collision.
* **`PHP_*` block** — these end up in `php.ini` as the same-named directives. Aligned.
* **`LOCAL_USER_ID` / `LOCAL_GROUP_ID`** — *naming friction*. Many community-built container images use `PUID` / `PGID` for the host-UID-remap concept. This stack uses `LOCAL_USER_ID` / `LOCAL_GROUP_ID` instead; the semantics are the same (host UID/GID the in-container user gets remapped to) but the spelling differs. The toggle name is sticky now because it ships in every existing operator's `.env`; renaming requires a deprecation window across at least one minor release. Tracking: this remains the spelling; PUID/PGID will not be silently picked up.
* **`DEV_DOMAIN`** — *naming friction*. The historical name suggests "development", but the variable is also consumed by `compose.traefik.yaml` (the Traefik production overlay) as the public Host-header value. Renaming to a neutral `PUBLIC_DOMAIN` is the right move for a future major bump; the name is preserved here until the wizard's compatibility window allows the migration.
* **`WT_SMTP_*` block** — names mirror webtrees' own `SMTP_*` site_setting keys (`WT_SMTP_HOST` → `SMTP_HOST`, etc.) with the `WT_` prefix that this image uses across every webtrees-bridging env var. The entrypoint's `setup_smtp_prefs` step writes them into the `site_setting` table via `php index.php site-setting`; webtrees' EmailService (Symfony Mailer) picks them up automatically. Operators who prefer to configure SMTP via webtrees' Control panel UI leave `WT_SMTP_HOST` unset; the entrypoint won't touch the site_setting rows in that case.
* **`DOCKER_SERVER`** — unique to this repo's image-pull substitution; not a name another stack uses. No collision risk.

## Renaming policy

No renames are landing in this audit pass — every name above either matches the upstream convention it's meant to mirror (the MariaDB block, the `WT_*` CLI bridge) or is sticky enough across operators' existing `.env` files that breaking the name would cost more than the naming friction. The friction cases (`LOCAL_USER_ID`/`LOCAL_GROUP_ID` vs `PUID`/`PGID`, and `DEV_DOMAIN`) are documented here as known divergences; either gets a deprecation alias when the wizard adds a one-minor-release compatibility window.
