# Upgrading, choosing a mode, choosing a line

User-facing procedures for an existing webtrees-docker install:
moving to a newer webtrees release, keeping an installation and a
development setup apart, picking which webtrees line your install
tracks. For maintainer-side pin-bumping (Alpine / MariaDB / PHP base
images), see [`maintenance.md`](maintenance.md) instead.

## Updating to a new webtrees release

**Upgrades of existing installations are temporarily disabled.** The
`upgrade` launcher exits without stopping the stack or changing any volume.
Do not remove the app volume manually or run a saved copy of the old
launcher. The upgrade wizard in the control panel of webtrees is blocked as
well, because the image brings the code. The app volume contains `data/config.ini.php` and, for SQLite
installations, the database. A separate media or MariaDB volume does not
protect those files.

Keep the installation on its current working version. Before any future
upgrade, make and verify a restorable backup of the app data, media,
configuration, and any separate database. See [Backup](customizing.md#backup).
A supported migration is tracked in
[issue #300](https://github.com/magicsunday/webtrees-docker/issues/300).

## One folder, one mode

Use a folder for either an installation (`--mode standalone`) or a
development setup (`--mode dev`). Do not run the installer with the other
mode in the same folder. It does not check the mode, it only asks before it
overwrites files, and the files and volumes of both modes would mix.

To work on modules on a host that already has an installation, check the
project names first. Containers and volumes belong to a project name, and
two setups with the same name share their data. These commands list the
names in use, the second one also those of removed containers:

```bash
docker compose ls --all
docker volume ls --filter label=com.docker.compose.project \
  --format '{{.Label "com.docker.compose.project"}}' | sort -u
```

- An installation takes the name of its folder, in lower case and without
  characters such as dots. `COMPOSE_PROJECT_NAME`, set for the install run,
  wins over the folder. A stack made with Portainer has the name given there.
- A development setup uses the name of its folder while `./install` runs,
  and `webtrees` for `make up` and the other make targets.

If the installation is called `webtrees`, set up the development mode on
another host. Do not rename the folder of the installation, because it
would then start with new, empty volumes.

In every other case clone this repository into a folder whose project name
differs from that of the installation, and set up the development mode there.
See [`developing.md`](developing.md).

If the development setup comes first, install webtrees in a folder whose
project name is neither `webtrees` nor that of the development setup.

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
