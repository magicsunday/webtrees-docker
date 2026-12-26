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

## What a PHP page can read

The variables configure the container. A PHP page does not see them,
because some of them are passwords. The proxy variables `HTTPS_PROXY`,
`https_proxy`, `http_proxy`, `NO_PROXY` and `no_proxy` are passed on, so
webtrees reaches other servers through a proxy. If a module needs another
variable, mount a file such as this one to
`/usr/local/etc/php-fpm.d/zzz-own.conf` of the `phpfpm` service:

```ini
[www]
env[MY_VARIABLE] = $MY_VARIABLE
```

## First-boot-only semantics

A subset of the runtime variables is consumed only on the first
container start, when the entrypoint lets `setup/setup.php` write
`config.ini.php` and create the admin user. Once written, the entrypoint drops a marker file
(`/var/www/html/.webtrees-bootstrapped`) and short-circuits the
bootstrap on every subsequent start — editing the matching `.env`
value and restarting the container has **no effect** on the running
stack. Rows tagged `(first-boot only)` below carry this semantic.

With `/var/www/data` and `/var/www/modules` as mounts of their own there
is no marker, and the tag `(first-boot only)` does not count for the
settings. Each start writes the variables that are set to
`config.ini.php` and keeps all other keys. An empty variable keeps the
stored value. The database variables count only together with
`MARIADB_PASSWORD`. The admin is created only while webtrees has none. The
first start needs `WT_ADMIN_USER` and its password, without them the
container does not start.

webtrees knows further keys, for example for an encrypted connection to
the database. No variable sets them. Write them to `data/config.ini.php`
yourself, the setup keeps them. `dbkey`, `dbcert` and `dbca` are names of
files in `data/`, and `dbverify="1"` also checks the certificate of the
server. **webtrees encrypts only when `dbkey`, `dbcert` and `dbca` are all
set.** Otherwise it connects without encryption and does not report it.

With an external database the health check of phpfpm reads
`MARIADB_HOST` and `MARIADB_PORT` as well until `config.ini.php` exists.

To re-apply a first-boot-only variable, the operator must wipe the
marker so the bootstrap re-runs:

```bash
docker compose exec phpfpm rm /var/www/html/.webtrees-bootstrapped
docker compose up -d --force-recreate phpfpm
```

After a marker wipe, the *DB / table-prefix / rewrite-urls* settings
are written to `config.ini.php` again from the current `.env`. The accounts
depend on `WT_ADMIN_USER`:

- An existing admin of that name keeps password, email and real name.
- An account that a broken first start left behind is completed and
  becomes admin. An account counts as such when it has the password
  `WT_ADMIN_PASSWORD` and its stored settings are only those of a new
  account. A sign-in, a registration, a role in a tree and an approval
  that was withdrawn in the control panel all rule it out. An unused account that you
  made on the webtrees command line fits as well.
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

`ENFORCE_HTTPS`, the `PHP_*` and the `WT_SMTP_*` variables apply at each
container start, so they do not carry the first-boot tag.

## Runtime variables (compose-substituted or entrypoint-consumed)

| Variable | Default / fallback | Consumer | Purpose |
|---|---|---|---|
| `WEBTREES_VERSION` | image build-arg, no runtime fallback | `compose.development.yaml`, `Dockerfile`, `rootfs/docker-entrypoint.sh` | Pins the webtrees release the image bundles. The entrypoint also reads it when one volume holds code and data. |
| `WEBTREES_IMAGE` | `ghcr.io/magicsunday/webtrees-php-full` | `compose.yaml` | The image of php-fpm. The name without `-full` has webtrees without the charts. |
| `WEBTREES_TAG` | `2.2` | `compose.yaml` | The release line, `2.2` or `2.1`. A single release has the PHP version in its tag, for example `2.2.7-php8.5`. |
| `WEBTREES_DATA_DIR` | `./data` | `compose.yaml` | Folder of the host for the data of webtrees: configuration, pictures and a SQLite database. |
| `WEBTREES_MODULES_DIR` | `./modules` | `compose.yaml` | Folder of the host for own modules. |
| `WEBTREES_MEDIA_DIR` | none, required with the overlay | `compose.media.yaml` | Folder of the host for the pictures, in place of `media` in the data folder. It has to exist. |
| `WEBTREES_DATABASE_DIR` | the volume `database` | `compose.mariadb.yaml` | Folder of the host for the files of MariaDB. It needs a path, for example `./database`. |
| `PHP_VERSION` | image build-arg, no runtime fallback | `compose.development.yaml`, `Dockerfile` | Selects the `php:X.Y-fpm-alpine` base image. An installation selects the image with `WEBTREES_TAG`. |
| `WEBTREES_NGINX_VERSION` | image build-arg, no runtime fallback | `compose.development.yaml` | Tag of the nginx image that the development setup builds (`<base>-r<config-revision>`). `compose.yaml` pins the one of an installation. |
| `DOCKER_SERVER` | `ghcr.io/magicsunday` | `compose.development.yaml` | Registry namespace of the images that the development setup builds. |
| `ENVIRONMENT` | entrypoint defaults to `production` if unset | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Selects the PHP ini bundle (`development` / `production`). |
| `ENFORCE_HTTPS` | `TRUE` with `compose.traefik.yaml`, otherwise `FALSE` | `compose.yaml`, `compose.publish.yaml`, `compose.traefik.yaml`, `rootfs/etc/nginx/...` | `TRUE` in any spelling enables the nginx HTTP→HTTPS redirect, any other value switches it off. See `docs/customizing.md` → *HTTPS trust gate* for which proxies are allowed to flip the redirect off via `X-Forwarded-Proto`. |
| `DOMAIN` | none, required with the overlay unless `DEV_DOMAIN` is set | `compose.traefik.yaml` | Address of the site behind Traefik, without `https://`. |
| `TRAEFIK_NETWORK` | `traefik` | `compose.traefik.yaml`, `compose.development.yaml` | Name of the Docker network of Traefik. |
| `NGINX_TRUSTED_PROXIES` | empty (only the baked default CIDRs are trusted) | `compose.yaml`, `rootfs/docker-entrypoint.d/35-trust-proxy-extra.sh`, `rootfs/etc/nginx/includes/trust-proxy-extra.conf` | Comma-separated CIDR list extending the X-Forwarded-Proto trust gate; the entrypoint rewrites `trust-proxy-extra.conf` on every container start. Wildcards (`*/0`) and characters outside the CIDR alphabet are refused. See `docs/customizing.md` → *HTTPS trust gate*. |
| `APP_PORT` | compose default `28080` (in `compose.publish.yaml`); installer wizard default lives in `installer/webtrees_installer/flow.py` | `compose.publish.yaml` | Host port nginx binds when the publish overlay is active. The 28k range stays out of the 80/8080 drive-by-scan band. |
| `PMA_PORT` | compose default `50011` (in `compose.development.yaml`) | `compose.development.yaml` | Host port the phpMyAdmin overlay binds (dev-mode only). `compose.pma.yaml` only sets an in-container `PMA_PORT` for phpMyAdmin to use as the DB port; that's a different knob. |
| `MARIADB_HOST` | `db`, the bundled service | `compose.yaml`, `compose.external-db.yaml`, `compose.external.yaml`, `compose.pma.yaml`, `rootfs/docker-entrypoint.sh` | Address of the database server, required with `compose.external-db.yaml`. In the development setup with `compose.external.yaml` it is also the name of the Docker network of the server. |
| `MARIADB_PORT` | compose default `3306` | `compose.yaml`, `compose.external-db.yaml`, `compose.pma.yaml`, `rootfs/docker-entrypoint.sh` | Port of the database server. |
| `MARIADB_DATABASE` | `webtrees` | `compose.yaml`, `compose.mariadb.yaml`, `compose.external-db.yaml`, `rootfs/docker-entrypoint.sh` | Name of the database. |
| `MARIADB_USER` | `webtrees` | `compose.yaml`, `compose.mariadb.yaml`, `compose.external-db.yaml`, `rootfs/docker-entrypoint.sh` | User of webtrees in the database. |
| `MARIADB_PASSWORD` | none, required with a database server | `compose.yaml`, `compose.mariadb.yaml`, `compose.external-db.yaml`, `rootfs/docker-entrypoint.sh` | Password of that user. MariaDB takes it over only when it creates the database. |
| `MARIADB_PASSWORD_FILE` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` (`*_FILE` expansion) | Docker-secrets-style path to a file whose content becomes `MARIADB_PASSWORD` (first-boot only). |
| `MARIADB_ROOT_PASSWORD` | none, required | `compose.mariadb.yaml` | Root password of the bundled MariaDB. MariaDB takes it over only when it creates the database. |
| `MARIADB_ROOT_PASSWORD_FILE` | none | the MariaDB image, in a compose file of your own | Path to a file whose content becomes `MARIADB_ROOT_PASSWORD`. |
| `SQLITE_DBNAME` | `webtrees` with `compose.sqlite.yaml`, otherwise unset | `compose.sqlite.yaml`, `rootfs/docker-entrypoint.sh` | Name of the SQLite file without its ending, not a path. webtrees resolves it below its own `ROOT_DIR` to `data/<SQLITE_DBNAME>.sqlite`. When it is set, webtrees uses this file and ignores the `MARIADB_*` variables. |
| `WT_SMTP_HOST` | none (entrypoint skips site_setting write) | `compose.yaml`, `rootfs/docker-entrypoint.sh` | SMTP relay hostname for webtrees' built-in SMTP transport (Symfony Mailer). Drives `SMTP_HOST` + flips `SMTP_ACTIVE=external` in the `site_setting` table. Handles auth + STARTTLS + connection pooling. Unset leaves existing site_setting rows untouched, so settings from the control panel stay. This also holds after you remove the variable, so switch the mail server off in the control panel then. |
| `WT_SMTP_PORT` | `25` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Numeric SMTP port. Common values: 25 (plaintext / opportunistic STARTTLS), 465 (SMTPS), 587 (submission with STARTTLS). With `WT_SMTP_HOST` set the container refuses to start on a value outside of 1 to 65535. |
| `WT_SMTP_HELO` | container hostname | `compose.yaml`, `rootfs/docker-entrypoint.sh` | HELO/EHLO identity sent to the relay. Set when the relay enforces strict-HELO policy. |
| `WT_SMTP_FROM_NAME` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Visible-name portion of the From: header webtrees sets on outgoing mail (e.g. `"webtrees genealogy"`). |
| `WT_SMTP_AUTH_USER` | none → SMTP_AUTH=0 in site_setting | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Username for SMTP auth. Setting this auto-flips `SMTP_AUTH=1` in the database; clearing it sets `SMTP_AUTH=0` so an old auth config from a previous boot doesn't survive against a new auth-less relay. With `WT_SMTP_HOST` set the container refuses to start when a username has no password. |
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
| `WEBTREES_REWRITE_URLS` | `.env.dist` ships `0`; the production installer renders `1`/`0` from `--pretty-urls` | `scripts/configuration` (dev install path), `setup/setup.php` (production headless bootstrap) | URL-rewrite toggle (first-boot only). Both paths write the value into `config.ini.php`'s `rewrite_urls=` so tree pages serve as `/tree/.../individual/...` rather than `?route=...`. |
| `WEBTREES_BASE_URL` | unset; the production installer renders it in Traefik mode from `--domain` and the HTTPS setting, in standalone mode from `--base-url` | `setup/setup.php` (production headless bootstrap) | Public base URL (first-boot only), `http://` or `https://` without whitespace, anything else stops the bootstrap. It lands in `config.ini.php`'s `base_url=`, which webtrees uses for absolute links such as those in mails. Without `--base-url` the standalone installer mode leaves it unset because it only knows a host port. |
| `WEBTREES_AUTO_SEED` | `compose.yaml` sets `true`; `compose.development.yaml` overrides to `false` | `rootfs/docker-entrypoint.sh` | Triggers the first-run seed of `/var/www/html` from the bundled webtrees-dist. When `/var/www/data` and `/var/www/modules` are mounts of their own, each start replaces the code if the image holds another one. The wizard pins the value via the chosen compose chain. |
| `WT_ADMIN_USER` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Headless admin bootstrap: username (first-boot only). Consumed only by `setup/setup.php`. |
| `WT_ADMIN_PASSWORD` | none — prefer `WT_ADMIN_PASSWORD_FILE` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Headless admin bootstrap: password (first-boot only, same lineage as `WT_ADMIN_USER`). |
| `WT_ADMIN_PASSWORD_FILE` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` (`*_FILE` expansion) | Docker-secrets-style path to a file whose content becomes `WT_ADMIN_PASSWORD` (first-boot only). |
| `WT_ADMIN_EMAIL` | `admin@example.org` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Headless admin bootstrap: email (first-boot only). |
| `WT_ADMIN_REAL_NAME` | derived from `WT_ADMIN_USER` | `compose.yaml`, `rootfs/docker-entrypoint.sh` | Headless admin bootstrap: display name (first-boot only). |
| `COMPOSE_FILE` | none | Docker Compose itself (chain selection) | The dev-mode wizard writes the desired overlay chain. The production wizard renders a single self-contained `compose.yaml` and leaves this empty. Same semantic as Compose's own variable. |
| `COMPOSE_PROJECT_NAME` | `webtrees` | Docker Compose itself, interpolated into `compose.traefik.yaml`, `Make/application.mk`, `Make/docker.mk`, plus the `install` launcher | Project name for container/volume naming. Same semantic as Compose's own variable. |

## Dev-only or buildbox-scope

| Variable | Default / fallback | Consumer | Purpose |
|---|---|---|---|
| `APP_DIR` | `./app` | buildbox-side scripts only (`scripts/*.sh`, `rootfs/opt/user-entrypoint.sh`) | Local checkout path the buildbox container mounts. Not consumed by the production stack. |
| `MEDIA_DIR` | `./persistent/media` | `compose.development.yaml` | Folder of the host for the pictures of the development setup. An installation uses `WEBTREES_MEDIA_DIR`. |
| `NGINX_CONFIG_REVISION` | `1` | `compose.development.yaml` build-arg | Bumped when nginx config under `rootfs/etc/nginx/` changes; production runtime pulls the prebuilt image and ignores this. |
| `DEV_DOMAIN` | none | `compose.traefik.yaml` (when `DOMAIN` is unset), `compose.development.yaml`, `scripts/configuration`, `Make/application.mk` (display), `Make/docker.mk` (PROJECT_URL substitution) | Host name of the development setup, also its `base_url`. |
| `LOCAL_USER_ID` | none | `compose.yaml`, `rootfs/docker-entrypoint.sh` (UID remap on bind-mounts), `rootfs/opt/user-entrypoint.sh` (buildbox user creation), buildbox scripts | Operator UID. Remap fires whenever this is set; wizard-rendered production stacks typically leave it unset. |
| `LOCAL_USER_NAME` | none | `rootfs/opt/user-entrypoint.sh` (buildbox `useradd`), `Make/application.mk` (display) | Operator username. Buildbox-only. |
| `LOCAL_GROUP_ID` | `82` | `compose.yaml`, `rootfs/docker-entrypoint.sh`, `rootfs/opt/user-entrypoint.sh`, buildbox scripts | Operator GID, paired with `LOCAL_USER_ID`. Any id above 0 works, also one that a group of the image has already, such as `100`. |
| `LOCAL_GROUP_NAME` | `www-data` | `rootfs/opt/user-entrypoint.sh` (buildbox `groupadd`), `scripts/build/update-languages.sh` (setfacl), `Make/application.mk` (display) | Operator group name. Buildbox-only. |
| `USE_EXISTING_DB` | unset → scripts treat as `1` | `scripts/build/install-application.sh` | Dev-mode toggle: assume an already-initialised DB, write `config.ini.php` from `.env`. |
| `WORK_DIR` | `$PWD` host-side | `compose.development.yaml`, `installer/webtrees_installer/*`, `install` launcher, `.github/workflows/build.yml` | Host cwd used as the bind-mount source. |
| `HOST_LAN_IP` | auto-detected from the interface of the default route, then `hostname -I` (Linux), then `ipconfig getifaddr` for `en0` to `en9` (macOS); under WSL2 + Docker Desktop the Windows host's DHCP IPv4 is probed via `powershell.exe` (Get-NetIPAddress) since Docker Desktop publishes ports on the Windows network stack — empty under WSL2 without `powershell.exe` interop / remote-daemon (`DOCKER_HOST=ssh://...`) | `install` launcher (detection + `-e` pass-through), `installer/webtrees_installer/flow.py` (env read at `_print_banner`), `installer/webtrees_installer/_banner.py` (post-install banner LAN URL line, downstream display) | Host's primary LAN IPv4. Surfaced into the standalone+no-HTTPS post-install banner so an operator browsing from a different machine (WSL→NAS, SSH-into-server) sees a URL that resolves on the right host. Auto-detection filters out loopback, docker bridges (172.16/12), CGNAT/Tailscale (100.64/10), and link-local (169.254/16). **Set vs unset matters**: the launcher only runs auto-detection when `HOST_LAN_IP` is **unset** (not when it is set-to-empty). Any `export HOST_LAN_IP=<anything-including-empty>` in `.bashrc` / `.profile` / a wrapper script is treated as a deliberate opt-out — a failing `export HOST_LAN_IP="$(some-detect-cmd)"` in shell init silently suppresses LAN-URL detection. **Operator override** (`HOST_LAN_IP=<ip> ./install`): bypasses the WSL2/remote-daemon skip and the auto-detect block-list — the value is forwarded into the installer container after IPv4-shape **and** semantic re-validation (the same loopback/link-local/multicast/broadcast/docker-bridge/CGNAT block-list applies, so `HOST_LAN_IP=127.0.0.1` or `HOST_LAN_IP=172.17.0.1` still produces the localhost-only fallback). Setting an empty string forces the localhost-only fallback explicitly. |
| `BROWSER_PORT` | `3000` | `compose.development.yaml` | Host port the headless-Chrome CDP exposes for Playwright-from-host tests. |
| `WEBTREES_HELPER_IMAGE` | unset → `installer/webtrees_installer/_alpine.py::ALPINE_BASE_IMAGE` (canonical Alpine pin) | `installer/webtrees_installer/_alpine.py` (resolver), `installer/webtrees_installer/ports.py` (port probe), `installer/webtrees_installer/_volumes.py` (`_write_admin_password_secret`), `.github/actions/installer-run/action.yml`, `.github/workflows/build.yml` (`dev` + `demo` smoke cells), `install` launcher | Override image for the wizard's two short-lived helper `docker run` calls — the port-conflict probe and the admin-password pre-seed. The `install` launcher and the CI smoke matrix point this at the installer image (already pulled from GHCR), so neither has to pull `alpine:3.25` from Docker Hub for each install. The rendered compose.yaml `init` service is **not** covered — end users always see the canonical Alpine pin in their compose.yaml regardless. **Contract**: any override image must declare or accept `--entrypoint=true` (probe) / `--entrypoint=sh` (admin-seed); the call sites force the entrypoint explicitly so an image whose own ENTRYPOINT differs (e.g. the installer image's `python -m webtrees_installer`) still works. **Set vs unset**: `install` honours a pre-existing operator export (resolved with `${WEBTREES_HELPER_IMAGE:-$INSTALLER_IMAGE}` into a local variable, never mutating the caller's environment so a `readonly` shell init stays intact); GHA cells always pin to the installer image. **Empty string**: the launcher treats an explicitly-empty `WEBTREES_HELPER_IMAGE=""` the same as unset and resolves it to the (already-pulled) installer image — deliberately, so the launcher path never falls back to a fresh `alpine:3.25` pull. A bare `python -m webtrees_installer` run (no launcher) instead sees the empty string and falls back to the canonical Alpine pin via the resolver; the two entry points differ here by design because only the launcher knows it has a local image to reuse. |

## Naming notes

This section is the second half of [issue #36](https://github.com/magicsunday/webtrees-docker/issues/36) — for every name that overlaps with conventions other webtrees / general container stacks use, either confirm the semantics align or note the divergence so a migrating operator isn't caught by surprise.

* **`MARIADB_*` block** — aligned with the MariaDB official image's own envs (`MARIADB_USER`, `MARIADB_PASSWORD`, `MARIADB_DATABASE`, `MARIADB_ROOT_PASSWORD`). Webtrees itself reads DB settings from `config.ini.php` (`dbhost`, `dbuser`, `dbpass`, `dbname`); `setup/setup.php` writes the `MARIADB_*` envs to those keys. Operators migrating from stacks that talk to the MariaDB image directly keep their secret names.
* **`WT_ADMIN_*` block** — this stack's own spelling, not an upstream webtrees convention. The variables are consumed only by `setup/setup.php`, which creates the account. Operators migrating from stacks that talk to webtrees directly (via `config.ini.php` or the upstream HTTP setup wizard) won't have these names pre-existing.
* **`WEBTREES_TABLE_PREFIX`** — aligned with webtrees' `tblpfx` config-ini key (different spelling, identical meaning).
* **`ENFORCE_HTTPS`** — case-insensitive `TRUE` enables the nginx redirect, anything else disables. Compatible with the common pattern in nginx-fronted webtrees stacks.
* **`COMPOSE_FILE` / `COMPOSE_PROJECT_NAME`** — these ARE Docker Compose's own variables, used here for their stock semantics. No collision.
* **`PHP_*` block** — these end up in `php.ini` as the same-named directives. Aligned.
* **`LOCAL_USER_ID` / `LOCAL_GROUP_ID`** — *naming friction*. Many community-built container images use `PUID` / `PGID` for the host-UID-remap concept. This stack uses `LOCAL_USER_ID` / `LOCAL_GROUP_ID` instead; the semantics are the same (host UID/GID the in-container user gets remapped to) but the spelling differs. The toggle name is sticky now because it ships in every existing operator's `.env`; renaming requires a deprecation window across at least one minor release. Tracking: this remains the spelling; PUID/PGID will not be silently picked up.
* **`DEV_DOMAIN`**, *naming friction*. An installation uses `DOMAIN`. `compose.traefik.yaml` still reads `DEV_DOMAIN` when `DOMAIN` is unset, because the development setup has it in its `.env`.
* **`WT_SMTP_*` block** — names mirror webtrees' own `SMTP_*` site_setting keys (`WT_SMTP_HOST` → `SMTP_HOST`, etc.) with the `WT_` prefix that this image uses across every webtrees-bridging env var. `setup/setup.php` writes them into the `site_setting` table; webtrees' EmailService (Symfony Mailer) picks them up automatically. Operators who prefer to configure SMTP via webtrees' Control panel UI leave `WT_SMTP_HOST` unset; the entrypoint won't touch the site_setting rows in that case.
* **`DOCKER_SERVER`** — unique to this repo's image-pull substitution; not a name another stack uses. No collision risk.

## Renaming policy

No renames are landing in this audit pass — every name above either matches the upstream convention it's meant to mirror (the MariaDB block, the `WT_*` CLI bridge) or is sticky enough across operators' existing `.env` files that breaking the name would cost more than the naming friction. The friction cases (`LOCAL_USER_ID`/`LOCAL_GROUP_ID` vs `PUID`/`PGID`, and `DEV_DOMAIN`) are documented here as known divergences; either gets a deprecation alias when the wizard adds a one-minor-release compatibility window.
