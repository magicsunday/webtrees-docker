# Check default rows after early headless setup

Some installations set up by an older headless bootstrap can lack the
reserved user, tree or privacy defaults ([#299](https://github.com/magicsunday/webtrees-docker/issues/299)).
Check a **verified, disposable copy** of the database with a read-only
connection. For SQLite, open the copy in read-only mode; for MariaDB,
use a database account with read-only grants. These checks cover the
default keys shipped with webtrees 2.2.6. Use the actual table prefix
from your installation if it differs from `wt_`.

## Check the reserved defaults

An empty result means the expected rows are present. This query does
not judge the values of any privacy rules: administrators may have
customised them.

```sql
WITH expected(tag_type) AS (
    SELECT 'REPO' UNION ALL SELECT 'SOUR' UNION ALL SELECT 'SSN'
    UNION ALL SELECT 'SUBM' UNION ALL SELECT 'SUBN'
)
SELECT 'reserved user' AS missing, NULL AS tag_type
WHERE NOT EXISTS (SELECT 1 FROM wt_user WHERE user_id = -1)
UNION ALL
SELECT 'reserved tree', NULL
WHERE NOT EXISTS (SELECT 1 FROM wt_gedcom WHERE gedcom_id = -1)
UNION ALL
SELECT 'default restriction', expected.tag_type
FROM expected
WHERE NOT EXISTS (
    SELECT 1 FROM wt_default_resn AS resn
    WHERE resn.gedcom_id = -1 AND resn.tag_type = expected.tag_type
)
ORDER BY missing, tag_type;
```

## Review trees that already exist

This optional query flags missing keys for existing trees. It does not
prove they were lost: omitted rules can reflect deliberate choices.
Review each flagged tree's privacy settings in webtrees before changing
anything. Restoring global defaults does not fill these rows for trees
that were created earlier.

```sql
WITH expected(tag_type) AS (
    SELECT 'REPO' UNION ALL SELECT 'SOUR' UNION ALL SELECT 'SSN'
    UNION ALL SELECT 'SUBM' UNION ALL SELECT 'SUBN'
)
SELECT tree.gedcom_id, expected.tag_type
FROM wt_gedcom AS tree
CROSS JOIN expected
WHERE tree.gedcom_id > 0
  AND NOT EXISTS (
      SELECT 1 FROM wt_default_resn AS resn
      WHERE resn.gedcom_id = tree.gedcom_id AND resn.tag_type = expected.tag_type
  )
ORDER BY tree.gedcom_id, expected.tag_type;
```

Do not remove the bootstrap marker to run this check. Do not replay the
upstream seeder as an unattended repair: it overwrites existing values
for some global privacy rules. Keep the original database and backups
unchanged while you investigate.
