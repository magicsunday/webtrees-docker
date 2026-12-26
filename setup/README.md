# `setup/` — composer manifests + vendor patches

Single source of truth for the composer manifests and `fisharebest/webtrees`
vendor patches applied during image build. One manifest per webtrees
major.minor line keeps the version-conditional surface (patch set, plugin
allow-list, chart constraints) directly in version-controlled JSON
instead of synthesised at build time.

## Files

| File | Purpose | Consumer |
| --- | --- | --- |
| `composer-core-<major.minor>.json` | Composer manifest for the core `php` image variant of that webtrees line — webtrees only, no bundled charts. | `Dockerfile` (`webtrees-build` stage), `install-application.sh` |
| `composer-full-<major.minor>.json` | Composer manifest for the `php-full` variant of that webtrees line — webtrees plus the version-matched Magic-Sunday fan / pedigree / descendants charts. | `Dockerfile` (`webtrees-build-full` stage) |
| `patches/disable-upgrade-prompt.patch` | Forces `UpgradeService::isUpgradeAvailable()` to return false. Referenced from every manifest (applies to every webtrees line). | `extra.patches` in all composer manifests |
| `patches/block-upgrade-wizard.patch` | Answers every request of an administrator to the upgrade wizard with "not found". Referenced from every manifest. | `extra.patches` in all composer manifests |
| `patches/validate-census-class.patch` | Backport of the webtrees check that lets the Census Assistant create only the census classes it offers. Referenced only from `composer-*-2.1.json`, webtrees 2.2.7 and later contain the check. | `extra.patches` in `composer-{core,full}-2.1.json` |
| `patches/skip-empty-response-compression.patch` | Leaves an empty response uncompressed, because a compressed 204 response is a protocol error over HTTP/2. Referenced from every manifest (applies to every webtrees line). | `extra.patches` in all composer manifests |
| `patches/add-vendor-module-service.patch` | Adds `app/Services/Composer/VendorModuleService.php` and a `vendorModules()` hook in `ModuleService`. Bridges Composer's `InstalledVersions` API to webtrees' module registry. Referenced only from `composer-*-2.2.json` — webtrees 2.1.x lacks the `ModuleService` shape this patch's context anchors expect. | `extra.patches` in `composer-{core,full}-2.2.json` |
| `patches/skip-cached-family-members.patch` | Backport of the webtrees change that loads only the members of a family that are not in the request cache yet. Referenced only from `composer-*-2.2.json`, the 2.1 line does not get it. | `extra.patches` in `composer-{core,full}-2.2.json` |
| `patches/prefer-own-modules-<major.minor>.patch` | Lets an own module in `modules_v4` win over the one that the image brings along. The image keeps its modules in `bundled_modules/`, see `stage-dist.sh`. One file per line, because the surrounding code differs. | `extra.patches` in `composer-{core,full}-<major.minor>.json` |
| `stage-dist.sh` | Turns the finished `composer install` into the code tree of the image. Compiles the translations, moves the bundled modules to `bundled_modules/` and writes the id of the code. | `Dockerfile` (both build stages) |
| `setup.php` | Sets webtrees up from the environment (configuration, tables, administrator, mail) with classes that both lines have. Tests: `tests/test-setup-php.sh` and `tests/test-start-setup.sh`. | `Dockerfile` (stage `php-base`), `rootfs/docker-entrypoint.sh` |
| `public/index.php` | Front-controller wrapper that bootstraps autoload and calls the entry point of the installed line. The 2.2.x line goes through `Webtrees::new()->run(PHP_SAPI)`. The 2.1.x line serves web requests only and has no command line. | Copied into the image at `/var/www/html/public/index.php` |
| `vendor/fisharebest/webtrees/data/config.ini.php` | Empty `config.ini.php` scaffold the entrypoint copies into `data/` for the browser-setup-wizard path. Real values are written at first boot. | `scripts/configuration` (dev bootstrap), entrypoint |

## Manifest selection

The `Dockerfile` and `install-application.sh` pick the manifest matching
`WEBTREES_VERSION`'s major.minor via a `case` (or POSIX parameter
expansion). Adding a new webtrees major.minor line (e.g. 3.0) requires
adding `setup/composer-core-3.0.json` + `setup/composer-full-3.0.json`
plus matching entries in the Dockerfile / install-application.sh `case`.
Manifests that diverge from each other outside the documented set are
caught by `ci-composer-patches-lockstep`.

## Documented divergence between manifests

The lockstep allows the manifests to differ on these keys, and only
these keys:

* `name`, `description` — core vs full
* `require["fisharebest/webtrees"]` — `~2.1.0` vs `~2.2.7`, the first 2.2 release that contains the census check
* `require["magicsunday/webtrees-*"]` — full carries chart deps, core does not
* `config.allow-plugins["magicsunday/webtrees-module-installer-plugin"]`: 2.1 enables the installer-plugin (legacy module-wiring path), and 2.2 disables it (the development install loads modules through VendorModuleService, the image from `bundled_modules/`)
* `extra.patches`: only 2.2 carries the VendorModuleService and the family member entries, and only 2.1 carries the census class entry. The entry for own modules names the patch file of its line

Every other key (authors, license, type, sort-packages, preferred-install, …)
MUST match byte-identically across all four manifests.

## Cross-file invariants

Each invariant is enforced by a `ci-*-lockstep` Make target.

| Invariant | Lockstep target |
| --- | --- |
| Manifests agree on every key outside the documented-divergence set, and per-version `core`/`full` pairs carry identical `extra.patches` and `config.allow-plugins` blocks | `ci-composer-patches-lockstep` |
| Every patch referenced from any manifest applies cleanly against the matching webtrees version in `dev/versions.json` | `ci-patches-apply-lockstep` |

## Patch lifecycle

* `disable-upgrade-prompt.patch` is **permanent**. The bundled image is
  immutable, so webtrees never upgrades itself in place. Upgrades of
  existing installations are temporarily disabled, see
  [`docs/upgrade.md`](../docs/upgrade.md). The patch forces `isUpgradeAvailable()` to return false so the
  control panel does not offer an upgrade.
* `block-upgrade-wizard.patch` is **permanent** for the same reason. The
  pages of the wizard do not ask `isUpgradeAvailable()`, so an address
  that somebody typed or saved would still start an upgrade in place.
* `validate-census-class.patch` is **transitional**. A webtrees release
  that contains the check no longer accepts the patch, so
  `ci-patches-apply-lockstep` fails for its line. Drop the reference from
  the manifests of that line then, together with the rows of its older
  releases in `dev/versions.json`. Once no line needs the patch, remove
  it with its `Dockerfile` guard, `tests/lib/census-check.php`, its part of
  `tests/test-webtrees-patches.sh` and this entry. `ci-webtrees-patches`
  runs the published image of every line, so a new release needs its image
  build first.
* `skip-empty-response-compression.patch` is **transitional**, for every
  line. It is no backport, so it can still apply to a webtrees release that
  solves the problem itself. With each new release remove the reference from
  the manifests of its line and run `make ci-webtrees-patches`. The line no
  longer needs the patch when the empty response check passes. Leave the
  reference out then, and limit the `Dockerfile` guard in both build stages
  to the lines that still have it. Once no line needs the patch, remove it
  with its `Dockerfile` guard, `tests/lib/empty-response-check.php`, its
  call in `tests/test-webtrees-patches.sh` and this entry.
* `skip-cached-family-members.patch` is **transitional** in the same way as
  `validate-census-class.patch`, for the 2.2 line only. Its test is
  `tests/lib/family-members-check.php`.
* `prefer-own-modules-<major.minor>.patch` is **permanent**, because the
  folder `bundled_modules/` exists in this image only. Its test is
  `tests/lib/own-modules-check.php`.
* `add-vendor-module-service.patch` is **transitional**. When webtrees
  core lands an equivalent service, drop the reference from
  `composer-*-2.2.json` (and any future 2.x manifest that picks it up);
  the Dockerfile's post-apply sentinel grep
  (`merge($this->vendorModules())`) will then fail loud and flag the
  patch as redundant.

## Patch convention

Each patch file starts with a free-text intent paragraph(s), then a
blank line, then a standard `git format-patch` body. The intent
paragraph carries enough rationale that a reviewer can decide whether
the patch should still exist without reading the diff. Sentinel strings
the Dockerfile post-apply grep verifies (e.g. `Upgrade-lock: bundled
image is immutable`) MUST be absent from the unpatched file, so the grep
proves that the patch was applied. The census string is an exception on the
2.2 line, where the release contains it.

### Adding a new patch

1. Plant a sentinel string in the patch body that's unique to the hunk.
2. Add an `extra.patches.fisharebest/webtrees` entry referencing
   `patches/<filename>.patch` to every manifest the patch should apply
   to. The `ci-composer-patches-lockstep` invariant requires per-version
   `core`/`full` pairs to stay symmetric — add to both or to neither.
3. Add a post-apply grep guard in the `Dockerfile` `RUN` block. It catches
   a patch that the manifest does not reference. A patch that fails stops
   the build and the development install through
   `COMPOSER_EXIT_ON_PATCH_FAILURE`.
4. Run `make ci-patches-apply-lockstep` to verify the patch applies
   against every webtrees version currently in `dev/versions.json`.

## Bumping webtrees

1. Bump the `webtrees` value(s) in `dev/versions.json`.
2. Run `make ci-patches-apply-lockstep` — fails loud if a patch no
   longer applies. Either regenerate the patch's context anchors against
   the new version, or drop the patch reference from the manifest of the
   version line that's outgrown it.
3. Run `make ci-test` for the lockstep and lint checks.
