# DIY: bring-your-own-compose stack

This guide is for a stack with a compose file of your own, a Helm chart or another tool that uses the images directly. It describes what the images expect.

You do not need it for your own changes to an installation. They belong in `compose.override.yaml`, see [`customizing.md`](customizing.md). The installer is described in the [README](../README.md).

## Images

All four stack images live on GHCR (the tooling image `webtrees-docker-module-base` is for module maintainers and not part of a stack):

| Image | Purpose |
|---|---|
| `ghcr.io/magicsunday/webtrees-php` | PHP-FPM runtime, **core edition** (vanilla webtrees release). |
| `ghcr.io/magicsunday/webtrees-php-full` | PHP-FPM runtime, **full edition** (release + custom-module bundle from `setup/composer-full-<major.minor>.json`). |
| `ghcr.io/magicsunday/webtrees-nginx` | nginx with the project's vhost + trust-proxy map. Reverse-proxies php-fpm. |

Tag shape: `<webtrees-version>-php<php-version>` for the two php
images, plain semver for nginx
(e.g. `1.30-r3`), `latest` available on all four. The full matrix
lives in [`dev/versions.json`](../dev/versions.json); every
pair in it has a tag.

Both arches (`linux/amd64`, `linux/arm64`) are published natively on
every tag (#127), so `docker pull` picks the right manifest entry.

## Contract: required environment per service

The authoritative table — every variable, default, consumer file — is
[`env-vars.md`](env-vars.md). The subset below covers what a runtime
DIY stack has to set.

### `phpfpm` (image: `ghcr.io/magicsunday/webtrees-php[-full]`)

| Variable | Required | Purpose |
|---|---|---|
| `WEBTREES_AUTO_SEED` | yes (`true`) | Puts the code of the image into the code volume, and replaces it at each start when the image holds other code. `/var/www/data` and `/var/www/modules` have to be mounts of their own. |
| `MARIADB_HOST` | no (default `db`) | Hostname of the MariaDB / MySQL server (compose service name for bundled, FQDN/IP for external). The default matches the bundled-DB service name; set it when your stack deviates. |
| `MARIADB_USER` | no (default `webtrees`) | DB user webtrees connects as. |
| `MARIADB_DATABASE` | no (default `webtrees`) | Database name. The image does NOT run `CREATE DATABASE` — pre-create it. |
| `MARIADB_PASSWORD_FILE` | yes | Path inside the container to a file containing the password. Trailing newlines are removed, embedded newlines are kept. Use this in preference to `MARIADB_PASSWORD`, so that the password stands neither in the compose file nor in the output of `docker inspect`. |
| `MARIADB_PORT` | no (default `3306`) | Override for non-standard ports. |
| `LOCAL_USER_ID`, `LOCAL_GROUP_ID` | no | User of the host that owns the data folder, needed when you create it yourself. |
| `ENVIRONMENT` | no (default `production`) | Sets webtrees' debug behaviour. Use `development` only behind firewalls. |
| `WEBTREES_REWRITE_URLS` | no (default `0`) | `1` activates webtrees' pretty-URLs feature. It needs `WEBTREES_BASE_URL`. |
| `WEBTREES_BASE_URL` | no (default unset) | Public base URL such as `https://wt.example.com`, written to `base_url` in `config.ini.php`. Must start with `http://` or `https://`. |

The browser setup wizard of webtrees is not used, so set `WT_ADMIN_USER` and its password for the first start, see [What a start does](#what-a-start-does). This works on webtrees 2.2 and 2.1.

| Variable | Required | Purpose |
|---|---|---|
| `WT_ADMIN_USER` | for the first start | Username of the first administrator. |
| `WT_ADMIN_EMAIL` | optional | Email for the first admin account. |
| `WT_ADMIN_PASSWORD_FILE` | for the first start | Path inside the container to a file containing the admin password. Trailing newlines are removed. |

Optional SMTP — covered in full in `env-vars.md` under the `WT_SMTP_*`
prefix. Set `WT_SMTP_HOST` to activate; the entrypoint writes the
corresponding rows into webtrees' `site_setting` table on every boot.
A wrong port or a login name without a password stops the start.

### `nginx` (image: `ghcr.io/magicsunday/webtrees-nginx`)

| Variable | Required | Purpose |
|---|---|---|
| `ACME_DOMAIN` | no | Domain of a public site. nginx then gets a certificate for it from Let's Encrypt, whose terms of service are accepted with that, renews it and listens on port 443. Publish ports 80 and 443, mount a volume at `/var/lib/nginx-acme` and set `ENFORCE_HTTPS=TRUE`, otherwise port 80 serves the whole site unencrypted. Do not set it together with `SELF_SIGNED_HOST`. |
| `ACME_DIRECTORY` | no | Directory URL of another ACME authority for the certificate. |
| `SELF_SIGNED_HOST` | no | Address or name under which the site is opened. nginx then makes a certificate of its own for it and listens on port 443. It keeps it in `/etc/nginx/tls`, so mount a volume there. |
| `ENFORCE_HTTPS` | no (default `FALSE`) | nginx redirects http → https when `TRUE` and the request did not arrive with `X-Forwarded-Proto: https`. |
| `NGINX_TRUSTED_PROXIES` | conditional | CIDR list of upstream proxies whose `X-Forwarded-Proto` header may be trusted. Required if the stack sits behind a reverse proxy / load balancer; leave unset for direct-publish stacks. See [`https-certs.md`](https-certs.md) for the trust-gate behaviour. |

### SQLite (no separate service)

For the lightest install — single-tree, low traffic, NAS — webtrees
writes to a single SQLite file in the data folder. The stack
then needs phpfpm and nginx only.

| Variable | Required | Purpose |
|---|---|---|
| `SQLITE_DBNAME` | yes (when no `MARIADB_*`) | Basename of the SQLite database (NOT a path): letters, digits, `.`, `_` and `-`, starting with a letter, a digit or `_`. Webtrees resolves it to `data/<value>.sqlite` under its own `ROOT_DIR`, which the image redirects to `/var/www/html/data/` via a symlink. With `SQLITE_DBNAME: webtrees` the file is `/var/www/data/webtrees.sqlite`, which `/var/www/html/data` links to. The entrypoint switches `config.ini.php` to `dbtype = sqlite` when this variable is present. |

DO NOT also set `MARIADB_*` envs alongside `SQLITE_DBNAME` — the
entrypoint picks the sqlite branch the moment `SQLITE_DBNAME` is
non-empty, so the MariaDB values would be silently ignored.

### MariaDB (the image of `compose.mariadb.yaml`, or your own)

The project does not publish a custom MariaDB image — any compatible
mariadb / mysql tag works. The compose file below names the one that an installation uses.

## Volumes

The `phpfpm` and `nginx` containers use these volumes and folders. The nginx side mounts the code read-only.

| Volume or folder | Mounted at (phpfpm) | Mounted at (nginx) | Purpose |
|---|---|---|---|
| `code` | `/var/www/html` (rw) | `/var/www/html` (ro) | The code of webtrees. The image puts it there again after every change, so nothing in it needs a backup. |
| `./data` | `/var/www/data` (rw) | — | `config.ini.php`, the pictures in `media/`, the cache and, for SQLite, the database. Keep and back up this folder. |
| `./modules` | `/var/www/modules` (rw) | — | Your own modules. |
| `acme` | — | `/var/lib/nginx-acme` | The certificates that nginx gets with `ACME_DOMAIN`, their keys and the account at the authority. |
| `tls` | — | `/etc/nginx/tls` | The certificate that nginx makes with `SELF_SIGNED_HOST`. |
| `secrets` | `/run/secrets` (ro) | — | Files holding DB password, admin password, etc. The stack provides them, one file per secret. Mode 0400 is enough, because the containers read them as root. |

Docker creates a missing `data` or `modules` folder for root, and the container then gives it to the web server. If you create a folder yourself, set `LOCAL_USER_ID` and `LOCAL_GROUP_ID` to its owner. Mount nothing inside the code volume, because it is replaced with each new image.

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
        # The first start copies the code and creates the tables before
        # php-fpm runs, which takes minutes on a slow disk.
        start_period: 10m

nginx:
    healthcheck:
        test: ["CMD-SHELL", "curl -sf -H 'X-Forwarded-Proto: https' 'http://localhost/index.php?route=/login' -o /dev/null || exit 1"]
        interval: 10s
        timeout: 5s
        retries: 3
        start_period: 5m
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
`X-Forwarded-Proto` header is trusted. By default it trusts the host
itself and the networks in `172.16.0.0/12`, which Docker uses first.

Behind a reverse proxy / load balancer, set
`NGINX_TRUSTED_PROXIES=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16` (or
the specific CIDR of your proxy). Wildcards like `0.0.0.0/0` are
explicitly rejected at startup — the trust gate refuses to trust
everyone. Full reasoning in [`https-certs.md`](https-certs.md).

## What a start does

The `phpfpm` entrypoint does these steps at each start, in this order (see `main()` in `rootfs/docker-entrypoint.sh`):

1. **Code**: compares the id of the code in the image with the one in the code volume and replaces the code when they differ. It then links `data/` and the modules folder of webtrees to `/var/www/data` and `/var/www/modules`. It refuses a code volume that holds files of another layout, for example an installation with its data, see [Installations of an earlier version](upgrade.md#installations-of-an-earlier-version).
2. **Setup**: writes `data/config.ini.php` from the environment, creates or updates the tables and makes sure that there is an administrator. The start fails while webtrees has none and `WT_ADMIN_USER` is not set.
3. **SMTP rows** (with `WT_SMTP_HOST`): writes the `WT_SMTP_*` values into the `site_setting` table of webtrees.

## Minimal hand-written compose example

A working stack in one file.
Adjust to taste. Use Docker Compose 2.17 or later, as for an installation. Create the `secrets/` directory next to this file
before `docker compose up`.

```yaml
volumes:
    code:
    database:
    tls:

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
            # The first start creates the database, which takes minutes on a slow disk.
            start_period: 5m

    phpfpm:
        image: ghcr.io/magicsunday/webtrees-php:<webtrees version>-php<PHP version>
        depends_on:
            db:
                condition: service_healthy
                restart: true
        restart: unless-stopped
        environment:
            WEBTREES_AUTO_SEED: "true"
            MARIADB_HOST: db
            MARIADB_USER: webtrees
            MARIADB_PASSWORD_FILE: /run/secrets/mariadb_user
            MARIADB_DATABASE: webtrees
            WT_ADMIN_USER: admin
            WT_ADMIN_PASSWORD_FILE: /run/secrets/admin_password
        volumes:
            - code:/var/www/html
            - ./data:/var/www/data
            - ./modules:/var/www/modules
        secrets:
            - mariadb_user
            - admin_password
        healthcheck:
            test: ["CMD-SHELL", "pgrep php-fpm > /dev/null || exit 1"]
            interval: 5s
            timeout: 3s
            retries: 3
            start_period: 10m

    nginx:
        image: ghcr.io/magicsunday/webtrees-nginx:1.30-r3
        depends_on:
            phpfpm:
                condition: service_healthy
                restart: true
        restart: unless-stopped
        environment:
            SELF_SIGNED_HOST: "<address of the server>"
        ports:
            - "8443:443"
        volumes:
            - code:/var/www/html:ro
            - tls:/etc/nginx/tls
        healthcheck:
            test: ["CMD-SHELL", "curl -sf -H 'X-Forwarded-Proto: https' 'http://localhost/index.php?route=/login' -o /dev/null || exit 1"]
            interval: 10s
            timeout: 5s
            retries: 3
            start_period: 5m

secrets:
    mariadb_root:
        file: ./secrets/mariadb_root
    mariadb_user:
        file: ./secrets/mariadb_user
    admin_password:
        file: ./secrets/admin_password
```

Bring it up with:

```bash
mkdir -p secrets
openssl rand -hex 24 | tr -d '\n' > secrets/mariadb_root
openssl rand -hex 24 | tr -d '\n' > secrets/mariadb_user
openssl rand -hex 12 | tr -d '\n' > secrets/admin_password
chmod 0400 secrets/*
docker compose up -d
```

The compose `secrets:` mechanism mounts each file under
`/run/secrets/<name>` inside the container; `MARIADB_PASSWORD_FILE`
points at that path, so no password stands in the YAML or in the output of
`docker inspect`. The entrypoint reads the file into an environment variable
of the container, which the pages of webtrees cannot read.

webtrees reads the administrator password at the first start only. Read it with `cat secrets/admin_password`, sign in as `admin` and keep the password in a safe place or change it. After that you can remove `WT_ADMIN_USER`, `WT_ADMIN_PASSWORD_FILE` and the `admin_password` secret from the compose file, run `docker compose up -d` and then delete `secrets/admin_password`.

After the stack is healthy, webtrees is reachable at
`https://<address of the server>:8443/`. The browser warns once, because nginx made the certificate itself. Pretty-URLs (`WEBTREES_REWRITE_URLS=1`),
HTTPS termination, SMTP, BYOD external-db etc. all
map to the variables in [`env-vars.md`](env-vars.md).

## Cross-references

- [`env-vars.md`](env-vars.md), authoritative env-var inventory.
- [`byod.md`](byod.md), own database and own folders with the installer.
- [`https-certs.md`](https-certs.md), TLS / trusted-proxy details.
- [`../README.md`](../README.md), installation with the installer.
