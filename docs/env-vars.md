# All settings

These are the settings of an installation. Most of them are lines in `.env`, and [Settings](../README.md#settings) in the README tells which lines need care. The variables of the development setup are in the [developer guide](developing.md#variables-of-the-development-setup).

webtrees reads the settings at every start. For a setting that webtrees stores, an empty line keeps the stored value, so removing a line does not undo it. Removing `WEBTREES_TAG` or `WEBTREES_IMAGE` switches to the default image. To turn readable addresses off write `WEBTREES_REWRITE_URLS=0`. The `WT_ADMIN_…` lines only create the first administrator. The database of the installation takes its passwords only when it is created, but webtrees connects with `MARIADB_PASSWORD` at every start. The database settings are read only together with `MARIADB_PASSWORD`.

## Settings

| Variable | Default | Purpose |
|---|---|---|
| `WEBTREES_IMAGE` | `ghcr.io/magicsunday/webtrees-php-full` | The image of webtrees. The name without `-full` has webtrees without the charts. |
| `WEBTREES_TAG` | `2.2` | The release line, `2.2` or `2.1`. A single release has the PHP version in its tag, in the form `<webtrees version>-php<PHP version>`. [`dev/versions.json`](../dev/versions.json) lists the pairs. |
| `WEBTREES_DATA_DIR` | `./data` | Folder of the host for the data of webtrees, which holds configuration, pictures and a SQLite database. |
| `WEBTREES_MODULES_DIR` | `./modules` | Folder of the host for your own modules. |
| `WEBTREES_MEDIA_DIR` | none, needed with `compose.media.yaml` | Folder of the host for the pictures, in place of `media` in the data folder. It has to exist. |
| `WEBTREES_DATABASE_DIR` | the volume `database` | Folder of the host for the files of the database that comes with the installation. It needs a path, for example `./database`. |
| `ENVIRONMENT` | `production` | `development` switches on the debug behavior of webtrees and PHP. |
| `ENFORCE_HTTPS` | always `TRUE` with `compose.https.yaml`, `TRUE` by default with `compose.traefik.yaml`, otherwise `FALSE` | `TRUE` in any spelling sends visitors from `http` to `https`, any other value does not. See [HTTPS and certificates](https-certs.md#sending-visitors-from-http-to-https). |
| `DOMAIN` | none, needed with `compose.https.yaml` and `compose.traefik.yaml` | Name of a public site, without `https://`. |
| `ACME_DIRECTORY` | empty, which means Let's Encrypt | Directory URL of another authority for the certificate of `DOMAIN`, for example the staging one of Let's Encrypt. |
| `ACME_DOMAIN` | `compose.https.yaml` sets it from `DOMAIN` | Domain for which the web server gets a public certificate. Without it the web server gets none. |
| `SELF_SIGNED_HOST` | `localhost`, the installer writes the address in the home network | Address or name for the certificate that webtrees makes itself. |
| `TRAEFIK_CERTRESOLVER` | none | Name of the certificate resolver of Traefik. Without it Traefik takes a certificate from its files. |
| `TRAEFIK_NETWORK` | `traefik` | Name of the Docker network of Traefik. |
| `NGINX_TRUSTED_PROXIES` | `192.168.0.0/16` with `compose.traefik.yaml`, otherwise empty | Networks of your proxy, separated by commas. See [Too many redirects](https-certs.md#too-many-redirects-behind-your-own-proxy). |
| `APP_PORT` | `28443` with `compose.selfsigned.yaml`, `28080` with `compose.publish.yaml` | Port of the host, HTTPS with the first file, plain HTTP with the second. The installer sets it with `--port`. |
| `MARIADB_HOST` | `db`, the database that comes with the installation | Address of your own database server, needed with `compose.external-db.yaml`. |
| `MARIADB_PORT` | `3306` | Port of the database server. |
| `MARIADB_DATABASE` | `webtrees` | Name of the database. |
| `MARIADB_USER` | `webtrees` | User of webtrees in the database. |
| `MARIADB_PASSWORD` | none, needed with a database server | Password of that user. The database takes it over only when it is created. |
| `MARIADB_PASSWORD_FILE` | none | Path inside the container to a file whose content becomes `MARIADB_PASSWORD`. The database that comes with the installation needs `MARIADB_PASSWORD` itself. |
| `MARIADB_ROOT_PASSWORD` | none, needed with the database that comes with the installation | Root password of that database. It counts only when the database is created. |
| `MARIADB_ROOT_PASSWORD_FILE` | none | Path to a file whose content becomes `MARIADB_ROOT_PASSWORD`, in a compose file of your own. |
| `SQLITE_DBNAME` | `webtrees` with `compose.sqlite.yaml`, otherwise unset | Name of the SQLite file without its ending, not a path. When it is set, webtrees uses the file `data/<SQLITE_DBNAME>.sqlite` and ignores the `MARIADB_…` variables. |
| `WEBTREES_TABLE_PREFIX` | `wt_` | Prefix of the table names. |
| `WEBTREES_REWRITE_URLS` | unset | `1` or `true` turns readable addresses on, `0` or `false` off, any other value keeps the stored one. Readable addresses need `WEBTREES_BASE_URL` or `DOMAIN`, otherwise the start stops. |
| `WEBTREES_BASE_URL` | `https://<DOMAIN>` with `compose.https.yaml` or `compose.traefik.yaml`, otherwise unset | Public address of the site, used for links such as those in mails. It starts with `http://` or `https://` and has no spaces. |
| `WEBTREES_AUTO_SEED` | `compose.yaml` sets `true` | Puts the code of the image in place at the start. Leave it as it is. |
| `WT_ADMIN_USER` | none | User name of the first administrator. |
| `WT_ADMIN_PASSWORD` | none | Password of the first administrator. |
| `WT_ADMIN_PASSWORD_FILE` | none | Path inside the container to a file whose content becomes `WT_ADMIN_PASSWORD`. |
| `WT_ADMIN_EMAIL` | `admin@example.org` | Email address of the first administrator. |
| `WT_ADMIN_REAL_NAME` | derived from `WT_ADMIN_USER` | Display name of the first administrator. |
| `WT_SMTP_HOST` | none | Mail server for the mails of webtrees. Without it the mail settings of the control panel stay. This also holds after you remove the line, so switch the mail server off in the control panel then. |
| `WT_SMTP_PORT` | `25` | Port of the mail server, from 1 to 65535. Common values are 25, 465 (SMTPS) and 587 (with STARTTLS). |
| `WT_SMTP_HELO` | empty | Name sent to the mail server, for servers that check it. |
| `WT_SMTP_FROM_NAME` | none | Name shown as sender of the mails. |
| `WT_SMTP_AUTH_USER` | none | User name for the mail server. With it a password is needed, otherwise webtrees does not start. |
| `WT_SMTP_AUTH_PASSWORD` | none | Password for the mail server. |
| `WT_SMTP_AUTH_PASSWORD_FILE` | none | Path inside the container to a file whose content becomes `WT_SMTP_AUTH_PASSWORD`. |
| `WT_SMTP_SSL` | `none` | Encryption, which is `ssl` (port 465), `tls` (STARTTLS, port 587) or `none` (not for a login). Another value stops the start. |
| `PHP_MAX_EXECUTION_TIME` | `30` | PHP setting. |
| `PHP_MEMORY_LIMIT` | `128M` | PHP setting. |
| `PHP_MAX_INPUT_VARS` | `1000` | PHP setting. |
| `PHP_UPLOAD_MAX_FILESIZE` | value of the image | Largest file for an upload. |
| `PHP_POST_MAX_SIZE` | value of the image | Largest request, which limits uploads as well. |
| `LOCAL_USER_ID` | none | User of the host who owns the data folder. The installer writes your id, except when you run it as `root`. |
| `LOCAL_GROUP_ID` | `82` | Group of that user. |
| `COMPOSE_FILE` | none | The compose files in use, joined with colons. The installer writes the line that fits the other settings and ends it with `compose.override.yaml`. |
| `COMPOSE_PROJECT_NAME` | `webtrees`. The installer writes the name of the folder | Name of the installation, used for containers and volumes. |
| `HOST_LAN_IP` | detected from the network of the host | Address of the host in the home network that the installer shows. Set it for the run of the installer when the detected address is wrong. An empty value shows `localhost` only. |

## What a PHP page can read

The variables configure the containers. A PHP page does not see them, because some of them are passwords. The proxy variables `HTTPS_PROXY`, `https_proxy`, `http_proxy`, `NO_PROXY` and `no_proxy` are passed on, so webtrees reaches other servers through a proxy. If a module needs another variable, mount a file such as this one to `/usr/local/etc/php-fpm.d/zzz-own.conf` of the `phpfpm` service:

```ini
[www]
env[MY_VARIABLE] = $MY_VARIABLE
```
