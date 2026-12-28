# Updating webtrees

## Update

Run this in the folder of the installation:

```bash
./webtrees update
```

The script does these steps:

1. It saves the database to `backup/` and keeps the images in use under a name of their own.
2. It loads the new images and takes the new compose files out of them. A compose file that you changed is kept as `<name>.bak-<date>`. Put own changes into `compose.override.yaml`, which an update leaves alone.
3. It stops webtrees, brings the database to the new version and starts webtrees again.

If a step before the stop fails, webtrees runs on as before. If the new version does not start, the script prints the command that brings the old version, its files and the database back:

```bash
./webtrees restore backup/<folder>
```

If you had changed the version in `.env` for the update, the command changes it back.

What was entered after the update is lost with it. The backup of an update holds the database only, because an update does not change pictures and modules. For a copy of everything run `./webtrees backup` before.

Do not use the upgrade wizard in the control panel of webtrees. The code comes from the image, so the wizard is blocked there.

The images of the old version take up space. Remove a folder in `backup/` that you do not need any more, and the next update removes its images.

Several installations on one computer share the images of a version. After you brought one of them back to an older version, run `./webtrees update` in the others before you start them anew. In an installation that you stopped with `docker compose down`, run `docker compose pull` before you start it.

## Which version you get

The line `WEBTREES_TAG` in `.env` decides it.

| Value | Version |
|---|---|
| `2.2` | The newest webtrees 2.2, the default |
| `2.1` | The newest webtrees 2.1 |
| `<webtrees version>-php<PHP version>` | Exactly this version of webtrees with this version of PHP. An update then loads only newer images of the web server and the database until you change the line |

[`dev/versions.json`](../dev/versions.json) lists the versions of webtrees and PHP that are built.

An update never moves from webtrees 2.1 to 2.2 by itself. To do so, make a backup, change the line to `WEBTREES_TAG=2.2` and run `./webtrees update`. There is no way from 2.2 back to 2.1 other than a backup from before.

## Installations of an earlier version

Folders whose `compose.yaml` mounts a volume `app` were made with an earlier version of the installer. The new installer recognizes them, changes nothing and ends with a message. Do not remove their `app` volume, because it contains `data/config.ini.php` and, with SQLite, the database.

Such an installation is moved by hand. You save the database and the files of the old folder, install webtrees anew in a second folder and bring the saved state in there. The old folder and its volumes stay as they are, so you can go back.

The steps below are for an installation with the MariaDB that comes along or with SQLite. With a database server of your own or with own folders, [open an issue](https://github.com/magicsunday/webtrees-docker/issues/new) first.

### Save the old installation

Run these commands in the old folder while webtrees is running. Go on only when a command ends without an error message. The name of the new folder has to differ from the old one, because Docker names the volumes after the folder.

```bash
set -o pipefail
to=../webtrees-new/backup/from-old
mkdir -p "$to"
chmod 700 ../webtrees-new/backup
docker compose exec -T phpfpm tar -C /var/www/html/data --exclude=./cache --exclude=./media --exclude=./config.ini.php --exclude='./*.sqlite*' -cf - . </dev/null | gzip > "$to/data.tar.gz"
docker compose exec -T phpfpm tar -C /var/www/html/data/media -cf - . </dev/null | gzip > "$to/media.tar.gz"
```

Save the database with MariaDB like this:

```bash
docker compose exec -T db sh -c 'MYSQL_PWD=$(cat /secrets/mariadb_root_password) exec mariadb-dump -uroot --single-transaction --no-tablespaces webtrees' </dev/null | gzip > "$to/database.sql.gz"
```

With SQLite, use this command in its place:

```bash
docker compose exec -T phpfpm php -r '$copy = "/tmp/copy.sqlite"; @unlink($copy); $db = new SQLite3("/var/www/html/data/webtrees.sqlite", SQLITE3_OPEN_READONLY); $db->enableExceptions(true); $db->busyTimeout(60000); $db->exec("VACUUM INTO \"$copy\""); readfile($copy); unlink($copy);' </dev/null | gzip > "$to/database.sqlite.gz"
```

If you added modules of your own, save their folders as well. Name each of them in place of `./my-module`. Leave out the folders that came with the image, such as the Magic Sunday charts, because the new images bring their own.

```bash
docker compose exec -T phpfpm tar -C /var/www/html/vendor/fisharebest/webtrees/modules_v4 -cf - ./my-module </dev/null | gzip > "$to/modules.tar.gz"
```

Then stop the old installation, so that its port is free:

```bash
docker compose stop
```

### Install anew and bring the data in

Create the file `.env` in the new folder `webtrees-new`, beside the folder of the old installation. It holds these lines:

```dotenv
WEBTREES_TAG=2.2
APP_PORT=8080
```

- `WEBTREES_TAG` is `2.1` if `WEBTREES_VERSION` in the old `.env` starts with 2.1.
- `APP_PORT` is the value of `APP_PORT` in the old `.env`.
- With SQLite, add the line `SQLITE_DBNAME=webtrees`.
- If the old `.env` has `ENFORCE_HTTPS=TRUE`, add this line.
- Behind Traefik, leave out `APP_PORT` and add the lines that [the Traefik guide](proxy-traefik.md) names.

Then install webtrees in the new folder and restore the saved state:

```bash
cd ../webtrees-new
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install | bash -s -- --yes
cp .env backup/from-old/env
./webtrees restore from-old --yes
```

After the restore you sign in with the users and passwords of the old installation. The administrator password that the installer showed is no longer valid.

Check your family trees and pictures. To go back, run `docker compose down` in the new folder and `docker compose start` in the old one.

## One folder, one mode

Use a folder for either an installation or a development setup (`--mode dev`), because their files and volumes would mix.

Containers and volumes belong to a project name, and two setups with the same name would share their data. The installer therefore refuses a name that Docker knows already. These commands list the names in use, the second one also those of removed containers:

```bash
docker compose ls --all
docker volume ls --filter label=com.docker.compose.project \
  --format '{{.Label "com.docker.compose.project"}}' | sort -u
```

- An installation takes the name of its folder, in lower case and without characters such as dots. A line `COMPOSE_PROJECT_NAME` in `.env` wins over the folder.
- A development setup uses the name `webtrees` for `make up` and the other make targets.

If the installation is called `webtrees`, set up the development mode on another host. In every other case clone this repository into a folder whose project name differs from that of the installation, see [`developing.md`](developing.md).
