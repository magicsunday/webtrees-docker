#!/usr/bin/env bash
#
# Tests setup/setup.php against the webtrees of an image, on SQLite, so it needs
# no database server.
#
# Usage:
#   TEST_IMAGE=<image> ./tests/test-setup-php.sh

set -o errexit -o nounset -o pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)

docker run --rm -i --network none --entrypoint bash \
    -v "$repo/setup/setup.php:/setup.php:ro" \
    -v "$repo/webtrees:/webtrees:ro" \
    -v "$repo/tests/lib/check.sh:/check.sh:ro" \
    "${TEST_IMAGE:?name the image to test}" -s <<'CHECKS'
set -o nounset
cp -a /opt/webtrees-dist/html/. /var/www/html/
chown -R www-data:www-data /var/www/html/data
data=/var/www/html/data
config=$data/config.ini.php

# shellcheck source=/dev/null
source /check.sh
# setup <VARIABLE=value>... -- <step>...
setup() {
    local variables=()
    while [[ "$1" != -- ]]; do variables+=("$1"); shift; done
    shift
    env "${variables[@]}" su www-data -s /bin/sh -c 'exec php "${SETUP:-/setup.php}" "$@"' setup "$@" >/tmp/out 2>&1
}
refused() { ! setup "$@"; }
says() { grep -qF -- "$1" /tmp/out; }
silent_about() { ! grep -qF -- "$1" /tmp/out; }
# Reads a key as webtrees does.
key() { php -r 'echo parse_ini_file($argv[1])[$argv[2]] ?? "(none)";' "$config" "$1"; }
sql() {
    php -r '$db = new PDO("sqlite:" . $argv[1]); foreach ($db->query($argv[2], PDO::FETCH_NUM) as $row) { echo implode("|", $row), "\n"; }' \
        "$data/${database:-webtrees}.sqlite" "$1"
}
accounts() {
    sql 'SELECT * FROM wt_user ORDER BY user_id'
    sql 'SELECT * FROM wt_user_setting ORDER BY user_id, setting_name'
}
signs_in() {
    php -r 'exit(password_verify($argv[1], $argv[2]) ? 0 : 1);' -- "$2" "$(sql "SELECT password FROM wt_user WHERE user_name = '$1'")"
}
is_admin() {
    [[ "$(sql "SELECT count(*) FROM wt_user JOIN wt_user_setting USING (user_id) WHERE user_name = '$1'
        AND setting_name IN ('canadmin', 'verified', 'verified_by_admin') AND setting_value = '1'")" == 3 ]]
}

# Configuration
secret='a"b\c$d${HOME};e #f '"'"'g=h -i%j\'
check "a missing password is refused" refused -- config
check "the message names the variable" says MARIADB_PASSWORD
check "nothing is written" test ! -e "$config"
check "the MariaDB configuration is written" setup MARIADB_PASSWORD="$secret" MARIADB_USER='own user' -- config
check "webtrees reads the password unchanged" test "$(key dbpass)" = "$secret"
check "the password is not printed" silent_about 'a"b'
check "only webtrees can read the file" test "$(stat -c %a:%U "$config")" = 600:www-data
check "the first line hides the file from a browser" test "$(head -1 "$config")" = '; <?php return; ?> DO NOT DELETE THIS LINE'
check "the defaults are complete" test "$(key dbtype) $(key dbhost) $(key dbport) $(key dbname) $(key tblpfx)" = "mysql db 3306 webtrees wt_"
printf '%s\n' 'mysql_utf8mb4 = "1"' 'own_key = "own value"' >> "$config"
check "readable addresses without a base URL are refused" refused WEBTREES_REWRITE_URLS=1 -- config
check "the message names the missing variable" says WEBTREES_BASE_URL
check "an address without a name is refused" refused WEBTREES_BASE_URL=https:// -- config
check "the message names DOMAIN for it" says DOMAIN
check "the file still turns them off" test "$(key rewrite_urls)" = 0
check "single values are changed" setup WEBTREES_BASE_URL=https://example.org/tree/ -- config
check "the base URL arrives" test "$(key base_url)" = https://example.org/tree
for switch in 1:1 0:0 yes:0 true:1 false:0 TRUE:1 FALSE:0 1:1 yes:1; do
    check "WEBTREES_REWRITE_URLS=${switch%:*} is fine" setup WEBTREES_REWRITE_URLS="${switch%:*}" -- config
    check "WEBTREES_REWRITE_URLS=${switch%:*} leaves rewrite_urls at ${switch#*:}" test "$(key rewrite_urls)" = "${switch#*:}"
done
check "another database is set" setup MARIADB_PASSWORD="$secret" MARIADB_HOST=db.example.org MARIADB_PORT=3307 \
    MARIADB_DATABASE=family WEBTREES_TABLE_PREFIX=own_ -- config
check "the other database arrives" test "$(key dbhost) $(key dbport) $(key dbname) $(key tblpfx)" = "db.example.org 3307 family own_"
check "all other keys are kept" test "$(key own_key) $(key mysql_utf8mb4) $(key dbuser)" = "own value 1 own user"
check "the password survives a further write" test "$(key dbpass)" = "$secret"
echo '; own comment' >> "$config"
check "the same values change nothing" setup MARIADB_PASSWORD="$secret" WEBTREES_BASE_URL= WEBTREES_REWRITE_URLS=1 -- config
check "the file of the user is not rewritten" grep -q 'own comment' "$config"
for url in example.org 'https://example.org/a b' $'https://example.org\n'; do
    check "the base URL $(printf %q "$url") is refused" refused WEBTREES_BASE_URL="$url" -- config
done
for name in ../public/webtrees .hidden 'a b' $'a\n'; do
    check "the SQLite name $(printf %q "$name") is refused" refused SQLITE_DBNAME="$name" -- config
done
cp "$config" /tmp/config
echo 'dbpass="broken-secret' >> "$config"
check "a broken file is refused" refused MARIADB_HOST=other -- config
check "a broken file is not quoted" silent_about broken-secret
rm "$config"
# A volume of a NAS can ignore the umask, so the mode is set on its own.
sed 's/umask(0077)/umask(0022)/' /setup.php > /loose.php
check "the copy of the program is another one" bash -c '! cmp -s /setup.php /loose.php'
check "a file is written without a working umask" setup SETUP=/loose.php MARIADB_PASSWORD=x -- config
check "only webtrees can read that file" test "$(stat -c %a "$config")" = 600
rm "$config"
check "a database in a file is written" setup SQLITE_DBNAME=webtrees -- config
check "only webtrees can read the database" test "$(stat -c %a "$data/webtrees.sqlite")" = 600
check "a start with the variables of both databases completes" setup SQLITE_DBNAME=webtrees MARIADB_PASSWORD=x MARIADB_DATABASE=family -- config
check "the database in a file goes first" test "$(key dbtype) $(key dbname)" = "sqlite webtrees"
check "a change to MariaDB is written" setup MARIADB_PASSWORD=x MARIADB_DATABASE=family -- config
check "the change arrives" test "$(key dbtype) $(key dbname)" = "mysql family"
rm "$config" "$data/webtrees.sqlite"
check "no file is left behind" test -z "$(find "$data" -name 'config.ini.php*')"
chown root:root "$data"
check "a data directory without write access is refused" refused MARIADB_PASSWORD=x -- config
chown www-data:www-data "$data"

# The settings that the script webtrees reads for a backup
mkdir -p /var/www/data
printf '%s\n' 'dbtype="mysql"' 'dbname="name"' 'tblpfx="wt_"' 'dbkey="a.key"' 'dbcert="b.pem"' 'dbca="c.pem"' 'dbverify="1"' \
    >/var/www/data/config.ini.php
program=$(sed -n "/ php .* -r '\$/,/' <\/dev\/null/p" /webtrees | sed -e 1d -e "s/' <\/dev\/null.*//")
check "a backup reads the settings in their order" \
    test "$(php -r "$program" | tr '\n' ' ')" = "mysql name wt_ a.key b.pem c.pem 1 "
sed -i 's/^dbverify=.*/dbverify=""/' /var/www/data/config.ini.php
check "a backup reads that the certificate is not checked" test "$(php -r "$program" | tail -n 1)" = 0
rm /var/www/data/config.ini.php

# Database and administrator
all=(SQLITE_DBNAME=webtrees WT_ADMIN_USER='Jane Doe' WT_ADMIN_PASSWORD="$secret")
sql 'CREATE TABLE wt_gedcom (gedcom_id INTEGER)'
check "a database with a part of the tables is refused" refused SQLITE_DBNAME=webtrees -- config database admin mail
check "the message names the way out" says "needs an empty database"
rm "$data/webtrees.sqlite"
check "a database without an administrator is refused" refused SQLITE_DBNAME=webtrees -- config database admin mail
check "the message names WT_ADMIN_USER" says WT_ADMIN_USER
check "the first start completes" setup "${all[@]}" -- config database admin mail
check "the password is not in the log" silent_about 'a"b'
check "the administrator has the role and the approval" is_admin 'Jane Doe'
check "the administrator can be written to" test "$(sql "SELECT setting_name, setting_value FROM wt_user_setting
    WHERE setting_name IN ('contactmethod', 'visibleonline') ORDER BY setting_name" | tr '\n' ' ')" = 'contactmethod|messaging2 visibleonline|1 '
check "the administrator signs in" signs_in 'Jane Doe' "$secret"
check "the defaults of the account are set" test "$(sql "SELECT real_name, email FROM wt_user WHERE user_id > 0")" = 'Jane Doe|admin@example.org'
check "the default user is there" test "$(sql 'SELECT count(*) FROM wt_user WHERE user_id = -1')" = 1
default_rules() { sql "SELECT ifnull(xref, ''), tag_type, resn FROM wt_default_resn ORDER BY 1, 2, 3"; }
rules=$(default_rules)
check "the default privacy rules are there" test -n "$rules"
sql 'DELETE FROM wt_default_resn'
before=$(accounts)
check "the next start completes" setup "${all[@]}" -- config database admin mail
check "a removed default rule stays removed" test "$(sql 'SELECT count(*) FROM wt_default_resn')" = 0
check "a start without the password completes" setup SQLITE_DBNAME=webtrees -- config database admin mail
check "another WT_ADMIN_USER completes" setup SQLITE_DBNAME=webtrees WT_ADMIN_USER=other WT_ADMIN_PASSWORD=x -- config database admin mail
check "the accounts are unchanged" test "$(accounts)" = "$before"
sql "UPDATE wt_site_setting SET setting_value = '44' WHERE setting_name = 'WT_SCHEMA_VERSION'"
check "older tables are updated" setup -- database
check "the version of the tables is the one of the code" test \
    "$(sql "SELECT setting_value FROM wt_site_setting WHERE setting_name = 'WT_SCHEMA_VERSION'")" -gt 44

# The administrator by name, as for a volume that holds code and data
named() { setup WT_ADMIN_USER="$1" WT_ADMIN_PASSWORD="$2" WT_ADMIN_EMAIL="${3:-}" -- named-admin; }
refused_named() { ! named "$@"; }
before=$(accounts)
check "an existing administrator is fine" named 'Jane Doe' other-password
check "a missing password is refused" refused_named second ''
check "a used email is refused" refused_named second pass
check "the message names WT_ADMIN_EMAIL" says WT_ADMIN_EMAIL
check "a name that is too long is refused" refused_named "$(printf 'x%.0s' {1..33})" pass long@example.org
check "the message names the limit" says 'WT_ADMIN_USER is longer than the 32'
check "an internal account is refused" refused_named DEFAULT_USER pass default@example.org
check "the accounts are unchanged" test "$(accounts)" = "$before"
check "an administrator with a real name is created" setup WT_ADMIN_USER=-first WT_ADMIN_PASSWORD=-pass \
    WT_ADMIN_EMAIL=first@example.org WT_ADMIN_REAL_NAME='First Name' -- named-admin
check "the real name arrives" test "$(sql "SELECT real_name FROM wt_user WHERE user_name = '-first'")" = 'First Name'
check "a name and a password with a leading dash work" signs_in -first -pass
check "a further administrator is created" named second pass second@example.org
check "the further administrator has the role" is_admin second
id=$(sql "SELECT user_id FROM wt_user WHERE user_name = 'second'")
complete=$(accounts)
sql "DELETE FROM wt_user_setting WHERE user_id = $id"
check "another password does not complete an account" refused_named second other
check "the account of a broken start is completed" named second pass
check "the completed account equals a new one" test "$(accounts)" = "$complete"
# One trace of use each, starting from the account of a broken start.
for trace in "sessiontime', '1700000000" "reg_timestamp', '1700000000" "canadmin', '" "verified_by_admin', '"; do
    sql "DELETE FROM wt_user_setting WHERE user_id = $id"
    sql "INSERT INTO wt_user_setting VALUES ($id, '$trace')"
    before=$(accounts)
    check "an account with ${trace%%\'*} does not become admin" refused_named second pass
    check "an account with ${trace%%\'*} stays unchanged" test "$(accounts)" = "$before"
done
sql "DELETE FROM wt_user_setting WHERE user_id = $id"
sql "INSERT INTO wt_user_gedcom_setting VALUES ($id, -1, 'canedit', 'edit')"
check "an account with a role in a tree does not become admin" refused_named second pass
sql "CREATE TRIGGER refuse BEFORE INSERT ON wt_user BEGIN SELECT RAISE(ABORT, 'refused'); END"
check "a failed insert is an error" refused_named third third-password third@example.org
check "a failed insert prints no hash" silent_about '$2y$'
sql 'DROP TRIGGER refuse'
sql "CREATE TRIGGER refuse BEFORE INSERT ON wt_user_setting WHEN NEW.setting_name = 'canadmin' BEGIN SELECT RAISE(ABORT, 'refused'); END"
check "a failed setting is an error" refused_named third third-password third@example.org
check "a failed setting leaves no account" test -z "$(sql "SELECT * FROM wt_user WHERE user_name = 'third'")"
sql 'DROP TRIGGER refuse'

# Default rows of an installation that lacks them
check "the default rows are added" setup -- defaults
check "all default rules are back" test "$(default_rules)" = "$rules"
check "no tree means no warning" silent_about SSN
sql "INSERT INTO wt_gedcom (gedcom_id, gedcom_name, sort_order) VALUES (7, 'tree', 0)"
check "a tree without rules is no error" setup -- defaults
check "a tree without rules is reported" says SSN
sql "INSERT INTO wt_default_resn (gedcom_id, xref, tag_type, resn) VALUES (7, 'I1', 'SSN', 'confidential')"
setup -- defaults
check "a rule for a single record is not enough" says SSN
sql "INSERT INTO wt_default_resn (gedcom_id, tag_type, resn) VALUES (7, 'SSN', 'confidential')"
setup -- defaults
check "a tree with the rule is not reported" silent_about SSN

# Mail
mail() { sql "SELECT setting_name, setting_value FROM wt_site_setting WHERE setting_name LIKE 'SMTP%' ORDER BY setting_name" | tr '\n' ' '; }
# webtrees stores no row for a value that equals its default, here SMTP_AUTH with 1.
check "the mail server is stored" setup WT_SMTP_HOST=mail.example.org WT_SMTP_PORT=0587 WT_SMTP_SSL=tls WT_SMTP_HELO=trees.example.org \
    WT_SMTP_FROM_NAME='Our trees' WT_SMTP_AUTH_USER=me WT_SMTP_AUTH_PASSWORD="$secret" -- mail
check "all values arrive" test "$(mail)" = "SMTP_ACTIVE|external SMTP_AUTH_PASS|$secret SMTP_AUTH_USER|me SMTP_FROM_NAME|Our trees SMTP_HELO|trees.example.org SMTP_HOST|mail.example.org SMTP_PORT|587 SMTP_SSL|tls "
check "the mail password is not in the log of the start" silent_about 'a"b'
check "the mail password is not in the log of webtrees" test -z "$(sql 'SELECT log_message FROM wt_log' | grep -F 'a"b')"
before=$(mail)
check "a start without WT_SMTP_HOST completes" setup -- mail
check "the settings of the control panel stay" test "$(mail)" = "$before"
for wrong in WT_SMTP_PORT=abc WT_SMTP_PORT=0 WT_SMTP_PORT=65536 WT_SMTP_PORT=99999999999999999999 WT_SMTP_SSL=yes \
    WT_SMTP_HOST=' ' $'WT_SMTP_HOST=a\nb' $'WT_SMTP_HELO=a\nb' $'WT_SMTP_FROM_NAME=a\rb' $'WT_SMTP_AUTH_USER=a\tb' \
    $'WT_SMTP_AUTH_PASSWORD=a\nb' $'WT_SMTP_PORT=25\n' WT_SMTP_AUTH_USER=me; do
    check "$(printf %q "$wrong") is refused" refused WT_SMTP_HOST=mail.example.org "$wrong" -- mail
    check "$(printf %q "$wrong"): the message names the variable" says "${wrong%%=*}"
done
check "the settings are unchanged" test "$(mail)" = "$before"
check "a server with SMTPS is stored" setup WT_SMTP_HOST=relay WT_SMTP_PORT=465 WT_SMTP_SSL=ssl -- mail
check "SMTPS arrives" test "$(sql "SELECT setting_value FROM wt_site_setting WHERE setting_name = 'SMTP_SSL'")" = ssl
check "a server without a login is stored" setup WT_SMTP_HOST=relay WT_SMTP_PORT=65535 -- mail
check "the earlier login is removed" test "$(mail)" = "SMTP_ACTIVE|external SMTP_AUTH|0 SMTP_AUTH_PASS| SMTP_AUTH_USER| SMTP_FROM_NAME| SMTP_HELO| SMTP_HOST|relay SMTP_PORT|65535 SMTP_SSL|none "

mv "$config" /tmp/config
check "mail before the setup in the browser is no error" setup WT_SMTP_HOST=relay -- mail
check "mail before the setup in the browser is reported" says WT_SMTP_HOST
check "an unknown step is an error" refused -- unknown

# An unreachable server ends the start with a message, after the time it gets to answer.
started=$(date +%s)
check "an unreachable database is an error" refused MARIADB_HOST=127.0.0.1 MARIADB_PASSWORD="$secret" -- config database
check "the start waited for the database" test "$(($(date +%s) - started))" -ge 25
check "the message says so" says 'Cannot open the database'
check "the password is not in the message" silent_about 'a"b'
check "without WT_SMTP_HOST no database is needed" setup -- mail

exit "$fail"
CHECKS
