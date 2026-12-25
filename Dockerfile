ARG PHP_VERSION=8.3
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown
ARG WEBTREES_VERSION=2.2.7
# Optional digest suffix appended to the upstream php:<minor>-fpm-alpine
# base reference; empty = pull by rolling tag. CI passes the value from
# dev/php_digests.lock as `@sha256:…` (the leading `@` lets the FROM line
# do a plain concatenation), so a tag republish cannot silently swap the
# base image mid-build. Local `make build` leaves it empty and stays
# digest-free.
ARG PHP_DIGEST_REF=""
# NGINX_BASE must be declared at file-global scope (before any FROM)
# so the nginx-build stage's `FROM nginx:${NGINX_BASE}-alpine` can
# interpolate it. An ARG declared inside an earlier stage goes out of
# scope at the next FROM and BuildKit then sees `nginx:-alpine`,
# failing with "invalid reference format". The stage itself re-declares
# `ARG NGINX_BASE` past its FROM to use the value in LABEL etc. — see
# scoping rules in BuildKit docs.
ARG NGINX_BASE=1.30
# Node major of the buildbox and the module base image. It has to equal the `node-version` of
# the JavaScript checks in the module workflows, so that a bundle is built on the major that
# its code is tested on.
ARG NODE_VERSION=26

# Share one verified release asset between production and module tooling.
FROM scratch AS php-extension-installer
ADD --checksum=sha256:2f9a863fcf606b8180893334724f6bd5cb1581fbbe168d433432334d250b3161 \
    https://github.com/mlocati/docker-php-extension-installer/releases/download/2.13.4/install-php-extensions \
    /install-php-extensions

# The PHP image of the runtime. PHP_DIGEST_REF is concatenated onto the tag,
# CI passes `@sha256:…` so that the image resolves by digest. A local
# `make build` leaves it empty and uses the rolling tag.
FROM php:${PHP_VERSION}-fpm-alpine${PHP_DIGEST_REF} AS php-source

# The exact release of that image, for the package resolution of the
# webtrees stages.
FROM php-source AS php-release
RUN php -r 'echo PHP_VERSION;' > /php-release

####################
# WEBTREES BUILD   #
####################
# Throwaway stage that composer-installs webtrees from the version-scoped
# setup/composer-core-<major.minor>.json manifest (selected by WEBTREES_VERSION),
# applies the patches it references via cweagans/composer-patches, and prepares
# the public/ + html→public layout the entrypoint copies into /var/www.
#
# Major-pin: `composer:2` auto-rolls within the 2.x line so patch and
# minor bumps land without a manual update. A stricter pin would block
# them; loosening to `composer:latest` would let a 3.x release land
# silently and break this build.
FROM composer:2 AS webtrees-build

# pipefail is retained as a safety net should a piped command be added to the
# RUN below (and to satisfy DL4006 if so). The patches/ stray-file guard
# deliberately avoids `find … | grep -q`, which lies on the failure path
# under pipefail (the `grep -q` consumer SIGPIPE-kills find and the leading
# `!` inverts the signal back to success) — see its capture-then-test below.
SHELL ["/bin/ash", "-o", "pipefail", "-c"]

# Re-declare with a default so an empty --build-arg from compose does not
# collapse the JSON values when composer reads them.
ARG WEBTREES_VERSION=2.2.7

WORKDIR /build

# Copy the version-scoped composer manifests, the shared patches dir, and
# the front-controller wrapper. The RUN block below picks the manifest
# matching WEBTREES_VERSION's major.minor — keeping per-version-line config
# (patch sets, plugin allow-lists, chart constraints) directly in version-
# controlled JSON instead of synthesising it at build time.
COPY setup/composer-core-2.1.json /build/composer-core-2.1.json
COPY setup/composer-core-2.2.json /build/composer-core-2.2.json
COPY setup/patches /build/patches
COPY --from=php-release /php-release /tmp/php-release
COPY setup/public /build/public

# SC2016: the later `grep -q 'merge($this->vendorModules())'` quotes the
# literal PHP expression — `$this` must NOT be shell-expanded. False
# positive; suppress.
# `test -n` rather than `[ -n ]`, and the sed script below single-quoted
# rather than escaped inside double quotes: Semgrep's Dockerfile parser reads
# a RUN opening with `[` as exec form and trips over `[^\"]` in a
# double-quoted string, then leaves this whole instruction unscanned (#219).
# hadolint ignore=SC2016
RUN test -n "${WEBTREES_VERSION}" || { echo "WEBTREES_VERSION cannot be empty" >&2; exit 1; } \
 # Select the composer manifest matching WEBTREES_VERSION's major.minor.
 # Unknown lines fail loud — adding a new webtrees-major.minor needs a
 # matching setup/composer-core-X.Y.json file.
 && case "${WEBTREES_VERSION}" in \
        2.1.*) cp composer-core-2.1.json composer.json ;; \
        2.2.*) cp composer-core-2.2.json composer.json ;; \
        *) echo "no composer manifest for WEBTREES_VERSION=${WEBTREES_VERSION}" >&2; exit 1 ;; \
    esac \
 # Pin fisharebest/webtrees to the exact version this image bundles.
 # The manifest carries a "~2.X.0" range for the dev bootstrap; the image
 # locks to one exact version so the OCI label and the on-disk install
 # cannot drift.
 && sed -i 's|"fisharebest/webtrees": "[^"]*"|"fisharebest/webtrees": "'"${WEBTREES_VERSION}"'"|' composer.json \
 # Pin composer's resolution platform to the target image's PHP release. The
 # minor alone is not enough, because a package can require a later patch
 # release than the first one of the minor.
 # The composer:2 image ships whatever PHP version Alpine packages (currently
 # 8.5.x); without an explicit platform, composer resolves transitive deps
 # against that latest version and bakes a `>= 8.5` platform-check into
 # vendor/composer/platform_check.php — which then refuses to load at runtime
 # on the php:${PHP_VERSION}-fpm-alpine image (HTTP 500 before webtrees ever
 # starts). The pin makes resolution match the deployment target.
 && composer config platform.php "$(cat /tmp/php-release)" \
 # Composer 2.10+ blocks dependency resolution when a required package carries
 # a published security advisory. This image is an immutable packaging of a
 # fixed upstream webtrees release: it reproduces upstream's exact pinned
 # dependency set and cannot alter it, so enforcing advisory policy here would
 # only break the faithful build. Disable the resolution block — the advisory
 # is NOT swallowed: `composer audit` below reports it on every build.
 && composer config policy.advisories.block false \
 # --ignore-platform-req=ext-*: the composer:2 image lacks the PHP extensions
 # webtrees needs (gd, intl, exif, ...). The php-base stage installs them;
 # we only need composer to resolve and unpack here.
 && COMPOSER_EXIT_ON_PATCH_FAILURE=1 composer install \
        --no-dev \
        --no-scripts \
        --no-progress \
        --no-interaction \
        --classmap-authoritative \
        --prefer-dist \
        --ignore-platform-req=ext-gd \
        --ignore-platform-req=ext-intl \
        --ignore-platform-req=ext-exif \
        --ignore-platform-req=ext-imagick \
        --ignore-platform-req=ext-zip \
 # Surface every security advisory the bundled (immutable) dependency set
 # carries, in the build log, on every build. Non-fatal by design: it must not
 # break the faithful packaging of a released webtrees version, but it also
 # never hides a CVE. The listing ends once upstream bumps off the affected
 # versions and the manifest drops its ignore entries.
 && { composer audit --no-dev --format=plain || true; } \
 # Verify each patch actually applied, by a string that the patch adds.
 # COMPOSER_EXIT_ON_PATCH_FAILURE has stopped the build before when a patch
 # fails, so the guards catch a patch that the manifest does not reference.
 # A 2.2 release brings the census check itself, so there that guard only
 # rejects a release without the check.
 && grep -q "Upgrade-lock: bundled image is immutable" \
        vendor/fisharebest/webtrees/app/Services/UpgradeService.php \
 && { grep -q "Invalid census" \
        vendor/fisharebest/webtrees/app/Module/CensusAssistantModule.php \
        || { echo "webtrees ${WEBTREES_VERSION} lacks the census check, the 2.2 line needs 2.2.7 or later (WEBTREES_VERSION in .env)" >&2; exit 1; }; } \
 && grep -q "An empty body would become a non-empty stream" \
        vendor/fisharebest/webtrees/app/Http/Middleware/CompressResponse.php \
 # The patches add-vendor-module-service.patch and skip-cached-family-members.patch
 # are referenced only from the 2.2 manifests.
 && case "${WEBTREES_VERSION}" in \
        2.2.*) \
            test -f vendor/fisharebest/webtrees/app/Services/Composer/VendorModuleService.php \
            && grep -q 'merge($this->vendorModules())' \
                vendor/fisharebest/webtrees/app/Services/ModuleService.php \
            && grep -q 'if ($xrefs !== \[\])' \
                vendor/fisharebest/webtrees/app/Factories/FamilyFactory.php \
            ;; \
    esac \
 # Reject stray files in patches/ — only .patch files should land there.
 # Capture-then-test rather than `find … | grep -q`: under `pipefail` the
 # `grep -q` consumer closes the pipe on its first match and SIGPIPE-kills
 # find once its output overflows the pipe buffer, and the leading `!` would
 # then invert that non-zero exit back to success — passing the guard with
 # stray files present. Asserting on the captured list keeps no live pipe.
 && stray_files="$(find patches -mindepth 1 -type f ! -name '*.patch')" \
 && { [ -z "${stray_files}" ] || { echo "stray non-patch files in patches/: ${stray_files}" >&2; exit 1; }; } \
 # composer install --prefer-dist pulls fisharebest/webtrees from packagist,
 # which strips resources/lang/<locale>/messages.po via .gitattributes
 # export-ignore. Without those files webtrees' SetupWizard fatals on the
 # very first non-English request (file(.../messages.po): No such file). The
 # dev workflow handles this via scripts/build/update-languages.sh as a
 # post-autoload-dump composer script, but the build runs `composer install
 # --no-scripts` (composer:2 image lacks the PHP extensions some webtrees
 # scripts could need) so the lang dir stays empty unless we fetch it
 # explicitly. Sparse-checkout `/resources/lang` from upstream's git at the
 # pinned WEBTREES_VERSION tag and overlay the files; everything else stays
 # composer-managed.
 && git clone --quiet --no-checkout --depth=1 --filter=tree:0 \
        --branch "${WEBTREES_VERSION}" \
        https://github.com/fisharebest/webtrees.git /tmp/webtrees-lang \
 && git -C /tmp/webtrees-lang sparse-checkout set --no-cone /resources/lang \
 && git -C /tmp/webtrees-lang checkout --quiet \
 && cp -Rf /tmp/webtrees-lang/resources/lang/* vendor/fisharebest/webtrees/resources/lang/ \
 && rm -rf /tmp/webtrees-lang \
 # Promote webtrees' data/ directory out of vendor/ and replace it with a
 # relative symlink. Webtrees' Webtrees::DATA_DIR is hardcoded to
 # vendor/fisharebest/webtrees/data/; the symlink redirects that to the
 # top-level /var/www/html/data, which is the path end-users actually mount.
 # Result: no INDEX_DIRECTORY site-setting override needed for the
 # mount to work — webtrees' default resolves to the user's volume.
 && mv vendor/fisharebest/webtrees/data data \
 && ln -s ../../../data vendor/fisharebest/webtrees/data \
 # Stage the final layout under html/. The entrypoint copies /opt/webtrees-dist/.
 # into /var/www/ so the result lands at /var/www/html/{composer.json,vendor,public,data},
 # matching the classic PHP-hosting convention end-users expect. nginx serves
 # /var/www/html/public — no symlink trickery needed there. The patches/ directory
 # is intentionally not carried over; patches were applied at build time and
 # are not needed at runtime.
 && mkdir -p /opt/webtrees-dist/html \
 && mv composer.json composer.lock vendor public data /opt/webtrees-dist/html/ \
 && rm -rf /build/patches \
 && test -f /opt/webtrees-dist/html/public/index.php \
 && test -d /opt/webtrees-dist/html/vendor/fisharebest/webtrees \
 && test -L /opt/webtrees-dist/html/vendor/fisharebest/webtrees/data \
 && test -f /opt/webtrees-dist/html/data/.htaccess


##########################
# WEBTREES BUILD (FULL)  #
##########################
# Magic-Sunday-Edition: webtrees core + fan/pedigree/descendants charts.
# Same install pipeline as webtrees-build, different composer manifest.
# webtrees-statistics is deferred until the module is published to Packagist.
# Major-pin — same rationale as webtrees-build above.
FROM composer:2 AS webtrees-build-full

# pipefail — same rationale as webtrees-build above.
SHELL ["/bin/ash", "-o", "pipefail", "-c"]

ARG WEBTREES_VERSION=2.2.7

WORKDIR /build

COPY setup/composer-full-2.1.json /build/composer-full-2.1.json
COPY setup/composer-full-2.2.json /build/composer-full-2.2.json
COPY setup/patches /build/patches
COPY --from=php-release /php-release /tmp/php-release
COPY setup/public /build/public

# SC2016: see the webtrees-build stage above — `$this` in the grep
# pattern is the literal PHP expression, intentionally single-quoted.
# hadolint ignore=SC2016
RUN test -n "${WEBTREES_VERSION}" || { echo "WEBTREES_VERSION cannot be empty" >&2; exit 1; } \
 # Select the per-version manifest. See webtrees-build for the rationale
 # (version-scoped patch sets + chart constraints + plugin allow-lists
 # carried directly in JSON instead of synthesised at build time).
 && case "${WEBTREES_VERSION}" in \
        2.1.*) cp composer-full-2.1.json composer.json ;; \
        2.2.*) cp composer-full-2.2.json composer.json ;; \
        *) echo "no composer-full manifest for WEBTREES_VERSION=${WEBTREES_VERSION}" >&2; exit 1 ;; \
    esac \
 && sed -i 's|"fisharebest/webtrees": "[^"]*"|"fisharebest/webtrees": "'"${WEBTREES_VERSION}"'"|' composer.json \
 # Mirror the platform-pin from webtrees-build (see comment there) so the
 # full edition's transitive deps resolve against the deployment PHP
 # release, not the composer:2 image's PHP release.
 && composer config platform.php "$(cat /tmp/php-release)" \
 # Disable Composer 2.10+'s advisory resolution block (see the webtrees-build
 # stage for the rationale): this immutable image faithfully reproduces an
 # upstream release's pinned deps and cannot change them. `composer audit`
 # below still reports every advisory — nothing is hidden.
 && composer config policy.advisories.block false \
 && COMPOSER_EXIT_ON_PATCH_FAILURE=1 composer install \
        --no-dev \
        --no-scripts \
        --no-progress \
        --no-interaction \
        --classmap-authoritative \
        --prefer-dist \
        --ignore-platform-req=ext-gd \
        --ignore-platform-req=ext-intl \
        --ignore-platform-req=ext-exif \
        --ignore-platform-req=ext-imagick \
        --ignore-platform-req=ext-zip \
 # Report every advisory in the bundled dependency set (non-fatal); see the
 # webtrees-build stage. Never hides a CVE, never breaks the faithful build.
 && { composer audit --no-dev --format=plain || true; } \
 # Patch-applied guards (same sentinels as core; VendorModuleService is
 # 2.2.x-only).
 && grep -q "Upgrade-lock: bundled image is immutable" \
        vendor/fisharebest/webtrees/app/Services/UpgradeService.php \
 && { grep -q "Invalid census" \
        vendor/fisharebest/webtrees/app/Module/CensusAssistantModule.php \
        || { echo "webtrees ${WEBTREES_VERSION} lacks the census check, the 2.2 line needs 2.2.7 or later (WEBTREES_VERSION in .env)" >&2; exit 1; }; } \
 && grep -q "An empty body would become a non-empty stream" \
        vendor/fisharebest/webtrees/app/Http/Middleware/CompressResponse.php \
 && case "${WEBTREES_VERSION}" in \
        2.2.*) \
            test -f vendor/fisharebest/webtrees/app/Services/Composer/VendorModuleService.php \
            && grep -q 'merge($this->vendorModules())' \
                vendor/fisharebest/webtrees/app/Services/ModuleService.php \
            && grep -q 'if ($xrefs !== \[\])' \
                vendor/fisharebest/webtrees/app/Factories/FamilyFactory.php \
            ;; \
    esac \
 # Reject stray files in patches/ — only .patch files should land there.
 # Capture-then-test (see the webtrees-build stage for the pipefail/SIGPIPE
 # rationale): `find … | grep -q` lies on the failure path here.
 && stray_files="$(find patches -mindepth 1 -type f ! -name '*.patch')" \
 && { [ -z "${stray_files}" ] || { echo "stray non-patch files in patches/: ${stray_files}" >&2; exit 1; }; } \
 # Verify Magic-Sunday charts landed in the version-appropriate location.
 # The 2.1.x manifest allows `magicsunday/webtrees-module-installer-plugin`
 # (no VendorModuleService patch exists for 2.1 core), so the plugin
 # relocates each chart to `vendor/fisharebest/webtrees/modules_v4/<chart>/`
 # — where webtrees 2.1's native module loader picks them up. The 2.2.x
 # manifest explicitly disables the plugin (`: false`) because the
 # add-vendor-module-service.patch teaches 2.2 core to load modules
 # directly from `vendor/magicsunday/`. Same goal (charts loadable as
 # modules), different layouts driven by what each core release supports.
 && case "${WEBTREES_VERSION}" in \
        2.1.*) \
            test -d vendor/fisharebest/webtrees/modules_v4/webtrees-fan-chart \
            && test -d vendor/fisharebest/webtrees/modules_v4/webtrees-pedigree-chart \
            && test -d vendor/fisharebest/webtrees/modules_v4/webtrees-descendants-chart \
            ;; \
        2.2.*) \
            test -d vendor/magicsunday/webtrees-fan-chart \
            && test -d vendor/magicsunday/webtrees-pedigree-chart \
            && test -d vendor/magicsunday/webtrees-descendants-chart \
            ;; \
    esac \
 # composer install --prefer-dist pulls fisharebest/webtrees from packagist,
 # which strips resources/lang/<locale>/messages.po via .gitattributes
 # export-ignore. Without those files webtrees' SetupWizard fatals on the
 # very first non-English request (file(.../messages.po): No such file). The
 # dev workflow handles this via scripts/build/update-languages.sh as a
 # post-autoload-dump composer script, but the build runs `composer install
 # --no-scripts` (composer:2 image lacks the PHP extensions some webtrees
 # scripts could need) so the lang dir stays empty unless we fetch it
 # explicitly. Sparse-checkout `/resources/lang` from upstream's git at the
 # pinned WEBTREES_VERSION tag and overlay the files; everything else stays
 # composer-managed.
 && git clone --quiet --no-checkout --depth=1 --filter=tree:0 \
        --branch "${WEBTREES_VERSION}" \
        https://github.com/fisharebest/webtrees.git /tmp/webtrees-lang \
 && git -C /tmp/webtrees-lang sparse-checkout set --no-cone /resources/lang \
 && git -C /tmp/webtrees-lang checkout --quiet \
 && cp -Rf /tmp/webtrees-lang/resources/lang/* vendor/fisharebest/webtrees/resources/lang/ \
 && rm -rf /tmp/webtrees-lang \
 # Layout promotion (same as core)
 && mv vendor/fisharebest/webtrees/data data \
 && ln -s ../../../data vendor/fisharebest/webtrees/data \
 && mkdir -p /opt/webtrees-dist/html \
 && mv composer.json composer.lock vendor public data /opt/webtrees-dist/html/ \
 && rm -rf /build/patches \
 && test -f /opt/webtrees-dist/html/public/index.php \
 && test -d /opt/webtrees-dist/html/vendor/fisharebest/webtrees \
 && test -L /opt/webtrees-dist/html/vendor/fisharebest/webtrees/data \
 && test -f /opt/webtrees-dist/html/data/.htaccess


###############
# PHP RUNTIME #
###############
# Shared base: PHP-FPM, extensions, entrypoint. Both production tracks
# (php-build core, php-build-full Magic-Sunday-Edition) derive from this
# stage so the PHP runtime is built once.
FROM php-source AS php-base

# docker-entrypoint.sh dependencies.
#
# DL3018 (pin apk versions) intentionally suppressed: this image tracks a
# rolling Alpine base (see check-alpine.yml), so pinning every package
# patch version would generate churn on every base bump without
# reproducibility gain — the next bump rotates all packages anyway.
# hadolint ignore=DL3018
RUN apk update && \
    apk upgrade --no-cache && \
    apk add --no-cache \
    bash \
    tzdata

# Add PHP extension installer
COPY --from=php-extension-installer /install-php-extensions /usr/local/bin/install-php-extensions

# Install required PHP extensions.
# bcmath: not required by the pinned 2.2.x webtrees set this image bundles, but
# a hard requirement on the dev-main line (webtrees → tecnickcom/tc-lib-pdf →
# tc-lib-barcode, which requires ext-bcmath). Installed so the runtime image and
# the buildbox both carry it; the buildbox needs it because a module
# `composer update` can resolve against dev-main (the modules pin
# `~2.2.0 || dev-main`).
# pdo_sqlite is installed alongside pdo_mysql so a future SQLite backend can
# be selected purely via env var without an image rebuild.
RUN chmod +x /usr/local/bin/install-php-extensions && \
    install-php-extensions \
        bcmath \
        exif \
        gd \
        imagick \
        intl \
        opcache \
        pdo_mysql \
        pdo_sqlite \
        zip

# Custom PHP configuration
COPY rootfs/usr/local/etc/php/conf.d/*.ini $PHP_INI_DIR/conf.d/

# php-fpm pool overrides — `zz-catch-workers-output.conf` makes the FPM
# master forward worker stdout/stderr to docker logs so php errors and
# any sendmail_path-invoked subprocess output stay visible.
COPY rootfs/usr/local/etc/php-fpm.d/*.conf /usr/local/etc/php-fpm.d/

# Entrypoint
COPY rootfs/docker-entrypoint.sh /docker-entrypoint.sh
RUN chmod +x /docker-entrypoint.sh

ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["php-fpm"]


#######################
# WEBTREES CORE IMAGE #
#######################
FROM php-base AS php-build

# Re-declare ARGs (out of scope across FROM boundaries)
ARG PHP_VERSION=8.3
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown
ARG WEBTREES_VERSION=2.2.7

LABEL org.opencontainers.image.title="Webtrees PHP-FPM" \
      org.opencontainers.image.description="PHP-FPM runtime with bundled webtrees ${WEBTREES_VERSION}." \
      org.opencontainers.image.authors="Rico Sonntag <mail@ricosonntag.de>" \
      org.opencontainers.image.vendor="Rico Sonntag" \
      org.opencontainers.image.documentation="https://github.com/magicsunday/webtrees-docker#readme" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${WEBTREES_VERSION}-php${PHP_VERSION}" \
      org.opencontainers.image.url="https://github.com/magicsunday/webtrees-docker#readme" \
      org.opencontainers.image.source="https://github.com/magicsunday/webtrees-docker.git" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.base.name="php:${PHP_VERSION}-fpm-alpine" \
      org.opencontainers.image.ref.name="webtrees-php:${PHP_VERSION}" \
      net.webtrees.upgrade-locked="true"

# Bundle the composer-installed webtrees for first-run initialisation.
COPY --from=webtrees-build /opt/webtrees-dist /opt/webtrees-dist


##############################
# WEBTREES FULL EDITION      #
##############################
FROM php-base AS php-build-full

ARG PHP_VERSION=8.3
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown
ARG WEBTREES_VERSION=2.2.7

LABEL org.opencontainers.image.title="Webtrees PHP-FPM (Magic-Sunday-Edition)" \
      org.opencontainers.image.description="PHP-FPM runtime with bundled webtrees ${WEBTREES_VERSION} + Magic-Sunday charts (fan, pedigree, descendants)." \
      org.opencontainers.image.authors="Rico Sonntag <mail@ricosonntag.de>" \
      org.opencontainers.image.vendor="Rico Sonntag" \
      org.opencontainers.image.documentation="https://github.com/magicsunday/webtrees-docker#readme" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${WEBTREES_VERSION}-php${PHP_VERSION}" \
      org.opencontainers.image.url="https://github.com/magicsunday/webtrees-docker#readme" \
      org.opencontainers.image.source="https://github.com/magicsunday/webtrees-docker.git" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.base.name="php:${PHP_VERSION}-fpm-alpine" \
      org.opencontainers.image.ref.name="webtrees-php-full:${PHP_VERSION}" \
      net.webtrees.upgrade-locked="true" \
      net.webtrees.edition="full"

COPY --from=webtrees-build-full /opt/webtrees-dist /opt/webtrees-dist


###############
# NODE SOURCE #
###############
# The official Node image, so that the buildbox and the module base image run the Node of the CI
# checks and not the package of the Alpine release. Both copy the whole bin directory, because
# that keeps npm and npx as links. The entrypoint of the Node image is of no use there.
FROM node:${NODE_VERSION}-alpine AS node-source

RUN rm /usr/local/bin/docker-entrypoint.sh


############
# BUILDBOX #
############
FROM php-build AS build-box

# Re-declare ARGs (same reason as in php-build stage).
ARG PHP_VERSION=8.3
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown
ARG WEBTREES_VERSION=2.2.7
ARG DOCKER_SERVER=ghcr.io/magicsunday

ENV COMPOSER_ALLOW_SUPERUSER=1

# Install xdebug (development only) and clean up the extension installer
RUN install-php-extensions xdebug && \
    rm -f /usr/local/bin/install-php-extensions

COPY --from=node-source /usr/local/bin/ /usr/local/bin/
COPY --from=node-source /usr/local/lib/node_modules/ /usr/local/lib/node_modules/

# Installing required extensions
# The Node binary needs libatomic (amd64 only) and libstdc++. The version calls stop the build
# when Node misses a library, because no later step starts it.
# DL3018 (pin apk versions) intentionally suppressed: this image tracks a
# rolling Alpine base (see check-alpine.yml), so pinning every package
# patch version would generate churn on every base bump without
# reproducibility gain — the next bump rotates all packages anyway.
# hadolint ignore=DL3018
RUN apk add --no-cache \
        acl \
        findutils \
        git \
        jq \
        libatomic \
        libstdc++ \
        make \
        ncurses \
        nano \
        openssh-client \
        patch \
        shadow \
        sudo \
        zip && \
    node --version && \
    npm --version

# Install composer
COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer

# Clean up
# SC2114 (deletes a system directory) fires on /usr/include/*. The header
# files are not needed in the development image and are removed on purpose.
# hadolint ignore=SC2114
RUN rm -rf /tmp/* /var/tmp/* && \
    rm -rf /usr/src/* /usr/include/* /usr/lib/*.a && \
    rm -rf /usr/share/doc /usr/share/man /usr/share/info

COPY rootfs/ /

# Set executable permissions for all entrypoint scripts
RUN chmod +x /docker-entrypoint.sh /opt/root-entrypoint.sh /opt/user-entrypoint.sh

LABEL org.opencontainers.image.title="Webtrees Buildbox" \
      org.opencontainers.image.description="Development environment for webtrees with Composer, Node.js, Git and xdebug." \
      org.opencontainers.image.authors="Rico Sonntag <mail@ricosonntag.de>" \
      org.opencontainers.image.vendor="Rico Sonntag" \
      org.opencontainers.image.documentation="https://github.com/magicsunday/webtrees-docker#readme" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${WEBTREES_VERSION}-php${PHP_VERSION}" \
      org.opencontainers.image.url="https://github.com/magicsunday/webtrees-docker#readme" \
      org.opencontainers.image.source="https://github.com/magicsunday/webtrees-docker.git" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.base.name="${DOCKER_SERVER}/webtrees-php:${PHP_VERSION}" \
      org.opencontainers.image.ref.name="webtrees-buildbox:${PHP_VERSION}"

ENTRYPOINT ["/docker-entrypoint.sh", "/opt/user-entrypoint.sh"]


##################
# MODULE BASE    #
##################
# Tooling for the Make targets of the webtrees modules (build, lint, lang,
# dist): Node and npm, gettext, make, git, Composer and the PHP CLI. No FPM,
# no additional extensions beyond those that Composer needs to resolve webtrees
# and no webtrees itself, so the image stays small enough for the container
# checks of the module CI. The release publishing steps use the host tools,
# such as the GitHub CLI, and are not part of the image.
# PHP is the CLI variant of the PHP build argument. The module targets do not
# depend on the PHP version, so CI publishes the newest minor only.
FROM php:${PHP_VERSION}-cli-alpine AS module-base

ARG PHP_VERSION=8.3
ARG NODE_VERSION
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

COPY --from=node-source /usr/local/bin/ /usr/local/bin/
COPY --from=node-source /usr/local/lib/node_modules/ /usr/local/lib/node_modules/

# The Node binary needs libatomic (amd64 only) and libstdc++, and the catalog check of the shared
# i18n workflow needs python3. ncurses provides tput for the colors, util-linux-misc provides
# column and coreutils provides the cat with the squeeze option for the help listing of the
# module Make files.
# The extensions gd, intl and zip are installed below, because Composer needs them to resolve
# the module dependencies.
# The version calls stop the build when Node misses a library, because no later step starts it.
# npm leaves a cache of root behind that another user of the image cannot write to.
# DL3018 (pin apk versions) intentionally suppressed. This image tracks a rolling Alpine base,
# the same reasoning as in the buildbox stage.
# hadolint ignore=DL3018
RUN apk add --no-cache \
        bash \
        coreutils \
        findutils \
        gettext \
        git \
        jq \
        libatomic \
        libstdc++ \
        make \
        ncurses \
        python3 \
        unzip \
        util-linux-misc \
        zip && \
    node --version && \
    npm --version && \
    rm -rf /tmp/node-compile-cache

COPY --from=php-extension-installer /install-php-extensions /usr/local/bin/install-php-extensions
RUN chmod +x /usr/local/bin/install-php-extensions && \
    install-php-extensions gd intl zip && \
    rm -f /usr/local/bin/install-php-extensions

COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer

WORKDIR /app

LABEL org.opencontainers.image.title="Webtrees Module Base" \
      org.opencontainers.image.description="Node, gettext, make, git, Composer and the PHP CLI for the Make targets of the webtrees modules." \
      org.opencontainers.image.authors="Rico Sonntag <mail@ricosonntag.de>" \
      org.opencontainers.image.vendor="Rico Sonntag" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.source="https://github.com/magicsunday/webtrees-docker.git" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.ref.name="webtrees-docker-module-base:node${NODE_VERSION}-php${PHP_VERSION}"


##################
# NGINX          #
##################
# Pre-baked nginx with webtrees configs and an empty /etc/nginx/conf.d/custom/
# directory that users override-mount for their own snippets.
# NGINX_BASE is the single point of truth for the nginx minor — CI
# passes the value from dev/nginx-version.json `.nginx_base`. Local
# `make build` falls back to the file-global default near the top of
# this Dockerfile; ci-env-dist-pins-lockstep keeps that default in
# sync with `.env.dist`'s mirror of the same JSON.
FROM nginx:${NGINX_BASE}-alpine AS nginx-build

# pipefail makes a failing `nginx -t` surface at the pipe rather than
# being masked by tee's exit. The grep guards below would also catch the
# same case downstream, but pipefail keeps the failure attributed to
# nginx itself and satisfies DL4006.
SHELL ["/bin/ash", "-o", "pipefail", "-c"]

# Re-declare past the FROM so the rest of this stage can interpolate it
# into LABEL values and downstream FROM stages.
ARG NGINX_BASE=1.30
ARG NGINX_CONFIG_REVISION=1
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="Webtrees nginx" \
      org.opencontainers.image.description="nginx with webtrees configs and override-hook." \
      org.opencontainers.image.authors="Rico Sonntag <mail@ricosonntag.de>" \
      org.opencontainers.image.vendor="Rico Sonntag" \
      org.opencontainers.image.documentation="https://github.com/magicsunday/webtrees-docker#readme" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${NGINX_BASE}-r${NGINX_CONFIG_REVISION}" \
      org.opencontainers.image.url="https://github.com/magicsunday/webtrees-docker#readme" \
      org.opencontainers.image.source="https://github.com/magicsunday/webtrees-docker.git" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.base.name="nginx:${NGINX_BASE}-alpine" \
      org.opencontainers.image.ref.name="webtrees-nginx:${NGINX_BASE}-r${NGINX_CONFIG_REVISION}"

# Baked configs: conf.d, includes, templates.
COPY rootfs/etc/nginx/conf.d /etc/nginx/conf.d
COPY rootfs/etc/nginx/includes /etc/nginx/includes
COPY rootfs/etc/nginx/templates /etc/nginx/templates

# Entrypoint hooks that the upstream nginx image runs from
# /docker-entrypoint.d/ before exec'ing nginx. Used to render
# operator-supplied NGINX_TRUSTED_PROXIES into trust-proxy-extra.conf.
COPY rootfs/docker-entrypoint.d /docker-entrypoint.d
RUN chmod +x /docker-entrypoint.d/*.sh

# Empty override directory — users mount their own snippets in.
RUN mkdir -p /etc/nginx/conf.d/custom

# Validate config at build time so syntax errors fail the build.
# Two prep steps are needed before `nginx -t` works:
#   1. Run the upstream image's envsubst script so the templates/ directory
#      becomes a concrete /etc/nginx/conf.d/10-variables.conf — otherwise
#      $enforce_https resolves to an unknown variable.
#   2. Stub the `phpfpm` upstream to loopback. nginx -t resolves upstream
#      hostnames; the build network has no DNS for the compose service name.
#      The stub is supplied by the CI build step as a buildx --add-host
#      (`add-hosts: phpfpm=127.0.0.1`), which buildkit injects into the
#      RUN sandbox's /etc/hosts without making the file writable. Docker
#      overrides /etc/hosts at runtime with the real network entry, so the
#      build-time stub never reaches a running container.
RUN ENFORCE_HTTPS=FALSE /docker-entrypoint.d/20-envsubst-on-templates.sh \
 && nginx -t -c /etc/nginx/nginx.conf 2>&1 | tee /tmp/nginx-t.log \
 && grep -q "syntax is ok" /tmp/nginx-t.log \
 && grep -q "test is successful" /tmp/nginx-t.log \
 && rm -f /etc/nginx/conf.d/10-variables.conf /tmp/nginx-t.log
