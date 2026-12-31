# Webtrees Self-Host

[![Build](https://img.shields.io/github/actions/workflow/status/magicsunday/webtrees-docker/build.yml?branch=main&label=build)](https://github.com/magicsunday/webtrees-docker/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/magicsunday/webtrees-docker?label=release)](https://github.com/magicsunday/webtrees-docker/releases/latest)
[![License](https://img.shields.io/github/license/magicsunday/webtrees-docker)](LICENSE)
[![webtrees](https://img.shields.io/badge/webtrees-2.1.29%7C2.2.9-blue)](https://www.webtrees.net/)
[![PHP](https://img.shields.io/badge/PHP-8.5-787CB5)](dev/versions.json)

Run [webtrees](https://www.webtrees.net/), the web application for family trees, on your own NAS, server or computer. One command installs it, one command updates it, and your pictures and documents lie in a normal folder.

## Before you start

You need Docker with Docker Compose 2.17 or later.

- **NAS (Synology, QNAP, Ugreen and others)**: install the package "Docker" or "Container Manager" from the app store of the NAS and turn on SSH access.
- **Linux server**: follow the [installation guide of Docker](https://docs.docker.com/engine/install/).
- **Mac or Windows**: install [Docker Desktop](https://www.docker.com/products/docker-desktop/) and start it. Under Windows run the commands of this page in the terminal of a Linux distribution such as Ubuntu (WSL).

## Install

Create a folder, go there and run the installer. On a NAS or a server do it over SSH.

```bash
mkdir webtrees && cd webtrees
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install | bash
```

If your user may not use Docker, write `sudo bash` in place of `bash` at the end.

The installer asks where webtrees should be reachable, and for the name and the email address of the administrator. The first start takes some minutes. Then you see the address and the password:

```text
webtrees runs
Address:   https://192.168.1.50:28443
           The browser warns once, because webtrees made the certificate itself. Confirm the exception.
User:      admin
Password:  0123456789abcdef0123
Folder:    /home/me/webtrees
Update:    cd /home/me/webtrees && ./webtrees update
```

**The password is shown only once and is stored nowhere, so write it down.** Open the address in your browser and sign in.

webtrees is served over HTTPS only. In the home network it makes its own certificate, so every browser warns at the first visit. Choose the way to go on anyway, the browser remembers it.

## A public site with its own domain

Point the DNS entry of your domain at the server, make sure that ports 80 and 443 are free and reachable from outside, then run the installer and answer the first question with `2`, or name the domain at once:

```bash
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install | bash -s -- --domain tree.example.org
```

The certificate comes by itself and is renewed by itself. More in [HTTPS and certificates](docs/https-certs.md).

You want to read the script before? Open [the address of the installer](https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install) in your browser, save it as `install` in the folder and run `bash install`.

## Your folder

| Name | Content |
|---|---|
| `webtrees` | The script for backup, restore and update |
| `.env` | All settings, with the passwords of the database. Only you can read it |
| `data/` | Configuration and, below `media/`, your pictures and documents |
| `modules/` | Modules that you add yourself |
| `backup/` | Your backups |
| `compose.yaml`, `compose.*.yaml` | The description of the containers. An update replaces these files |
| `compose.override.yaml` | Your own changes to the containers. An update leaves this file alone |

The code of webtrees comes from the image and needs no backup. The database lies in a volume that Docker manages.

## Everyday tasks

Run the commands in the folder of the installation. If the installer needed `sudo`, these commands need it as well.

| Task | Command |
|---|---|
| Update webtrees | `./webtrees update` |
| Make a backup | `./webtrees backup` |
| Bring a backup back | `./webtrees restore <folder in backup/>` |
| Stop | `docker compose stop` |
| Start, also after a change in `.env` | `docker compose up -d --wait` |
| Look at the messages | `docker compose logs --tail 100` |

An update saves the database before. If the new version does not start, the command that brings the old state back stands at the end of the output. More about it in [Updating webtrees](docs/upgrade.md) and [Backup](docs/customizing.md#backup).

## Settings

All settings stand in the file `.env`. Change a line and run `docker compose up -d --wait`. The installer keeps a file `.env` that lies in the folder before the first start and adds only what is missing, so you can prepare everything there.

| What you want | Line in `.env` |
|---|---|
| Another port in the home network | `APP_PORT=8443`. If there is a line `WEBTREES_BASE_URL`, change the port in it as well |
| Larger uploads | `PHP_UPLOAD_MAX_FILESIZE=256M` and `PHP_POST_MAX_SIZE=256M`. The web server accepts no more than that |
| More memory for a large tree | `PHP_MEMORY_LIMIT=512M` |
| Readable addresses such as `/tree/smith` | `WEBTREES_REWRITE_URLS=1` and the address of the site, for example `WEBTREES_BASE_URL=https://192.168.1.10:28443`. With a line `DOMAIN` leave `WEBTREES_BASE_URL` out |
| Stay on webtrees 2.1 | `WEBTREES_TAG=2.1`, before the first start |
| Exactly one version | `WEBTREES_TAG=<webtrees version>-php<PHP version>` with a pair from [`dev/versions.json`](dev/versions.json) |
| webtrees without the additional charts | `WEBTREES_IMAGE=ghcr.io/magicsunday/webtrees-php` |
| Sending mails | The lines `WT_SMTP_…` in [docs/env-vars.md](docs/env-vars.md) |

Write a value with `$`, `#`, a quote or a space in single quotes, for example `MARIADB_PASSWORD='my $ecret'`.

These settings choose another way of running. Write them into `.env` before the first start:

| What you want | Line in `.env` | Guide |
|---|---|---|
| No database server, enough for a small tree | `SQLITE_DBNAME=webtrees` | |
| Your own MariaDB or MySQL server | `MARIADB_HOST`, `MARIADB_PASSWORD` and more | [docs/byod.md](docs/byod.md) |
| Pictures from a folder that exists already | `WEBTREES_MEDIA_DIR=/path/to/pictures` | [docs/byod.md](docs/byod.md) |
| A domain through your Traefik | `DOMAIN=tree.example.org` and `TRAEFIK_CERTRESOLVER=<name>` | [docs/proxy-traefik.md](docs/proxy-traefik.md) |
| Another proxy of your own in front | `COMPOSE_FILE` with `compose.publish.yaml` | [docs/https-certs.md](docs/https-certs.md#an-own-proxy-in-front) |

The standard image also contains the fan chart, the pedigree chart and the descendants chart, with the versions in [`setup/composer-full-2.2.json`](setup/composer-full-2.2.json) and [`setup/composer-full-2.1.json`](setup/composer-full-2.1.json). To add a module of your own, unpack it into `modules/` and run `docker compose restart phpfpm`.

## Portainer

Portainer can run webtrees as a stack straight from this repository, see [docs/portainer.md](docs/portainer.md).

## Help

- **The port is in use.** A domain needs ports 80 and 443. In the home network run the installer again with another port: `curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install | bash -s -- --port 8444`. Nothing was written before.
- **"You may not use Docker".** Use `sudo bash` in the command. On Linux you can also add your user to the group with `sudo usermod -aG docker "$USER"`, then sign out and in again.
- **The installation broke off.** Run the same command again in the same folder. It keeps the settings and goes on. If it stops with a table that `already exists`, the break came while webtrees created its tables, and it needs an empty database. Remove only what this first start created, never a database that held a family tree before. With the database that comes along, `docker compose down --volumes` stops it and removes it. If `.env` has a line `WEBTREES_DATABASE_DIR`, the database lies in that folder, so empty the folder as well, on Linux with `sudo`. With SQLite, delete the file that ends in `.sqlite` in `data/` or in the folder of `WEBTREES_DATA_DIR`. On a database server of your own, delete nothing there. Create a new, empty database as [Own database, own folders](docs/byod.md) shows and name it in `MARIADB_DATABASE` in `.env`. Then run the installer again.
- **The password of the administrator is lost.** See [When things go wrong](docs/customizing.md#when-things-go-wrong).
- **The address does not answer from another device.** `localhost` works only on the computer itself. Use its address in the home network, which your router shows.
- **Docker cannot load the images.** Check whether your network blocks `ghcr.io`. `docker pull ghcr.io/magicsunday/webtrees-php-full:2.2` shows the reason.

An installation that was made with an earlier version of the installer cannot be updated, see [Updating webtrees](docs/upgrade.md#installations-of-an-earlier-version).

## More guides

- [Customizing and backup](docs/customizing.md)
- [All settings](docs/env-vars.md)
- [Own database, own folders](docs/byod.md)
- [HTTPS and certificates](docs/https-certs.md), [Traefik](docs/proxy-traefik.md)
- [Your own compose file without the installer](docs/diy.md)
- [Developing modules](docs/developing.md)

## Developing modules

Clone this repository and set up the development environment there:

```bash
git clone https://github.com/magicsunday/webtrees-docker.git webtrees-development
cd webtrees-development
make install
make up
```

The guide is [docs/developing.md](docs/developing.md). If the computer already has an installation, read [One folder, one mode](docs/upgrade.md#one-folder-one-mode) first.

## Contributing

The standards of the project are in [`CONTRIBUTING.md`](CONTRIBUTING.md). AI coding agents start at [`AGENTS.md`](AGENTS.md).

## Security & image provenance

The published `webtrees-php` / `webtrees-php-full` images are an **immutable
packaging** of an upstream webtrees release and its **upstream-pinned**
transitive dependencies. We bundle that dependency set verbatim — we do not
choose those versions and cannot change a pin without an upstream release. A
published image can therefore carry a dependency with a known advisory (for
example a transitive CVE pinned by the bundled webtrees version). Dependency
CVEs are tracked upstream, not patched here.

Rather than maintaining a hand-written, always-stale per-CVE list, every image
ships a machine-readable vulnerability surface:

- **SBOM + provenance attestation** on each image (all editions, every arch).
  Standard vulnerability scanners and registry-native scanning map the exact
  bundled dependency set onto the *current* advisory database automatically,
  with zero manual maintenance.
- A **non-fatal vulnerability scan** runs in the build and publishes its report
  to the GitHub job summary, so the bundled-dependency advisory state is
  discoverable without reading raw build logs.

The image build has **no hard gate** on advisories: it must faithfully reproduce the released webtrees version even when an upstream-pinned dependency carries a CVE, so the scan never blocks a build. A scheduled check of the repository does fail on an advisory that the manifests in `setup/` do not list. Images are continuously rebuilt to follow upstream releases and base-image / digest movement; consume the attached SBOM with your own scanner for the up-to-date advisory state.

## License

MIT — see [LICENSE](LICENSE).
