# webtrees with Portainer

Portainer can run webtrees as a stack straight from this Git repository. This was tried with Portainer Community Edition.

## Create the stack

1. Open **Stacks** and choose **Add stack**.
2. As build method choose **Repository**.
3. Fill in these fields:

| Field | Value |
|---|---|
| Repository URL | `https://github.com/magicsunday/webtrees-docker` |
| Repository reference | `refs/heads/main` |
| Compose path | `compose.yaml` |
| Additional paths | `compose.mariadb.yaml` and `compose.publish.yaml` |

4. Add the environment variables from the next section.
5. Deploy the stack. The first start takes a few minutes.
6. Open `http://<your server>:28080/` in your browser and sign in with the administrator account that you set.

## Use a database server that you have already

The stack can use your own MariaDB or MySQL server in place of the `db` container. Create the database and the user on that server first, as described in [Own database](byod.md#own-mariadb-or-mysql-server). Then change the stack like this:

| Where the server is | Additional paths | `MARIADB_HOST` |
|---|---|---|
| In another stack on the same machine, in a Docker network with the same name as its container | `compose.external.yaml` and `compose.publish.yaml` | That name |
| Anywhere else, reached by its address | `compose.external-db.yaml` and `compose.publish.yaml` | The address |

Leave out `MARIADB_ROOT_PASSWORD`. Set `MARIADB_PASSWORD` to the password of the user on your server, and `MARIADB_DATABASE` and `MARIADB_USER` if they are not `webtrees`. There is no `db` container, so save and restore the database with the tools of your server, not with the steps below.

## Environment variables

Set these before the first deploy:

| Variable | What to enter |
|---|---|
| `MARIADB_ROOT_PASSWORD` | A long random password of your own |
| `MARIADB_PASSWORD` | Another long random password of your own |
| `WEBTREES_DATA_DIR` | A folder on the server for the data of webtrees, as a full path that starts with `/` |
| `WEBTREES_MODULES_DIR` | A folder on the server for your own modules, as a full path that starts with `/` |
| `LOCAL_USER_ID` | The `uid` number of the user on the server who should own the files |
| `LOCAL_GROUP_ID` | The `gid` number of that user |
| `WT_ADMIN_USER` | The user name of the administrator |
| `WT_ADMIN_PASSWORD` | The password of the administrator |
| `WT_ADMIN_EMAIL` | The email address of the administrator |

Use only letters and digits in the passwords. Portainer reads a `$` in a value as the start of a variable, so the password would arrive changed.

The two folders are needed because the usual folders `./data` and `./modules` do not point to a folder of yours in Portainer Community Edition.

To find the two numbers, run the command `id` on the server as that user. Set them at the first deploy. If you add them later, webtrees does not start and the log names the `chown` command that fixes the owner of the folder.

These variables are optional:

| Variable | What it does |
|---|---|
| `WT_ADMIN_REAL_NAME` | The full name of the administrator. Without it the user name is used. |
| `APP_PORT` | The port in the address of webtrees. Without it the port is `28080`. |
| `WEBTREES_TAG` | Set it to `2.1` at the first deploy if you need webtrees 2.1. Without it you get webtrees 2.2. There is no way back from 2.2 to 2.1. |
| `WEBTREES_BASE_URL` | The public address of webtrees, for example `https://tree.example.org`, when a reverse proxy is in front. |

The `WT_ADMIN` variables only create the first administrator. Changing them later does not change that account.

## A reverse proxy with HTTPS

webtrees itself speaks plain HTTP on the port above. For HTTPS you need a reverse proxy in front of it. Set `WEBTREES_BASE_URL` to the public address.

The redirect from HTTP to HTTPS is off in this stack. You can turn it on with `ENFORCE_HTTPS` set to `TRUE`, but only when such a proxy is in front. If the browser then reports too many redirects, set `NGINX_TRUSTED_PROXIES` to the network of your proxy, for example `10.42.0.0/16`. See [HTTPS trust gate](customizing.md#https-trust-gate).

## Update

With your own database server, save the database there and continue with step 3.

An update does not save the database by itself ([issue 426](https://github.com/magicsunday/webtrees-docker/issues/426)). Save it first.

1. Open the console of the `db` container with `/bin/bash`.
2. Run these two lines. Wait for the message `Backup saved`. Without that message there is no new backup, so do not update.

```bash
set -o pipefail
MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb-dump -uroot --single-transaction --no-tablespaces "$MARIADB_DATABASE" | gzip > /var/lib/mysql/before-update.sql.gz.part && mv /var/lib/mysql/before-update.sql.gz.part /var/lib/mysql/before-update.sql.gz && echo "Backup saved"
```

3. Open the stack and choose **Pull and redeploy**. In the dialog switch on **Re-pull image and redeploy**, otherwise the stack keeps the image it has.

The backup file lies in the volume of the database. It is lost when that volume is removed. The next backup replaces it.

Also save these:

- The folder in `WEBTREES_DATA_DIR`
- The folder in `WEBTREES_MODULES_DIR`
- The environment variables of the stack

## Restore the database

Open the console of the `db` container with `/bin/bash` and run these lines:

```bash
set -o pipefail
export MYSQL_PWD="$MARIADB_ROOT_PASSWORD"
gunzip -c /var/lib/mysql/before-update.sql.gz | mariadb -uroot "$MARIADB_DATABASE" && echo "Backup restored"
```

This brings back the database only. It does not bring back an older version of webtrees.
