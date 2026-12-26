<?php

/**
 * Checks that no request reaches the upgrade wizard of webtrees.
 * tests/test-webtrees-patches.sh mounts the code under test over the one in the image.
 */

declare(strict_types=1);

use Fisharebest\Webtrees\Http\Exceptions\HttpNotFoundException;
use Fisharebest\Webtrees\Http\RequestHandlers\UpgradeWizardConfirm;
use Fisharebest\Webtrees\Http\RequestHandlers\UpgradeWizardPage;
use Fisharebest\Webtrees\Http\RequestHandlers\UpgradeWizardStep;
use Fisharebest\Webtrees\I18N;
use Fisharebest\Webtrees\Webtrees;
use Nyholm\Psr7\ServerRequest;

const DIST = '/opt/webtrees-dist/html';

chdir(DIST . '/vendor/fisharebest/webtrees');
require DIST . '/vendor/autoload.php';

(new Webtrees())->bootstrap();
I18N::init('en-US', true);

// The services stay empty, so a handler that gets past the lock ends with another error.
$bare = static fn (string $class): object => (new ReflectionClass($class))->newInstanceWithoutConstructor();

$requests = [
    [UpgradeWizardConfirm::class, []],
    [UpgradeWizardPage::class, []],
    [UpgradeWizardPage::class, ['continue' => '1']],
];

foreach (['', 'Check', 'Prepare', 'Pending', 'Export', 'Download', 'Unzip', 'Copy'] as $step) {
    $requests[] = [UpgradeWizardStep::class, ['step' => $step]];
}

$failed = false;

foreach ($requests as [$class, $query]) {
    $name = substr(strrchr($class, '\\'), 1) . ' ' . json_encode($query);

    try {
        $bare($class)->handle((new ServerRequest('GET', 'https://example.org/'))->withQueryParams($query));
        $result = 'an answer';
    } catch (HttpNotFoundException) {
        continue;
    } catch (Throwable $exception) {
        $result = $exception::class;
    }

    echo $name, ' gave ', $result, "\n";
    $failed = true;
}

exit($failed ? 1 : 0);
