# Upgrading, switching modes, choosing a line

User-facing procedures for an existing webtrees-docker install:
moving to a newer webtrees release, switching between standalone /
dev mode, picking which webtrees line your install tracks. For
maintainer-side pin-bumping (Alpine / MariaDB / PHP base images),
see [`maintenance.md`](maintenance.md) instead.

## Updating to a new webtrees release

**Upgrades of existing installations are temporarily disabled.** The
`upgrade` launcher exits without stopping the stack or changing any volume.
Do not remove the app volume manually or run a saved copy of the old
launcher. The app volume contains `data/config.ini.php` and, for SQLite
installations, the database. A separate media or MariaDB volume does not
protect those files.

Keep the installation on its current working version. Before any future
upgrade, make and verify a restorable backup of the app data, media,
configuration, and any separate database. See [Backup](customizing.md#backup).
A supported migration is tracked in
[issue #300](https://github.com/magicsunday/webtrees-docker/issues/300).

## Switching modes

To toggle between standalone (production) and dev (module-maintainer):

```bash
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/switch | bash -s -- dev
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/switch | bash -s -- standalone
```

If you cloned the repo you can also run `./switch dev` / `./switch
standalone` directly from the checkout. The launcher reads the
existing `.env`, stops the current stack, and re-runs the wizard with
the target mode. It keeps the port, the edition and the credentials of the
dev database.

When the switch does not finish, for example because an image cannot be
pulled, the launcher stops the containers of the new mode and puts `.env`,
`compose.yaml` and `Makefile` of the old mode back. It does not start the old
stack again. It prints the command that repeats the switch and, unless the
clone was in that mode already, the one that starts the old stack. Containers
that are setting up their data for the first time finish that before they
stop, which can take a few minutes.

Each mode has its own data, and a switch copies nothing. The standalone
mode keeps its data in the Docker volumes `<project>_app`,
`<project>_media`, `<project>_database` and `<project>_secrets`. The dev
mode works on the folders `./app` and `./persistent`. A switch back finds
the data of that mode again. Compose can print a warning that suggests
removing the volumes of the standalone mode. Keep them, they hold the data of
that installation. After a switch `docker compose up` can ask whether to
recreate a volume that has a folder of its own, set with `MEDIA_DIR`,
`--media-path` or `--db-data-path`. Answer no, which keeps the volume. The
launcher keeps the `.env` of the dev mode as `.env.dev` and takes the database
credentials and the port of phpMyAdmin from it. Copy other values that you had
changed there, for example `MEDIA_DIR`, `DEV_DOMAIN` or the settings of an
external database, back by hand.

A standalone installation that an older launcher started in a clone can run
on the folders of the dev mode as well, a former `MEDIA_DIR` included.
`./switch dev` says so and names them. Copy these folders before you work in
the dev mode if you need the data of the installation, because the next switch
to the standalone mode starts with empty volumes.

The dev mode requires an up-to-date git clone of this repo in the current
directory. In an older clone it uses the volumes of the standalone mode. The
launcher of the `main` branch refuses such a clone in both directions, the
`./switch` of the clone itself does not. Update the clone before the switch. The
stack can keep running until the last step. In a clone without a standalone
installation, run `git pull` and then the switch. In a clone with a standalone
installation, the first step puts the files aside that the installer wrote, and
the last one needs them:

```bash
mkdir written && mv compose.yaml Makefile written/
git checkout HEAD -- compose.yaml Makefile
git pull
mv -f written/* . && rmdir written
./switch dev
```

An older clone in dev mode can still have the files that the installer wrote,
because a former `./switch dev` left them there. `git pull` can refuse to
overwrite them, so put the committed ones back first:

```bash
git checkout HEAD -- compose.yaml Makefile
git pull
./switch standalone
```

On the way to the dev mode the launcher puts the committed `compose.yaml` and
`Makefile` back in place of the ones that the standalone mode wrote. Changes
that you made to the written files are lost. If the clone is already in dev mode
but still has the written files, `./switch dev` stops the stack and puts the
committed files back. If webtrees is missing in `./app`, it installs it there
and leaves your `.env` as it is. It stops before that if the `WORK_DIR` in
`.env` names another folder, and names the command that writes a new `.env`.

## Choosing a webtrees line

Two parallel image tracks are published:

| Tag | Webtrees line | PHP versions built | When to pick |
|---|---|---|---|
| `latest`, `2`, `2.2` | 2.2.x (current) | 8.3 / 8.4 / 8.5 | New installs, active feature work. |
| `2.1` | 2.1.x (LTS-style) | 8.3 / 8.4 | Stay on the older line until you are ready for the 2.1 → 2.2 upgrade. |

Pin a specific PHP minor with a fully-qualified tag — e.g.
`ghcr.io/magicsunday/webtrees-php:2.1.27-php8.4` or
`ghcr.io/magicsunday/webtrees-php:2.2.7-php8.5`. The line aliases
(`latest`, `2`, `2.1`, `2.2`) belong to one PHP minor of their line, the row
that names them in [`dev/versions.json`](../dev/versions.json). It can be
older than the newest minor in the table. Pin a numeric tag if you need build
determinism.

The 2.1 line is set up in the browser only. The headless bootstrap
(`WT_ADMIN_USER`) and the SMTP variables (`WT_SMTP_*`) need 2.2 or
later, because 2.1 has no command line.

If an existing 2.1 installation fails to start or needs to move to 2.2,
do not remove its app volume to re-seed the code. Keep the existing data
and see the [upgrade warning](#updating-to-a-new-webtrees-release) above.
The version tags in the table are for choosing a line, not a migration
procedure.

## Related

- [`customizing.md`](customizing.md) — `compose.override.yaml`
  patterns (PHP limits, custom nginx snippets, third-party modules,
  backup / restore).
- [`installer-reference.md`](installer-reference.md) — every
  installer flag, grouped by scenario.
- [`maintenance.md`](maintenance.md) — maintainer-side pin bumping
  (Alpine / MariaDB / PHP).
- [`byod.md`](byod.md) — bring-your-own-data flags
  (`--use-external-db`, `--db-data-path`, `--reuse-volumes`).
