# Customizing and backup

This guide is for the owner of an installation. Run the commands in its folder. Most settings are lines in `.env`, listed in [`env-vars.md`](env-vars.md). After a change run `docker compose up -d --wait`.

## `compose.override.yaml`

Changes to the containers belong in `compose.override.yaml`. Docker Compose reads it last, and an update leaves it alone. Every other compose file is replaced by an update. The file begins with an empty list of services, `services: {}`. Replace this line with your own one:

```yaml
services:
    phpfpm:
        volumes:
            - /volume1/scans:/var/www/data/media/scans
```

`docker compose config --quiet` shows whether the file is correct. The command without `--quiet` prints the whole result, with the passwords.

### Custom nginx snippet

nginx reads every file `/etc/nginx/conf.d/custom/*.conf` inside its `server` block. Put your own files there to add headers, rewrites or locations:

```yaml
services:
    nginx:
        volumes:
            - ./nginx/headers.conf:/etc/nginx/conf.d/custom/headers.conf:ro
```

```nginx
add_header X-Frame-Options "SAMEORIGIN" always;
```

## Your own modules

Unpack a module into the folder `modules/`, so that `modules/<name>/module.php` exists, and restart PHP:

```bash
docker compose restart phpfpm
```

webtrees turns a new module on by itself. The control panel can turn it off. A backup contains the folder.

The standard image brings charts of its own. A copy of such a chart in `modules/` replaces the one of the image, so you can run a newer version.

## Backup

```bash
./webtrees backup
```

The command creates a folder in `backup/` that only you can read. Its name ends in `.incomplete` until everything is there, so a folder without this ending is complete.

| File | Content |
|---|---|
| `database.sql.gz` or `database.sqlite.gz` | The database |
| `data.tar.gz` | The folder `data/` without the cache and the pictures |
| `media.tar.gz` | The pictures and documents |
| `modules.tar.gz` | Your own modules |
| `env`, `compose*.yaml`, `webtrees` | The settings and the files of the installation |

`./webtrees backup --database-only` leaves out the archives with data, pictures and modules.

A backup on the same disk does not help when the disk breaks. Copy the folder `backup/` to another device. It holds private data and passwords, so keep the copy safe as well.

### Restore

```bash
./webtrees restore backup/<folder>
```

The command checks the backup, asks once and saves the present database. Then it replaces the database and the files. Files that were added after the backup stay. The settings in `.env` stay as they are, and the command says when those of the backup differ. Only the way back from an update can change `WEBTREES_IMAGE` and `WEBTREES_TAG`, so that the former version starts. A folder that is mounted read-only keeps its files.

If the present database is broken and cannot be saved, add `--skip-backup`.

To move to another computer, make a full backup with `./webtrees backup`. The backup of an update is not enough, because it holds the database only and needs the images of this computer. Then install webtrees on the other one in an empty folder. If the `.env` of the old installation has a line `WEBTREES_TABLE_PREFIX`, write the same one into the new `.env` before. If it has a line `WEBTREES_BASE_URL` or `DOMAIN`, give the new `.env` one of the two with the new address, because the backup brings the former address along. Then copy the folder of the backup into its `backup/` and restore it. Take over lines that you need from the file `env` of the backup, but keep the new `MARIADB_PASSWORD` and `MARIADB_ROOT_PASSWORD`. The backup has to come from the same kind of database, SQLite or MariaDB, and from the same or an earlier version of webtrees.

### Every night

A line for `crontab -e` makes a backup every night and removes folders that are older than two weeks:

```cron
30 3 * * *  cd /home/me/webtrees && ./webtrees backup && find backup -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -r {} +
```

On a NAS use its task scheduler for the same command.

## HTTPS

webtrees is served over HTTPS only, see [`https-certs.md`](https-certs.md) for the ways. `ENFORCE_HTTPS=TRUE` in `.env` lets nginx send visitors from `http` to `https`, which matters behind a proxy. It is on with `compose.https.yaml` and `compose.traefik.yaml` and off otherwise. Only `TRUE` turns it on, in capital or small letters.

## HTTPS trust gate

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

If your reverse proxy lives on a Docker network outside
`172.16.0.0/12` (e.g. `--subnet=10.42.0.0/16`), the redirect will fire
for every request and the browser will loop. On a host with many networks
Docker also gives out addresses from `192.168.0.0/16`. With `compose.traefik.yaml`
this range is trusted as well, because nginx then has no port of its own. Set `NGINX_TRUSTED_PROXIES`
to extend the trust set:

```dotenv
# .env or compose env block
NGINX_TRUSTED_PROXIES=10.42.0.0/16
# multiple CIDRs:
NGINX_TRUSTED_PROXIES=10.42.0.0/16,192.168.10.0/24
```

With this line nginx also takes the address of the visitor from the `X-Forwarded-For` header of a trusted proxy, so the log and webtrees see the visitor and not the proxy. webtrees needs that address to let the robots of search engines in. `compose.traefik.yaml` sets the value, behind an own proxy set it yourself.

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

`docker network inspect <name>` shows the addresses of a network.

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

## When things go wrong

- **webtrees does not start.** `docker compose logs --tail 100 phpfpm` shows the reason, `docker compose logs --tail 100 db` the one of the database. The first start takes some minutes on a slow disk.
- **The password of the administrator is lost.** With webtrees 2.2 this command asks for a new one, `admin` is the name of the user:

  ```bash
  docker compose exec phpfpm su www-data -s /bin/sh -c 'printf "New password: "; read -rs new; echo; php /var/www/html/public/index.php user admin --password="$new"'
  ```

  webtrees 2.1 has no command for it. There another administrator can set it, or the link on the sign-in page sends a mail when a mail server is set up.
- **A change in `.env` has no effect.** Run `docker compose up -d --wait`. The command `docker compose restart` does not read the file again.
- **A change in `compose.override.yaml` has no effect.** The line `COMPOSE_FILE` in `.env` has to name the file as its last entry.

## Related

- [`upgrade.md`](upgrade.md), updating webtrees and choosing a version
- [`env-vars.md`](env-vars.md), all settings
- [`byod.md`](byod.md), own database and own folders
