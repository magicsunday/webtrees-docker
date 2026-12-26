# DIY: bring-your-own-compose stack

The wizard renders a working `compose.yaml` for the common standalone
and Traefik scenarios, plus the three BYOD escape hatches
(`--use-external-db`, `--db-data-path`, `--reuse-volumes`) documented
in [`byod.md`](byod.md). For operators who want to consume the project's
images directly — assembling their own `compose.yaml` (or Helm /
Kustomize / Portainer template / GitOps repo) without touching the
wizard at all — this file documents the contract.

When to read this file:

- You already have a curated compose stack and want to add webtrees as
  one service among many.
- You're deploying to Kubernetes via the published OCI images.
- The wizard's defaults conflict with site-specific concerns (custom
  networks, secrets backend, exotic volume drivers).
- You're integrating into a Portainer-managed stack where the
  rendered compose isn't desired.

For everything else, the wizard is the supported entry point — see
[`README.md`](../README.md).

## Images

All four stack images live on GHCR (the tooling image `webtrees-docker-module-base` is for module maintainers and not part of a stack):

| Image | Purpose |
|---|---|
| `ghcr.io/magicsunday/webtrees-php` | PHP-FPM runtime, **core edition** (vanilla webtrees release). |
| `ghcr.io/magicsunday/webtrees-php-full` | PHP-FPM runtime, **full edition** (release + custom-module bundle from `setup/composer-full-<major.minor>.json`). |
| `ghcr.io/magicsunday/webtrees-nginx` | nginx with the project's vhost + trust-proxy map. Reverse-proxies php-fpm. |
| `ghcr.io/magicsunday/webtrees-installer` | The wizard itself. Not used by a DIY stack — listed for completeness. |

Tag shape: `<webtrees-version>-php<php-version>` for the two php
images (e.g. `2.2.7-php8.3`), plain semver for nginx
(e.g. `1.30-r1`), `latest` available on all four. The full matrix
lives in [`dev/versions.json`](../dev/versions.json); the
versioned-tag set is the same one the wizard pins.

Both arches (`linux/amd64`, `linux/arm64`) are published natively on
every tag (#127), so `docker pull` picks the right manifest entry.

## Contract: required environment per service

The authoritative table — every variable, default, consumer file — is
[`env-vars.md`](env-vars.md). The subset below covers what a runtime
DIY stack MUST set (the wizard sets these automatically; DIY ships
them explicitly).

### `phpfpm` (image: `ghcr.io/magicsunday/webtrees-php[-full]`)

| Variable | Required | Purpose |
|---|---|---|
| `WEBTREES_VERSION` | yes | Image-baked version. On boot the entrypoint compares this string against the `app:` volume's marker file. A mismatch logs a warning and continues — the value drives the seed state machine, it is not an authorisation check. |
| `WEBTREES_AUTO_SEED` | no (default `false`) | When `true`, first boot extracts `/var/www/html` from the image into the `app:` volume. Required only for the very first boot; subsequent boots short-circuit via the marker file. With `/var/www/data` and `/var/www/modules` as mounts of their own, each boot replaces `/var/www/html` when the image holds other code. |
| `MARIADB_HOST` | no (default `db`) | Hostname of the MariaDB / MySQL server (compose service name for bundled, FQDN/IP for external). The default matches the bundled-DB service name; set it when your stack deviates. |
| `MARIADB_USER` | no (default `webtrees`) | DB user webtrees connects as. |
| `MARIADB_DATABASE` | no (default `webtrees`) | Database name. The image does NOT run `CREATE DATABASE` — pre-create it. |
| `MARIADB_PASSWORD_FILE` | yes | Path inside the container to a file containing the password. Trailing newlines are removed, embedded newlines are kept. Use this in preference to `MARIADB_PASSWORD`, so that the password stands neither in the compose file nor in the output of `docker inspect`. |
| `MARIADB_PORT` | no (default `3306`) | Override for non-standard ports. |
| `ENFORCE_HTTPS` | no (default `FALSE`) | When `TRUE`, webtrees emits 301 redirects from http to https. Trust gate via `X-Forwarded-Proto: https` from a trusted proxy. |
| `ENVIRONMENT` | no (default `production`) | Sets webtrees' debug behaviour. Use `development` only behind firewalls. |
| `WEBTREES_REWRITE_URLS` | no (default `0`) | `1` activates webtrees' pretty-URLs feature. With one volume it takes effect only when `WT_ADMIN_USER` is set. |
| `WEBTREES_BASE_URL` | no (default unset) | Public base URL such as `https://wt.example.com`, written to `base_url` in `config.ini.php`. With one volume it takes effect only when `WT_ADMIN_USER` is set. Must start with `http://` or `https://`. |

Headless admin-bootstrap (writes `config.ini.php`, runs the schema
migration, creates an admin user — wizard-default behaviour). Setting
`WT_ADMIN_USER` is the **switch** that turns the headless bootstrap
on; leave it unset to let webtrees' own browser-based setup wizard
take over after first boot. All of this works on webtrees 2.2 and 2.1.

With `/var/www/data` and `/var/www/modules` as mounts of their own the
browser wizard is not used. The container starts only when webtrees has an
administrator, so set `WT_ADMIN_USER` and its password for the first start.

| Variable | Required | Purpose |
|---|---|---|
| `WT_ADMIN_USER` | optional, required with `/var/www/data` as a mount of its own | Username for the first admin account. Setting this also enables the headless config.ini.php + schema-migration chain. Without it and with one volume the browser wizard writes the configuration and sets up the DB schema. |
| `WT_ADMIN_EMAIL` | optional | Email for the first admin account. |
| `WT_ADMIN_PASSWORD_FILE` | optional | Path inside the container to a file containing the admin password. Trailing newlines are removed. |

Optional SMTP — covered in full in `env-vars.md` under the `WT_SMTP_*`
prefix. Set `WT_SMTP_HOST` to activate; the entrypoint writes the
corresponding rows into webtrees' `site_setting` table on every boot.

### `nginx` (image: `ghcr.io/magicsunday/webtrees-nginx`)

| Variable | Required | Purpose |
|---|---|---|
| `ENFORCE_HTTPS` | no (default `FALSE`) | Matches the `phpfpm` setting; nginx redirects http → https when `TRUE` and the request did not arrive with `X-Forwarded-Proto: https`. |
| `NGINX_TRUSTED_PROXIES` | conditional | CIDR list of upstream proxies whose `X-Forwarded-Proto` header may be trusted. Required if the stack sits behind a reverse proxy / load balancer; leave unset for direct-publish stacks. See [`https-certs.md`](https-certs.md) for the trust-gate behaviour. |

### SQLite (no separate service)

For the lightest install — single-tree, low traffic, NAS — webtrees
writes to a single SQLite file inside the `app` volume. The wizard
flag is `--db sqlite`; the rendered compose drops the `db` service
entirely and the operator's stack reduces to phpfpm + nginx.

| Variable | Required | Purpose |
|---|---|---|
| `SQLITE_DBNAME` | yes (when no `MARIADB_*`) | Basename of the SQLite database (NOT a path): letters, digits, `.`, `_` and `-`, starting with a letter, a digit or `_`. Webtrees resolves it to `data/<value>.sqlite` under its own `ROOT_DIR`, which the image redirects to `/var/www/html/data/` via a symlink. The wizard renders `SQLITE_DBNAME: webtrees`, producing the file at `/var/www/html/data/webtrees.sqlite` inside the `app` volume so it survives container restarts. The entrypoint switches `config.ini.php` to `dbtype = sqlite` when this variable is present. |

DO NOT also set `MARIADB_*` envs alongside `SQLITE_DBNAME` — the
entrypoint picks the sqlite branch the moment `SQLITE_DBNAME` is
non-empty, so the MariaDB values would be silently ignored. The
deny-set is enforced at the CLI layer (`--db sqlite` is mutually
exclusive with `--use-external-db` and `--db-data-path`).

### MariaDB (image: `mariadb:11.8` or operator-chosen)

The project does not publish a custom MariaDB image — any compatible
mariadb / mysql tag works. The wizard's choice is `mariadb:11.8` (see
`dev/versions.json` if you want the pinned tag).

## Volumes

The `phpfpm` and `nginx` containers expect three logical volumes; the
nginx side only mounts the read-only views.

| Volume | Mounted at (phpfpm) | Mounted at (nginx) | Purpose |
|---|---|---|---|
| `app` | `/var/www/html` (rw) | `/var/www/html` (ro) | Webtrees code + `data/config.ini.php` + tree cache. Seeded on first boot from the image; preserve across upgrades. |
| `media` | `/var/www/html/data/media` (rw) | `/var/www/html/data/media` (ro) | User-uploaded images / GEDCOM media. Persistent across the entire install lifetime. |
| `secrets` | `/secrets` (ro) | — | Files holding DB password, admin password, etc. Generated by the wizard's `init` service; a DIY stack provides them directly (one file per secret, mode 0444 recommended). |

The `app:` volume is internal-state-only — never bind-mount a host
directory there unless you understand the seed-vs-upgrade dance the
entrypoint runs.

## Healthchecks

The published images do NOT carry built-in `HEALTHCHECK` directives
(deliberate — operators wire them at compose level so the probe
script is visible to the operator). Wire one yourself:

```yaml
phpfpm:
    healthcheck:
        test: ["CMD-SHELL", "pgrep php-fpm > /dev/null || exit 1"]
        interval: 5s
        timeout: 3s
        retries: 3
        # 45s grace: the entrypoint runs seed + config-ini + schema
        # migrate + (optional) admin-bootstrap before php-fpm execs.
        start_period: 45s

nginx:
    healthcheck:
        test: ["CMD-SHELL", "curl -sf -H 'X-Forwarded-Proto: https' 'http://localhost/index.php?route=/login' -o /dev/null || exit 1"]
        interval: 10s
        timeout: 5s
        retries: 3
        # 60s grace: covers cold-cache first boot on NAS hardware.
        start_period: 60s
```

The `X-Forwarded-Proto: https` header in the nginx probe bypasses the
`ENFORCE_HTTPS=TRUE` redirect. Without it, nginx emits a 301 to
`https://localhost:443`. `curl -sf` does NOT follow redirects (no
`-L`) and treats 3xx as success — the probe would exit 0, masking
the redirect loop instead of detecting it. The header tells nginx
that the upstream already terminated TLS so a 200 comes back
directly. Drop the header only if `ENFORCE_HTTPS` is `FALSE`.

## Trusted-proxy / X-Forwarded-* handling

The nginx image carries a `geo` map that decides which client's
`X-Forwarded-Proto` header is trusted. By default no upstream is
trusted, so direct-publish stacks work out of the box.

Behind a reverse proxy / load balancer, set
`NGINX_TRUSTED_PROXIES=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16` (or
the specific CIDR of your proxy). Wildcards like `0.0.0.0/0` are
explicitly rejected at startup — the trust gate refuses to trust
everyone. Full reasoning in [`https-certs.md`](https-certs.md).

## First-boot seed

What the `phpfpm` entrypoint actually does on each boot, in order
(call sequence from `main()` in `rootfs/docker-entrypoint.sh`):

1. **Seed** (gated on `WEBTREES_AUTO_SEED=true`): unpack
   `/var/www/html` from the image into the `app:` volume and record
   the version in the marker file
   `/var/www/html/.webtrees-bundled-version`. A second boot whose
   marker matches `WEBTREES_VERSION` short-circuits this step; a
   mismatch logs a warning and continues with the existing code.
   Do not remove the app volume. See the [upgrade warning](upgrade.md).
2. **Headless bootstrap** (gated on `WT_ADMIN_USER` being set):
   write `data/config.ini.php` from the `MARIADB_*` envs, create the
   tables of webtrees, and create the admin account with
   the password from `WT_ADMIN_PASSWORD_FILE`, stored as a hash.
   Without `WT_ADMIN_USER` this entire step is a no-op — webtrees'
   built-in browser setup wizard takes over for the schema + admin
   creation. With `/var/www/data` and `/var/www/modules` as mounts of
   their own this step runs on every boot, and it stops the start while
   webtrees has no administrator and `WT_ADMIN_USER` is not set.
3. **Default rows** (gated on an empty marker file
   `/var/www/html/.webtrees-bootstrapped`, which the headless
   bootstrap of an early image left, or which you emptied after a
   [restore](customizing.md#restore)): add the default rows of
   webtrees once. See the marker section of
   [`env-vars.md`](env-vars.md).
4. **SMTP rows** (gated on `WT_SMTP_HOST` being set, AND on
   `data/config.ini.php` existing): write the `WT_SMTP_*` values
   into webtrees' `site_setting` table. On the headless-bootstrap
   path config.ini.php already exists from step 2, so SMTP rows
   land on first boot. On the browser-setup path config.ini.php
   doesn't exist until the operator finishes the wizard, so the
   first SMTP write is deferred to the boot AFTER that. The
   `WT_SMTP_HOST` env can be present from day one without error.

Do not wipe the `app:` volume to force a fresh seed. It also holds
`data/` with `config.ini.php` and, for a SQLite installation, the
database. The marker file `.webtrees-bundled-version` controls the seed.
Without it the entrypoint leaves a volume that already holds webtrees as it
is, but no longer knows which version the volume carries.

## Minimal hand-written compose example

A working standalone DIY stack — no wizard, no Jinja, plain YAML.
Adjust to taste. Create the `secrets/` directory next to this file
before `docker compose up`.

```yaml
volumes:
    app:
    media:
    database:

services:
    db:
        image: mariadb:11.8
        restart: unless-stopped
        environment:
            MARIADB_ROOT_PASSWORD_FILE: /run/secrets/mariadb_root
            MARIADB_USER: webtrees
            MARIADB_PASSWORD_FILE: /run/secrets/mariadb_user
            MARIADB_DATABASE: webtrees
        volumes:
            - database:/var/lib/mysql
        secrets:
            - mariadb_root
            - mariadb_user
        healthcheck:
            test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
            interval: 10s
            timeout: 5s
            retries: 5
            start_period: 10s

    phpfpm:
        image: ghcr.io/magicsunday/webtrees-php:2.2.7-php8.3
        depends_on:
            db:
                condition: service_healthy
        restart: unless-stopped
        environment:
            WEBTREES_VERSION: "2.2.7"
            WEBTREES_AUTO_SEED: "true"
            MARIADB_HOST: db
            MARIADB_USER: webtrees
            MARIADB_PASSWORD_FILE: /run/secrets/mariadb_user
            MARIADB_DATABASE: webtrees
        volumes:
            - app:/var/www/html
            - media:/var/www/html/data/media
        secrets:
            - mariadb_user
        healthcheck:
            test: ["CMD-SHELL", "pgrep php-fpm > /dev/null || exit 1"]
            interval: 5s
            timeout: 3s
            retries: 3
            start_period: 45s

    nginx:
        image: ghcr.io/magicsunday/webtrees-nginx:1.30-r1
        depends_on:
            phpfpm:
                condition: service_healthy
        restart: unless-stopped
        ports:
            - "8080:80"
        volumes:
            - app:/var/www/html:ro
            - media:/var/www/html/data/media:ro
        healthcheck:
            test: ["CMD-SHELL", "curl -sf -H 'X-Forwarded-Proto: https' 'http://localhost/index.php?route=/login' -o /dev/null || exit 1"]
            interval: 10s
            timeout: 5s
            retries: 3
            start_period: 60s

secrets:
    mariadb_root:
        file: ./secrets/mariadb_root
    mariadb_user:
        file: ./secrets/mariadb_user
```

Bring it up with:

```bash
mkdir -p secrets
openssl rand -hex 24 | tr -d '\n' > secrets/mariadb_root
openssl rand -hex 24 | tr -d '\n' > secrets/mariadb_user
chmod 0400 secrets/*
docker compose up -d
```

The compose `secrets:` mechanism mounts each file under
`/run/secrets/<name>` inside the container; `MARIADB_PASSWORD_FILE`
points at that path. No password ever lives in an environment
variable or in the YAML.

After the stack is healthy, webtrees is reachable at
`http://<host>:8080/`. Pretty-URLs (`WEBTREES_REWRITE_URLS=1`),
HTTPS termination, admin bootstrap, SMTP, BYOD external-db etc. all
map to the variables in [`env-vars.md`](env-vars.md).

## Cross-references

- [`env-vars.md`](env-vars.md) — authoritative env-var inventory.
- [`byod.md`](byod.md) — wizard-driven BYOD patterns
  (`--use-external-db`, `--db-data-path`, `--reuse-volumes`).
- [`https-certs.md`](https-certs.md) — TLS / trusted-proxy details.
- [`maintenance.md`](maintenance.md) — version-upgrade procedure.
- [`../README.md`](../README.md) — wizard-driven install (the
  supported default path).
