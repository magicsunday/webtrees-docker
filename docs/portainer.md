# webtrees with Portainer

Portainer can run webtrees as a stack straight from this Git repository. In Portainer Community Edition the stack works with its own database and with a database in another stack. The `./webtrees …` commands of the other guides do not work with Portainer.

## Create the stack

1. Open **Stacks** and choose **Add stack**. Give the stack a name that no installation on this server has used before, also none that was made without Portainer. A stack with an old name takes over its database. The **Volumes** page shows used names as a volume `<name>_database`. Do not use `webtrees` if you ever installed with the installer in a folder named `webtrees`. If another installation still uses the database you want, stop it first.
2. As build method choose **Repository**.
3. Fill in these fields:

| Field | Value |
|---|---|
| Repository URL | `https://github.com/magicsunday/webtrees-docker` |
| Repository reference | `refs/heads/main` |
| Compose path | `compose.yaml` |
| Additional paths | `compose.mariadb.yaml` and `compose.selfsigned.yaml` |

4. Add the environment variables from the next section.
5. Deploy the stack. The first start takes a few minutes.
6. Open `https://<your server>:28443/` in your browser, confirm the warning about the certificate that webtrees made itself and sign in with the administrator account that you set.

## Use a database server that you have already

The stack can use your own MariaDB or MySQL server in place of the `db` container. Create the database and the user on that server first, as described in [Your own MariaDB or MySQL server](byod.md#your-own-mariadb-or-mysql-server). Then change the stack like this:

| Where the server is | Additional paths | `MARIADB_HOST` |
|---|---|---|
| In another stack on the same machine, in a Docker network with the same name as its container | `compose.external.yaml` and `compose.selfsigned.yaml` | That name |
| Anywhere else, reached by its address | `compose.external-db.yaml` and `compose.selfsigned.yaml` | The address |

With `compose.external.yaml` every container in the Docker network of the database can reach webtrees directly. Use this way only when you trust all of them, otherwise connect by the address of the server.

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
| `SELF_SIGNED_HOST` | The address or name under which you open the server, for example `192.168.1.50`, for the certificate |

Use only letters and digits in the passwords. Portainer reads a `$` in a value as the start of a variable, so the password would arrive changed.

The two folders are needed because the usual folders `./data` and `./modules` do not point to a folder of yours in Portainer Community Edition.

To find the two numbers, run the command `id` on the server as that user. Set them at the first deploy. If you add them later, webtrees does not start and the messages of the container name the `chown` command that fixes the owner of the folder.

These variables are optional:

| Variable | What it does |
|---|---|
| `WT_ADMIN_REAL_NAME` | The full name of the administrator. Without it the user name is used. |
| `APP_PORT` | The port in the address of webtrees. Without it the port is `28443`. |
| `WEBTREES_TAG` | Set it to `2.1` at the first deploy if you need webtrees 2.1. Without it you get webtrees 2.2. There is no way back from 2.2 to 2.1. |
| `WEBTREES_BASE_URL` | The public address of webtrees, for example `https://tree.example.org`, when a reverse proxy is in front. |

The `WT_ADMIN` variables only create the first administrator. Changing them later does not change that account.

After you signed in for the first time, delete `WT_ADMIN_PASSWORD` from the environment variables of the stack and redeploy the stack. The account stays, and webtrees starts without the password. The other `WT_ADMIN` variables can stay.

## Your own proxy in front

When a proxy of your own does the encryption, use `compose.publish.yaml` in place of `compose.selfsigned.yaml`. webtrees then speaks plain HTTP on port `28080`, so make sure that this port cannot be reached from outside. A variable `APP_PORT` stays in effect there, so remove it or point your proxy at that port. Set `WEBTREES_BASE_URL` to the public address and `ENFORCE_HTTPS` to `TRUE`. If the browser then reports too many redirects, set `NGINX_TRUSTED_PROXIES` to the network of your proxy, for example `10.42.0.0/16`. See [Too many redirects behind your own proxy](https-certs.md#too-many-redirects-behind-your-own-proxy).

## Update

Portainer does not save anything before an update. Save these first:

- The folder in `WEBTREES_DATA_DIR`
- The folder in `WEBTREES_MODULES_DIR`
- The environment variables of the stack
- The database

With your own database server, save the database there and continue with step 3.

1. Open the console of the `db` container with `/bin/bash`.
2. Run these lines. Wait for the message `Backup saved`. Without that message there is no new backup, so do not update.

```bash
set -o pipefail
umask 077
MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb-dump -uroot --single-transaction --no-tablespaces "$MARIADB_DATABASE" | gzip > /var/lib/mysql/before-update.sql.gz.part && mv /var/lib/mysql/before-update.sql.gz.part /var/lib/mysql/before-update.sql.gz && echo "Backup saved"
```

3. Open the stack and choose **Pull and redeploy**. In the dialog switch on **Re-pull image and redeploy**, otherwise the stack keeps the image it has.

The backup file lies in the volume of the database. It is lost when that volume is removed. The next backup replaces it.

## Restore the database

The restore removes the database and builds it again from the backup, so tables that a newer webtrees added do not stay. The first command checks the backup file. When the file is missing or broken, the database stays as it is.

1. Stop the `nginx` and `phpfpm` containers of the stack in Portainer.
2. Open the console of the `db` container with `/bin/bash` and run these lines:

```bash
set -o pipefail
export MYSQL_PWD="$MARIADB_ROOT_PASSWORD"
gunzip -t /var/lib/mysql/before-update.sql.gz &&
    mariadb -uroot -e "DROP DATABASE IF EXISTS \`$MARIADB_DATABASE\`; CREATE DATABASE \`$MARIADB_DATABASE\`" &&
    gunzip -c /var/lib/mysql/before-update.sql.gz | mariadb -uroot "$MARIADB_DATABASE" &&
    echo "Backup restored"
```

3. Wait for the message `Backup restored`, then start the two containers again. Without that message do not start them.

This brings back the database only. It does not bring back an older version of webtrees.
