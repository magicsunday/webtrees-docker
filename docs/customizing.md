# Customising your webtrees stack

This guide is for self-hosters who want to tweak the stack the wizard
generated. Maintainers working on the wizard, the images, or the compose
chain itself should read [`docs/developing.md`](developing.md) instead.

## `compose.override.yaml`

Docker Compose automatically merges a file named `compose.override.yaml`
sitting next to `compose.yaml`. Put every per-host customisation there:
extra services, environment overrides, volume bind-mounts, anything you
do not want to re-do after the next wizard run.

The wizard's `--force` flag overwrites `compose.yaml` and `.env`, but it
never touches `compose.override.yaml`. The same goes for any extra
files you add (custom nginx snippets, secrets, helper scripts).

### Higher PHP limits

The `phpfpm` entrypoint reads `PHP_MEMORY_LIMIT`, `PHP_POST_MAX_SIZE`,
`PHP_UPLOAD_MAX_FILESIZE`, `PHP_MAX_EXECUTION_TIME` and
`PHP_MAX_INPUT_VARS`. The wizard ships sensible defaults (128 MB memory,
128 MB up/post); bump them when a large GEDCOM or a chunky media import
needs more headroom.

```yaml
services:
    phpfpm:
        environment:
            PHP_MEMORY_LIMIT: 512M
            PHP_POST_MAX_SIZE: 256M
            PHP_UPLOAD_MAX_FILESIZE: 256M
            PHP_MAX_EXECUTION_TIME: "120"
```

### Custom nginx snippet

The bundled nginx image includes
`include /etc/nginx/conf.d/custom/*.conf;` inside the `server { }`
block. Drop your own `.conf` files into that directory to add headers,
rewrites, locations, rate limits — anything `nginx -t` accepts.

```yaml
services:
    nginx:
        volumes:
            - ./nginx/security-headers.conf:/etc/nginx/conf.d/custom/security-headers.conf:ro
```

A minimal `nginx/security-headers.conf`:

```nginx
add_header X-Frame-Options "SAMEORIGIN" always;
add_header Referrer-Policy "strict-origin-when-cross-origin" always;
```

### External database

To run against an existing MariaDB / MySQL server in either standalone
or dev mode, pass the `--use-external-db` family on the install
command line. The wizard drops the bundled `db` service entirely,
bind-mounts your operator-supplied password file into phpfpm, and
runs a TCP-reachability probe before render so an unreachable host
fails fast. Full walk-through with `GRANT` snippet, all five flags
and the failure-modes table: [`byod.md`](byod.md).

### Your own webtrees modules

Webtrees discovers custom modules under
`/var/www/html/vendor/fisharebest/webtrees/modules_v4/`. Bind-mount a
host directory there to drop modules in without rebuilding the image.
Modules added this way live on the host. Keep a backup of that
directory as well as the installation data.

```yaml
services:
    phpfpm:
        volumes:
            - ./modules:/var/www/html/vendor/fisharebest/webtrees/modules_v4
    nginx:
        volumes:
            - ./modules:/var/www/html/vendor/fisharebest/webtrees/modules_v4:ro
```

The `full` edition also brings the Magic-Sunday charts, in a folder of its
own at `/var/www/html/bundled_modules/`. They stay available next to your
modules. A copy of such a chart in your `modules` directory replaces the
bundled one, so you can run a newer version. An app volume that has no such
folder holds the charts below `vendor/`. On webtrees 2.1 the bind-mount hides
them there, and on webtrees 2.2 they win over your copy.

## Backup

### Daily snapshot

The commands below cover the bundled MariaDB database and media only.
They are **not a complete backup**. Also back up `data/` from the app
volume, which contains `config.ini.php` and any SQLite database, plus
your Compose files, `.env` and any secrets. For SQLite, take the snapshot
with webtrees stopped or use a consistent SQLite backup. Keep media and
any separate database in the backup, and test the restore on a disposable
stack before relying on it. Do not remove the app volume.

Run the commands in the directory of your `compose.yaml` while the stack is
running:

```bash
(
# The backups hold private data, so only your own account may read them.
umask 077

# Database. The command reads the root password from the secrets volume,
# which is mounted inside the container.
docker compose exec -T db sh -c \
    'MYSQL_PWD="$(cat /secrets/mariadb_root_password)" mariadb-dump -uroot \
        --single-transaction --quick "$MARIADB_DATABASE"' \
    | gzip > "backup-$(date +%F).sql.gz"

# Media files. The archive takes them from the volume that the phpfpm
# container uses, whatever its name is.
docker compose exec -T phpfpm \
    tar -C /var/www/html/data/media -czf - . > "media-$(date +%F).tar.gz"
)
```

The wizard also writes a `Makefile` with `make backup` and `make restore`.
These targets cover the database only.

Look into both files before you rely on them:

```bash
gunzip < "backup-$(date +%F).sql.gz" | tail -n 1    # "-- Dump completed on ..."
tar -tzf "media-$(date +%F).tar.gz" | head
```

A media archive that lists nothing but `./` is empty. Check a script of your
own that names the volume `$(basename "$PWD")_media`. In a directory with
capital letters or dots, or with a project name of your own, that is not the
volume of the stack. Docker then creates an empty one, and the archive holds
no files although the command reports no error. Older backups can be readable
for other accounts of the host, `chmod 600` on the files changes that.

### Restore

These examples restore bundled MariaDB and media only. They do not
restore the app volume or a SQLite database. The stack has to exist, so
start a new one once before you restore into it.

```bash
# Stop webtrees, so that it does not see a half-imported database. The
# database has to keep running.
docker compose stop nginx phpfpm

# Database
gunzip < backup-2026-05-12.sql.gz \
    | docker compose exec -T db sh -c \
        'MYSQL_PWD="$(cat /secrets/mariadb_root_password)" mariadb -uroot \
            --one-database "$MARIADB_DATABASE"'

# Media. The files keep the user ID that they had in the backup.
docker compose run --rm -T --no-deps --entrypoint tar phpfpm \
    --numeric-owner -C /var/www/html/data/media -xzf - < media-2026-05-12.tar.gz
```

Start webtrees again when no command reported an error:

```bash
docker compose up -d
```

Keep `--one-database`. A dump that was made with `--all-databases` also
contains the database accounts. Without the option its restore replaces the
accounts of the stack. When the dump comes from a stack with other secrets,
the passwords no longer match then.

An early image could set up webtrees without its default rows, see
[`env-vars.md`](env-vars.md#first-boot-only-semantics). The container start
adds them once and remembers that outside of the database. After a restore of
a backup from before that start, let it check again. When the first command
reports that the file does not exist, there is nothing to do.

```bash
docker compose exec phpfpm sed -i d /var/www/html/.webtrees-bootstrapped
docker compose restart phpfpm
```

This also sets the default privacy rules for new trees back to the values of
webtrees. If you had changed them, check them in the control panel
afterwards.

### Scheduling

A simple cron entry wrapping a shell script keeps things sustainable.
Drop a `backup.sh` next to your `compose.yaml`. Start it with
`#!/usr/bin/env bash` and `set -euo pipefail`, so that a failed dump ends the
script with an error, and put the commands from above below it. Then:

```cron
# Daily at 03:30, prune snapshots older than 14 days
30 3 * * *  cd /srv/webtrees && ./backup.sh >> backup.log 2>&1
```

systemd `OnCalendar=daily` timers work just as well; pick whichever
fits the host. Either way, store the resulting tarballs off the
machine — a backup on the same disk as the live data is not a backup.

## Per-environment configuration

A handful of variables are read straight out of `.env` at compose time.
The wizard writes some of them. Add the others by hand when you need them:

| Variable | Purpose |
|---|---|
| `ENFORCE_HTTPS` | `TRUE` forces HTTPS redirects in nginx + webtrees. With `--mode standalone` the wizard writes `TRUE` with Traefik and `FALSE` in standalone proxy mode. See the **Wizard state** section below for what a later run keeps. After a move from Traefik to standalone the value stays `TRUE` until you pass `--no-https` or run `make switch-http`. `--mode standalone` rejects `--no-https --proxy traefik` because the rendered Traefik router still terminates TLS at the edge. Runtime fallback when the key is unset is `FALSE`. See the **HTTPS trust gate** section below for which proxies are allowed to flip the redirect off via `X-Forwarded-Proto`. Cert provisioning itself is a separate concern, see [`https-certs.md`](https-certs.md). To flip the value after the installation, run `make switch-https` (or `make switch-http`) from the install directory, see below. |
| `WEBTREES_VERSION` | The webtrees version, written by the wizard. Editing it on an existing installation upgrades nothing, upgrades are temporarily disabled, see [`upgrade.md`](upgrade.md). |
| `EXTERNAL_DB_*` | Five-key set (`HOST`, `PORT`, `NAME`, `USER`, `PASSWORD_FILE`) populated when the install was run with `--use-external-db`. The bundled `db` service is dropped from `compose.yaml`; phpfpm reads these via `${EXTERNAL_DB_*}` substitution. See [`byod.md`](byod.md). |
| `APP_PORT` | Host port published by the standalone overlay (default `28080` — the 28k range stays out of the 80/8080 drive-by-scan band; override with `--port`). |
| `WEBTREES_REWRITE_URLS` | `1` enables webtrees pretty URLs (`/tree/.../individual/...` instead of `?route=...`); `0` keeps query-string routing. The wizard wires this from `--pretty-urls`. The entrypoint applies it on first boot only (gated on the `.webtrees-bootstrapped` marker inside the app volume); webtrees has no admin-UI toggle for `rewrite_urls`. To flip the value post-install, run `docker compose exec phpfpm php /var/www/html/public/index.php config-ini --rewrite-urls` (or `--no-rewrite-urls`). This needs webtrees 2.2 or later. On the 2.1 line set `rewrite_urls` in `data/config.ini.php` to `1` or `0`. |
| `MARIADB_HOST` / `MARIADB_PORT` | Override when you point at an external database (see above). |

### Switching HTTPS on or off after install

The end-user Makefile ships two targets that flip `ENFORCE_HTTPS` in
your `.env` and restart the two services that read it (nginx for the
301 redirect, phpfpm for HSTS / cookie-secure flags). Volumes — and
therefore database, media, and the webtrees install itself — survive
the restart.

```bash
make switch-https     # first-time HTTP install → HTTPS
make switch-http      # rollback to plain HTTP
```

Both targets are idempotent (running `switch-https` twice is a no-op)
and refuse loud if `.env` is missing — they only operate on a
wizard-rendered install, not a hand-rolled compose stack. For the
hand-rolled case, edit `ENFORCE_HTTPS` in your own `.env` and run
`docker compose up -d --force-recreate --no-deps nginx phpfpm`
yourself — the Makefile targets only encode that exact sequence.

When switching to HTTPS, make sure your reverse proxy (Traefik / Caddy
/ nginx-on-host) is already terminating TLS — the webtrees stack
itself doesn't provision certs. See [`https-certs.md`](https-certs.md)
for the Traefik + ACME and bring-your-own-cert workflows.
The HTTPS trust gate below explains which proxies are allowed to
forward `X-Forwarded-Proto: https` and skip the in-container 301
redirect.

### HTTPS trust gate

With `ENFORCE_HTTPS=TRUE`, nginx normally issues a 301 redirect from
HTTP to HTTPS. A reverse proxy (Traefik, Caddy, nginx-on-host,
Cloudflare tunnel, …) that has already terminated TLS can short-circuit
the redirect by forwarding `X-Forwarded-Proto: https`. To prevent any
client on the LAN from spoofing that header against a directly-reachable
nginx port, the gate trusts the header only from a fixed CIDR set:

| Trusted by default | Why |
|---|---|
| `127.0.0.0/8`, `::1/128` | Local probes inside the container (healthcheck). |
| `172.16.0.0/12` | Docker's default user-bridge range — compose projects, the bundled Traefik overlay. |
| `fc00::/7` | IPv6 ULA, the range Docker uses for IPv6 networks. |

`10.0.0.0/8` and `192.168.0.0/16` are intentionally **not** in default
trust: these are common home/office LAN ranges, so trusting them would
re-open the spoof path whenever nginx is published onto a LAN-reachable
port.

If your reverse proxy lives on a custom Docker network outside
`172.16.0.0/12` (e.g. `--subnet=10.42.0.0/16`), the redirect will fire
for every request and the browser will loop. Set `NGINX_TRUSTED_PROXIES`
to extend the trust set:

```dotenv
# .env or compose env block
NGINX_TRUSTED_PROXIES=10.42.0.0/16
# multiple CIDRs:
NGINX_TRUSTED_PROXIES=10.42.0.0/16,192.168.10.0/24
```

The entrypoint rewrites
`/etc/nginx/includes/trust-proxy-extra.conf` on every container start
into a second `geo` block whose CIDRs are OR-merged with the baked
defaults into `$trusted_proxy`. The checked-in file is byte-identical to
the placeholder rendered for an empty variable, so the development
stack, which bind-mounts `rootfs/etc/nginx/includes`, leaves the working
tree unchanged until you set `NGINX_TRUSTED_PROXIES`. Hard rules
enforced by the entrypoint (fail-closed — startup aborts loudly on violation):

| Refusal | Why |
|---|---|
| Value longer than 4 KiB or more than 256 entries | DoS shield against a copy-paste accident or a compromised env source. |
| Characters outside `[0-9a-fA-F.:/,\s]` | nginx-directive injection vector — a newline inside one comma chunk could otherwise inject `default 1;` into the geo block and trust every client. |
| Wildcard CIDR (`0.0.0.0/0`, `::/0`, anything ending in `/0`) | Trusts every client, defeating the gate. |
| Prefix length outside `/0..32` (IPv4) or `/0..128` (IPv6) | nginx would refuse the rendered config anyway; failing here surfaces a clear entrypoint error. |
| `nginx -t` failure on the rendered file | Duplicate CIDR, garbled IPv6 form, or any other late-stage rejection is attributed to this script, not to an opaque master-process crash. |

If you need to *remove* one of the baked default CIDRs (rare — operators
on networks colliding with `172.16.0.0/12` who can't move) the env var
is insufficient because the design is additive. Bind-mount a
replacement `trust-proxy-map.conf` instead:

```yaml
services:
  nginx:
    volumes:
      - ./trust-proxy-map.conf:/etc/nginx/includes/trust-proxy-map.conf:ro
```

Move the reverse proxy onto a network in `172.16.0.0/12` as a third
option — `docker network create traefik` without `--subnet` uses the
default pool.

**Sibling-container caveat:** the trust set covers `172.16.0.0/12`, which
is the entire Docker user-bridge range. Every container in the same
compose project (or any other container the operator runs in the same
docker network) shares that range and is therefore trusted by the gate.
A backup sidecar, an exporter, a third-party plugin image, or anything
pulled by an auto-updater can issue `curl -H 'X-Forwarded-Proto: https'
http://nginx/` and reach PHP-FPM with `HTTPS=on` even when no real TLS
termination happened. This is an inherent docker-network trust boundary,
not something the gate can close — treat every sibling container as
having the same secrets nginx serves. The bundled Traefik overlay is the
intended trusted peer; audit anything else you add to the stack.

**Userland-proxy caveat:** when Docker runs in legacy `userland-proxy`
mode (the default on Docker Desktop and some non-iptables Linux setups),
inbound traffic to a published port is SNAT-rewritten to the docker
bridge gateway (e.g. `172.17.0.1`). nginx then sees a trusted source IP
for every external request, and the trust gate cannot distinguish a
legitimate Traefik forward from a LAN attacker's spoofed header. The
mitigation is to switch Docker to `userland-proxy=false` so iptables DNAT
preserves the real client IP — standard on Linux Docker Engine; needs an
explicit `daemon.json` setting on Docker Desktop.

### Wizard state

A later run of the wizard writes `.env` anew, so repeat your edits after it.
What the run takes over from the existing file depends on the mode:

- `--mode standalone` keeps the value of `ENFORCE_HTTPS` in standalone proxy
  mode.
- `--mode dev` uses many of the values as defaults of its prompts and also
  keeps the value of `ENFORCE_HTTPS`. A run without prompts keeps the value
  of `ENFORCE_HTTPS` only.

In both modes `--no-https` takes precedence over the value in the file.

If you skip the wizard entirely, your hand-roll reference is the
repo-root `.env.dist`. Each variable carries an inline comment with
its default; you'll see dev-only and proxy-only scopes flagged where
they apply. For an at-a-glance map (every variable → consumer file →
default + any naming collisions worth knowing) see
[`docs/env-vars.md`](env-vars.md).

## When things go wrong

- **Stack stays unhealthy** — `docker compose logs phpfpm` and
  `docker compose logs nginx` surface bad config almost immediately;
  the `db` container's first boot takes 30-60 s before it reports
  healthy.
- **Admin password lost** — the wizard prints it once in the install
  banner and does not save it to disk. Reset via the webtrees CLI
  inside the container:
  `docker compose exec phpfpm php /var/www/html/public/index.php user admin --password=newpass`.
  This needs webtrees 2.2 or later, the 2.1 line has no command line.
- **Override not picked up** — Compose only merges
  `compose.override.yaml` when the filename matches exactly. Check
  `docker compose config` to see the effective merged stack.

## Related

- [`upgrade.md`](upgrade.md) — updating to a new webtrees release,
  keeping an installation and a development setup apart, choosing a
  webtrees line.
