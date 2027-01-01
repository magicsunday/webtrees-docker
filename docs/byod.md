# Your own database and folders

An installation brings its own database and stores everything in its folder. This guide shows how to use what you have already. Write the settings into the file `.env` in an empty folder, then run the installer there as described in the [README](../README.md#install). It keeps your lines and adds the missing ones.

Write a password with `$`, `#`, a quote or a space in single quotes.

## Your own MariaDB or MySQL server

Create the database and a user on the server:

```sql
CREATE DATABASE webtrees CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER 'webtrees'@'%' IDENTIFIED BY '<password>';
GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, ALTER, INDEX, REFERENCES, LOCK TABLES ON webtrees.* TO 'webtrees'@'%';
```

`LOCK TABLES` is for the backup. In place of `%` you can name the address that the containers come from.

```dotenv
MARIADB_HOST=192.168.1.20
MARIADB_PORT=3306
MARIADB_DATABASE=webtrees
MARIADB_USER=webtrees
MARIADB_PASSWORD='<password>'
```

Only `MARIADB_HOST` and `MARIADB_PASSWORD` are needed, the other lines show the defaults. `localhost` would be the container itself, so use the address of the computer in the network, also for a server on the same computer.

The database may already hold the tables of a webtrees installation. They are used and brought to the version of the image. Make a backup before. If the names of its tables do not begin with `wt_`, add the line `WEBTREES_TABLE_PREFIX=<prefix>`.

Another application can share the database. `./webtrees backup` and `restore` touch only the tables with the prefix of webtrees. Without a prefix on a database server of your own, both commands and `./webtrees update` stop with a message, because the tables look like those of others. Two installations of webtrees in one database need prefixes of which none is the beginning of the other, `anna_` and `ben_` for example. With `wt_` and `wt_anna_` both commands and `./webtrees update` stop with a message. A restore also stops when the tables in the backup have another prefix than the installation. To copy a site for tests, give the copy a database of its own and the same prefix.

To encrypt the connection to your server, put the certificate files into `data/` and write their names as `dbkey`, `dbcert` and `dbca` into `data/config.ini.php`. No line in `.env` does this, and a start keeps these lines. For an installation that exists already, write them and run `./webtrees start`. `dbverify="1"` also checks the certificate of the server. **webtrees encrypts only when `dbkey`, `dbcert` and `dbca` are all set.** Otherwise it connects without encryption and does not report it. `./webtrees` uses the same files for the backup, the restore and the update.

A server that accepts only encrypted connections needs the lines before the first start. Make the folder `data/` before you run the installer, put the certificate files into it and create `data/config.ini.php` with these lines:

```ini
; <?php return; ?> DO NOT DELETE THIS LINE
dbkey="client.key"
dbcert="client.pem"
dbca="ca.pem"
```

The installer keeps them and adds the other settings. Add the line `dbverify="1"` to check the certificate of the server too.

The user of webtrees has to be able to read the certificate files. That is the user in `LOCAL_USER_ID`, or the user id 82 without that line.

## Your own folder for pictures

```dotenv
WEBTREES_MEDIA_DIR=/volume1/photos/family
```

webtrees sees this folder in place of `data/media`. Set the line before the first start. The folder has to exist, otherwise webtrees does not start. webtrees reads and writes as the user in `LOCAL_USER_ID` and `LOCAL_GROUP_ID`, which the installer sets to your ids, so this user needs access. When you installed as `root`, add both lines yourself, best before the first start. Later, also give the data folder (`data/`, or `WEBTREES_DATA_DIR`) to this user with `chown -R <user id>:<group id> <data folder>`.

To do this later, run `./webtrees stop`, copy the pictures from the folder `media/` of the data folder into your folder, add `compose.media.yaml` to the line `COMPOSE_FILE`, before `compose.override.yaml`, and run `./webtrees start`.

`./webtrees backup` saves the pictures as well. `./webtrees restore` brings them back without changing the owner of the folder.

## Other places for data, modules and the database

| Line | Content | Default |
|---|---|---|
| `WEBTREES_DATA_DIR` | Configuration, pictures and documents | `./data` |
| `WEBTREES_MODULES_DIR` | Your own modules | `./modules` |
| `WEBTREES_DATABASE_DIR` | The files of the database that comes with the installation | a volume of Docker |

Write them before the first start. A path begins with `/` or `./`. MariaDB changes the owner of its folder, so give it one of its own on a local disk and not on a network share.
