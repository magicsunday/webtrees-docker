# Updating webtrees

## Update

Run this in the folder of the installation:

```bash
./webtrees update
```

The script does these steps:

1. It saves the database to `backup/` and keeps the images in use under a name of their own.
2. It loads the new images and takes the new compose files and the new `webtrees` script out of them. A file of these that you changed is kept as `<name>.bak-<date>`. Put own changes into `compose.override.yaml`, which an update leaves alone.
3. It stops webtrees, brings the database to the new version and starts webtrees again.

An installation that has no `./webtrees start`, `stop` and `logs` yet gets them with this update. With an exact version in `WEBTREES_TAG` that image may not bring them, so set the line to `2.2` or `2.1`, the line of your version, before the update.

If a step before the stop fails, webtrees runs on as before. If the new version does not start, the script prints the command that brings the old version, its files and the database back:

```bash
./webtrees restore backup/<folder>
```

If you had changed the version in `.env` for the update, the command changes it back.

What was entered after the update is lost with it. The backup of an update holds the database only, because an update does not change pictures and modules. For a copy of everything run `./webtrees backup` before.

Do not use the upgrade wizard in the control panel of webtrees. The code comes from the image, so the wizard is blocked there.

The images of the old version take up space. Remove a folder in `backup/` that you do not need any more, and the next update removes its images.

Several installations on one computer share the downloaded images. After you went back to an older version in one of them, run `./webtrees update` in each of the others before you start it again.

Stop an installation with `./webtrees stop` rather than `docker compose down`, because `./webtrees update` needs the containers. If you removed them and went back to an older version in another installation since, run `./webtrees backup` and `docker compose pull`, which downloads the images, before `./webtrees start`. This can bring a newer webtrees, which brings the database to its version without a backup.

## Which version you get

The line `WEBTREES_TAG` in `.env` decides it. To change it, edit the line and run `./webtrees update`. Do not set an older line by hand. Go back with `./webtrees restore`.

| Value | Version |
|---|---|
| `2.2` | The newest webtrees 2.2, the default |
| `2.1` | The newest webtrees 2.1 |
| `<webtrees version>-php<PHP version>` | Exactly this version of webtrees with this version of PHP. An update then loads only newer images of the web server and the database until you change the line |

[`dev/versions.json`](../dev/versions.json) lists the versions of webtrees and PHP that are built.

An update never moves from webtrees 2.1 to 2.2 by itself. To do so, make a backup for safety, change the line to `WEBTREES_TAG=2.2` and run `./webtrees update`. To go back, run `./webtrees restore backup/<folder>` with the folder that the update names at its end. Only the backup that an update made brings the old version back by itself.

## Installations of an earlier version

A folder whose `compose.yaml` mounts a volume `app` was made with an earlier version of the installer. It cannot be updated to this one. The installer recognizes such a folder, changes nothing and ends with a message. Stop the old installation first with `docker compose down` in its folder, without `-v`. Then install webtrees anew in an empty folder with another name. Keep the old folder and its volumes until you have taken from the old installation what you want to keep. The `app` volume contains `data/config.ini.php` and, with SQLite, the database. The pictures lie in a volume of their own, and so does the database of a MariaDB that came with the installation. An external database server keeps its database itself.
