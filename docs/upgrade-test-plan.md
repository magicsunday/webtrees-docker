# Acceptance checks for a data-preserving release upgrade

This is a maintainer test plan, not an upgrade procedure for an existing
installation. Keep the launcher disabled until a candidate passes on
real Docker. The seed recovery in #337 is not a release migration.

## Opt-in fixture check

Use an explicitly named context that points to a dedicated, disposable
Docker daemon. Never point it at a daemon that hosts data you need.
Run a trusted local launcher, not one downloaded by the test. The two
fixtures have no published ports and use only synthetic data.

```bash
WT_UPGRADE_TEST=1 WT_UPGRADE_TEST_CONTEXT=upgrade-test \
    tests/test-upgrade-data.sh refusal /absolute/path/to/upgrade
WT_UPGRADE_TEST=1 WT_UPGRADE_TEST_CONTEXT=upgrade-test \
    tests/test-upgrade-data.sh preserve /absolute/path/to/upgrade <target-php-image>
```

The second line is for a future candidate, not the disabled launcher.
Replace the target placeholder with its PHP image reference. A candidate
receives `WT_UPGRADE_TARGET_IMAGE`, must not fetch a remote installer or
publish a listener, and must leave the fixture reachable through its
`phpfpm` service. The test compares configuration, a file in app data,
mounted media and an SQL row. It checks safe refusal separately from a
real change of PHP container and image. It uses webtrees 2.2.6 as the
source; it does not prove browser login, schema correctness or rollback.
Retire the disposable daemon after testing: a candidate may deliberately
leave behind the extra volumes it created.

## Gates before enabling upgrades

1. **Resolve the actual layout.** Use Compose's resolved project and
   the live containers' mounts, not the current directory's basename.
   Cover custom project names, overlays and a decoy app volume.
   Refuse unsupported external, bind, anonymous or shared layouts
   before stopping anything. Do not write resolved secrets to logs.
2. **Stage into new volumes.** Use the exact source and target image
   versions, not rolling tags. Stop source writers before snapshotting.
   Seed the new app volume with the target image and copy preserved
   data from a consistent source snapshot without copying old
   application code or seed markers. Keep media independent and
   give the candidate its own copy if validation could write to it.
   For MariaDB, restore a verified logical snapshot into a separate
   database. Never migrate the original database in place.
3. **Prove the app works.** Test supported SQLite and MariaDB upgrades
   separately, including browser setup and headless setup, with valid
   credentials, tree data and media. Verify schema, login, privacy and
   that the original snapshots are unchanged. Do not infer cross-line
   support from a 2.2 patch-level test.
4. **Prove recovery.** Inject failure during image pull, data copy,
   startup and schema migration, and interrupt cutover. Confirm the
   original stack can restart from its original image and mounts, and
   that retry is safe. Unpublish the staged stack until validation
   succeeds. After traffic can write to the new database, do not roll
   back blindly to the old copy: that would drop later writes.

Keep automatic migration out of the first implementation for external
databases or layouts whose ownership and recovery semantics cannot be
verified.
