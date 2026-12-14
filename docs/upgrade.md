# Upgrading, switching modes, choosing a line

User-facing procedures for an existing webtrees-docker install:
moving to a newer webtrees release, switching between standalone /
dev mode, picking which webtrees line your install tracks. For
maintainer-side pin-bumping (Alpine / MariaDB / PHP base images),
see [`maintenance.md`](maintenance.md) instead.

## Updating to a new webtrees release

The fast path:

```bash
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/upgrade | bash
```

The `upgrade` launcher stops the stack, drops the `<project>_app`
volume so the new image can re-seed it, and re-runs the installer
with `--force`. The `<project>_database` and `<project>_media`
volumes survive the upgrade — your trees and uploaded media are
preserved. Pass custom flags via `bash -s -- --port 8443` if you
deviate from the quickstart defaults.

If you prefer to step through manually (audit each command before
it runs, or tweak individual steps):

```bash
docker compose down
docker volume rm "$(basename "$PWD")_app"
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install \
  | bash -s -- --non-interactive --no-admin --edition full --proxy standalone --port 28080 --force
docker compose pull
docker compose up -d
```

The drop-and-reseed of `<project>_app` is required: webtrees ships
its own code inside the image, the `<project>_app` volume mirrors
that code at first-boot, and a stale volume would override the new
image's files. The other two named volumes (`<project>_database`,
`<project>_media`) hold your data and **must not** be dropped.

## Switching modes

To toggle between standalone (production) and dev (module-maintainer):

```bash
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/switch | bash -s -- dev
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/switch | bash -s -- standalone
```

If you cloned the repo you can also run `./switch dev` / `./switch
standalone` directly from the checkout. The launcher reads the
existing `.env`, stops the current stack, and re-runs the wizard with
the target mode — preserving the port, admin settings, and database
credentials you used before.

Switching INTO dev mode requires a git clone of this repo in the
current directory; the wizard refuses otherwise.

## Choosing a webtrees line

Two parallel image tracks are published:

| Tag | Webtrees line | PHP versions built | When to pick |
|---|---|---|---|
| `latest`, `2`, `2.2` | 2.2.x (current) | 8.3 / 8.4 / 8.5 | New installs, active feature work. |
| `2.1` | 2.1.x (LTS-style) | 8.3 / 8.4 | Stay on the older line until you are ready for the 2.1 → 2.2 upgrade. |

Pin a specific PHP minor with a fully-qualified tag — e.g.
`ghcr.io/magicsunday/webtrees-php:2.1.27-php8.4` or
`ghcr.io/magicsunday/webtrees-php:2.2.6-php8.5`. The line aliases
(`latest`, `2`, `2.1`, `2.2`) follow the rolling top PHP entry of their
line; pin a numeric tag if you need build determinism.

The 2.1 line is set up in the browser only. The headless bootstrap
(`WT_ADMIN_USER`) and the SMTP variables (`WT_SMTP_*`) need 2.2 or
later, because 2.1 has no command line.

A 2.1 installation that answers every request with a fatal error about
`Webtrees::new()` never finished its setup. Only the PHP versions of the
table above get new builds, so switch an image pinned to another one to
`2.1` first. Then fetch the current image and remove the `app` volume, so
the next start seeds it again:

```bash
docker compose pull
docker compose down
docker volume rm "<project>_app"
docker compose up -d
```

`docker volume ls` shows the name of the volume.

Pointing the image at 2.2 does not upgrade a working 2.1 installation,
because the `app` volume keeps the old code. That volume also holds
`data/`, with `config.ini.php` and, for a SQLite installation, the
database, so removing it loses them. A way to upgrade that keeps them is
tracked in [issue 300](https://github.com/magicsunday/webtrees-docker/issues/300).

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
