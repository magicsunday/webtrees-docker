# Customizing and backup

This guide is for the owner of an installation. Run the commands in its folder. Most settings are lines in `.env`, listed in [all settings](env-vars.md). After a change run `./webtrees start`, and see [Settings](../README.md#settings) for the lines that need care.

## `compose.override.yaml`

Changes to the containers belong in `compose.override.yaml`. Docker Compose reads it last, and an update leaves it alone. Every other compose file is replaced by an update. The file starts with `services: {}`, which means no changes. Replace that line with your changes, for example:

```yaml
services:
    phpfpm:
        volumes:
            - /volume1/scans:/var/www/data/media/scans
```

Then run `./webtrees start`. `docker compose config --quiet` shows whether the file is correct. Without `--quiet` it prints the whole result, with the passwords.

### Your own settings for the web server

The web server (nginx) reads every file `/etc/nginx/conf.d/custom/*.conf` inside its `server` block. Put your own files there to add headers, rewrites or locations:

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

Unpack a module into the folder `modules/`, so that `modules/<name>/module.php` exists, and start webtrees again:

```bash
./webtrees start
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

A backup does not contain other files that `compose.override.yaml` refers to, such as `./nginx/headers.conf` or folders mounted outside `/var/www/data`. Save these yourself.

A backup on the same disk does not help when the disk breaks. Copy the folder `backup/` to another device. It holds private data and passwords, so keep the copy safe as well.

### Restore

```bash
./webtrees restore backup/<folder>
```

The command checks the backup, asks once and saves the present database. Then it replaces the database and the files. Files that were added after the backup stay. The settings in `.env` stay as they are, and the command says when those of the backup differ. Only the way back from an update can change `WEBTREES_IMAGE` and `WEBTREES_TAG`, so that the former version starts. A folder that is mounted read-only keeps its files.

If the present database is broken and cannot be saved, add `--skip-backup`.

### Move to another computer

1. On the old computer run `./webtrees backup`, and let nobody change anything from then on. The backup of an update is not enough, because it holds the database only and needs the images of that computer. Then stop webtrees there with `./webtrees stop`.
2. On the new computer make an empty folder and a new `.env` in it. The file `env` of the backup shows the old settings. Write these into the new file now, as far as the old one has them: `WEBTREES_TABLE_PREFIX`, `WEBTREES_TAG`, `WEBTREES_IMAGE`, `COMPOSE_FILE`, `APP_PORT`, `ENFORCE_HTTPS`, `NGINX_TRUSTED_PROXIES`, `TRAEFIK_CERTRESOLVER` or `TRAEFIK_NETWORK`, `SQLITE_DBNAME` or the `MARIADB_…` lines of your own database server, and your own folders (`WEBTREES_DATA_DIR`, `WEBTREES_MODULES_DIR`, `WEBTREES_MEDIA_DIR`, `WEBTREES_DATABASE_DIR`) with their paths on the new computer. Also write the new address as `DOMAIN` or `WEBTREES_BASE_URL` if the old file has one of these, because the backup would otherwise bring the former address along. A folder named in `WEBTREES_MEDIA_DIR` has to exist, with access for the user of webtrees.
3. Run the installer there. If you changed `compose.override.yaml`, then copy it from the backup folder. Files that it refers to outside `data/` and `modules/` are not in the backup, so take them from the old installation folder.
4. Copy the backup folder into `backup/` and run `./webtrees restore backup/<folder>`.
5. Copy other lines that you need from the file `env` of the backup into `.env`, such as the mail settings. Keep the new passwords of a database that came with the installation. Then run `./webtrees start`.

Both installations must use the same kind of database (SQLite or MariaDB), and the new one needs the same or a newer webtrees.

### Every night

A line for `crontab -e` makes a backup every night and removes folders that are older than two weeks. If the installer needed `sudo`, use `sudo crontab -e`.

```cron
30 3 * * *  cd /home/me/webtrees && ./webtrees backup && find backup -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -r {} +
```

On a NAS use its task scheduler for the same command.

## Remove webtrees

This deletes the family trees of the installation.

1. Run `./webtrees backup` and copy the folder `backup/` to a safe place if you want to keep the data.
2. Run `docker compose down --volumes` in the folder. It removes the containers and the volumes of Docker, with the database that came with the installation.
3. Delete the folder, on Linux with `sudo` if needed.

Your own database server and folders outside the installation folder keep their content. Folders inside it, for example a `WEBTREES_DATABASE_DIR=./database`, are deleted with it.

## When things go wrong

- **webtrees does not start.** The reason stands in the output of `./webtrees start` or of `./webtrees logs`. The first start takes some minutes on a slow disk.
- **The password of the administrator is lost.** With webtrees 2.2 this command asks for a new password for the user `admin`, while webtrees runs. Put your own user name in place of `admin` if you chose another one.

  ```bash
  docker compose exec phpfpm su www-data -s /bin/sh -c 'printf "New password: "; read -rs new; echo; php /var/www/html/public/index.php user admin --password="$new"'
  ```

  webtrees 2.1 has no command for it. There another administrator can set it, or the link on the sign-in page sends a mail when a mail server is set up.
- **A change in `.env` has no effect.** Run `./webtrees start`. The command `docker compose restart` does not read the file again.
- **A change in `compose.override.yaml` has no effect.** The line `COMPOSE_FILE` in `.env` has to name the file as its last entry.

## Related

- [Updating webtrees](upgrade.md), updating and choosing a version
- [All settings](env-vars.md)
- [Your own database and folders](byod.md)
