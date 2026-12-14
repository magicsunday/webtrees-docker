<?php

/**
 * Front controller for the bundled webtrees image.
 *
 * Bootstraps the composer autoloader and dispatches to webtrees. The
 * image is built per webtrees line, and the lines have different entry
 * points, so the installed version picks the one to call.
 */

declare(strict_types=1);

use Fisharebest\Webtrees\Webtrees;

(static function () {
    require dirname(__DIR__) . '/vendor/autoload.php';

    if (version_compare(Webtrees::VERSION, '2.2.0', '>=')) {
        return Webtrees::new()->run(PHP_SAPI);
    }

    // The 2.1 command line does nothing, so fail instead of reporting success.
    if (PHP_SAPI === 'cli') {
        fwrite(STDERR, "webtrees 2.1 has no command line\n");
        exit(1);
    }

    $webtrees = new Webtrees();
    $webtrees->bootstrap();
    $webtrees->httpRequest();

    return 0;
})();
