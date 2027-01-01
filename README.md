# Webtrees Self-Host

[![Build](https://img.shields.io/github/actions/workflow/status/magicsunday/webtrees-docker/build.yml?branch=main&label=build)](https://github.com/magicsunday/webtrees-docker/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/magicsunday/webtrees-docker?label=release)](https://github.com/magicsunday/webtrees-docker/releases/latest)
[![License](https://img.shields.io/github/license/magicsunday/webtrees-docker)](LICENSE)
[![webtrees](https://img.shields.io/badge/webtrees-2.1.29%7C2.2.9-blue)](https://www.webtrees.net/)
[![PHP](https://img.shields.io/badge/PHP-8.5-787CB5)](dev/versions.json)

Run [webtrees](https://www.webtrees.net/), the web application for family trees, on your own NAS, server or computer. One command installs it, one command updates it, and your pictures and documents lie in a normal folder.

## Before you start

You need Docker with Docker Compose 2.17 or later.

- **NAS (Synology, QNAP, Ugreen and others)**: install the package "Docker" or "Container Manager" from the app store of the NAS and turn on SSH access. Then open a terminal on your computer and type `ssh <user>@<address of the NAS>`.
- **Linux server**: follow the [installation guide of Docker](https://docs.docker.com/engine/install/).
- **Mac or Windows**: install [Docker Desktop](https://www.docker.com/products/docker-desktop/) and start it. Under Windows run all commands of these guides in the terminal of a Linux distribution such as Ubuntu (WSL).

## Install

Create a folder, go there and run the installer. On a NAS or a server do it over SSH.

```bash
mkdir webtrees && cd webtrees
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install | bash
```

If your user may not use Docker, write `sudo bash` in place of `bash` at the end.

To read the script first, open [its address](https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install) in your browser, save it as `install` in the folder and run `bash install`.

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

Browsers reach webtrees over HTTPS. In the home network it makes its own certificate, so every browser warns at the first visit. Choose the way to go on anyway, the browser remembers it.

## A public site with its own domain

Point the DNS entry of your domain at the server, make sure that ports 80 and 443 are free and reachable from outside, then run the installer and answer the first question with `2`, or name the domain at once:

```bash
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install | bash -s -- --domain tree.example.org
```

The certificate comes by itself and is renewed by itself. More in [HTTPS and certificates](docs/https-certs.md).

## Your folder

| Name | Content |
|---|---|
| `webtrees` | The script for start, stop, logs, backup, restore and update |
| `.env` | All settings, with the passwords of the database. Only you can read it |
| `data/` | Configuration, below `media/` your pictures and documents, and with SQLite the database |
| `modules/` | Modules that you add yourself |
| `backup/` | Your backups |
| `compose.yaml`, `compose.*.yaml` | The description of the containers. An update replaces these files |
| `compose.override.yaml` | Your own changes to the containers. An update leaves this file alone |

The code of webtrees comes from the image and needs no backup. The database lies in a volume that Docker manages. With SQLite it is a file in `data/`, with your own database server it lies there.

## Everyday tasks

Run the commands in the folder of the installation. If the installer needed `sudo`, these commands need it as well.

| Task | Command |
|---|---|
| Update webtrees | `./webtrees update` |
| Make a backup of database, pictures, modules and settings | `./webtrees backup` |
| Bring a backup back | `./webtrees restore backup/<folder>` |
| Stop webtrees, all data stays | `./webtrees stop` |
| Start webtrees, also after a change in `.env` | `./webtrees start` |
| Show the last messages | `./webtrees logs` |

webtrees starts again by itself with Docker after a restart of the computer, unless you stopped it with `./webtrees stop`.

An installation that has no `./webtrees start`, `stop` and `logs` yet gets them with an update, see [Updating webtrees](docs/upgrade.md#update).

An update saves the database before. If the new version does not start, the command that brings the old state back stands at the end of the output. More in [Updating webtrees](docs/upgrade.md) and [Backup](docs/customizing.md#backup).

## Settings

Settings stand in the file `.env`. After a change run `./webtrees start`. The installer keeps a file `.env` that lies in the folder before the first start and adds only what is missing, so you can prepare everything there.

Some lines need care:

- To change `WEBTREES_TAG`, run `./webtrees update` and not `./webtrees start`, because only the update saves the database before.
- Never change the database passwords or the table prefix of a running installation.
- The `WT_ADMIN_…` lines only create the first administrator, so changing them does nothing.
- Removing a line does not always undo it. webtrees keeps the stored address of the site and the stored setting for readable addresses. To turn readable addresses off, write `WEBTREES_REWRITE_URLS=0`.

| What you want | Line in `.env` |
|---|---|
| Another port in the home network | `APP_PORT=8443`. If there is a line `WEBTREES_BASE_URL`, change the port in it as well |
| Larger uploads | `PHP_UPLOAD_MAX_FILESIZE=256M` and `PHP_POST_MAX_SIZE=256M`. The web server accepts no more than that |
| More memory for a large tree | `PHP_MEMORY_LIMIT=512M` |
| Readable addresses such as `/tree/smith` | `WEBTREES_REWRITE_URLS=1` and the address of the site, for example `WEBTREES_BASE_URL=https://192.168.1.10:28443`. With a line `DOMAIN` leave `WEBTREES_BASE_URL` out |
| Stay on webtrees 2.1 | `WEBTREES_TAG=2.1`, before the first start |
| Exactly one version | `WEBTREES_TAG=<webtrees version>-php<PHP version>` with a pair from [`dev/versions.json`](dev/versions.json) |
| webtrees without the additional charts | `WEBTREES_IMAGE=ghcr.io/magicsunday/webtrees-php` |
| Sending mails | The lines `WT_SMTP_…` in [all settings](docs/env-vars.md) |

Write a value with `$`, `#`, a quote or a space in single quotes, for example `MARIADB_PASSWORD='my $ecret'`.

These settings choose another way of running. Write them into `.env` before the first start:

| What you want | Line in `.env` | Guide |
|---|---|---|
| No database server, enough for a small tree | `SQLITE_DBNAME=webtrees` | |
| Your own MariaDB or MySQL server | `MARIADB_HOST`, `MARIADB_PASSWORD` and more | [Your own database and folders](docs/byod.md) |
| Pictures from a folder that exists already | `WEBTREES_MEDIA_DIR=/path/to/pictures` | [Your own database and folders](docs/byod.md) |
| A domain through your Traefik | `DOMAIN=tree.example.org` and `TRAEFIK_CERTRESOLVER=<name>` | [Traefik](docs/proxy-traefik.md) |
| Your own proxy in front | `COMPOSE_FILE` with `compose.publish.yaml` | [HTTPS and certificates](docs/https-certs.md#your-own-proxy-in-front) |

The standard image also contains the fan chart, the pedigree chart and the descendants chart, with the versions in [`setup/composer-full-2.2.json`](setup/composer-full-2.2.json) and [`setup/composer-full-2.1.json`](setup/composer-full-2.1.json). To add a module of your own, see [Your own modules](docs/customizing.md#your-own-modules).

## Portainer

Portainer can run webtrees as a stack straight from this repository, see [webtrees with Portainer](docs/portainer.md). The `./webtrees` commands do not work there.

## Help

- **The port is in use.** A domain needs ports 80 and 443. In the home network run the installer again with another port: `curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install | bash -s -- --port 8444`. Nothing was written before.
- **"You may not use Docker".** Use `sudo bash` in the command. On Linux you can also add your user to the group with `sudo usermod -aG docker "$USER"`, then sign out and in again.
- **The installation broke off.** Run the same command again in the same folder. It keeps the settings and goes on.
- **The message says that a table `already exists`.** The first start stopped halfway and needs an empty database. Only do this when the installation never held a family tree. Then run the installer again.
    - Database that came with the installation: run `docker compose down --volumes` in the folder. It stops webtrees and deletes its database. With a line `WEBTREES_DATABASE_DIR`, also empty that folder, on Linux with `sudo`.
    - SQLite: delete the file that ends in `.sqlite` in `data/` or in the folder of `WEBTREES_DATA_DIR`.
    - Your own database server: delete nothing there. Create a new, empty database as [Your own database and folders](docs/byod.md) shows and write its name into `MARIADB_DATABASE` in `.env`.
- **"Docker has an installation with the name … already".** Install in a folder with another name.
- **The password of the administrator is lost.** See [When things go wrong](docs/customizing.md#when-things-go-wrong).
- **The address does not answer from another device.** `localhost` works only on the computer itself. Write the address of the computer in your home network, which your router shows, into `SELF_SIGNED_HOST` in `.env`, and if the file has a line `WEBTREES_BASE_URL`, change only the address in it and keep `https://` and the port. Then run `./webtrees start` and open that address with the port, for example `https://192.168.1.50:28443`.
- **Docker cannot load the images.** Check whether your network blocks `ghcr.io`. `docker pull ghcr.io/magicsunday/webtrees-php-full:2.2` downloads the image by hand and shows the reason.

## More guides

- [Customizing and backup](docs/customizing.md)
- [All settings](docs/env-vars.md)
- [Your own database and folders](docs/byod.md)
- [HTTPS and certificates](docs/https-certs.md), [Traefik](docs/proxy-traefik.md)
- [Your own compose file without the installer](docs/diy.md)

## Security

The images contain a released version of webtrees together with the libraries that this release requires. Each image carries a list of its contents (SBOM), which security scanners can read.

## For developers

See the [developer guide](docs/developing.md) and the [project standards](CONTRIBUTING.md).

## License

MIT, see [LICENSE](LICENSE).
