<?php

/**
 * Checks which modules webtrees loads when an own module and a bundled one are the same package.
 * tests/test-webtrees-patches.sh mounts the code under test over the one in the image.
 */

declare(strict_types=1);

use Fisharebest\Webtrees\DB;
use Fisharebest\Webtrees\Factories\CacheFactory;
use Fisharebest\Webtrees\I18N;
use Fisharebest\Webtrees\Registry;
use Fisharebest\Webtrees\Services\MigrationService;
use Fisharebest\Webtrees\Services\ModuleService;
use Fisharebest\Webtrees\Webtrees;
use Illuminate\Database\Capsule\Manager;
use Nyholm\Psr7\Factory\Psr17Factory;
use Psr\Http\Message\ResponseFactoryInterface;
use Psr\Http\Message\StreamFactoryInterface;

const DIST = '/opt/webtrees-dist/html';

chdir(DIST . '/vendor/fisharebest/webtrees');
require DIST . '/vendor/autoload.php';

$webtrees = new Webtrees();
$webtrees->bootstrap();
I18N::init('en-US', true);

if (method_exists(DB::class, 'connect')) {
    DB::connect(DB::SQLITE, '', '', ':memory:', '', '', 'wt_', '', '', '', false);
} else {
    $manager = new Manager();
    $manager->addConnection(['driver' => 'sqlite', 'database' => ':memory:', 'prefix' => 'wt_']);
    $manager->setAsGlobal();

    // webtrees 2.1 binds these factories only while it answers a request.
    Webtrees::set(ResponseFactoryInterface::class, new Psr17Factory());
    Webtrees::set(StreamFactoryInterface::class, new Psr17Factory());
}

(new MigrationService())->updateSchema('\Fisharebest\Webtrees\Schema', 'WT_SCHEMA_VERSION', Webtrees::SCHEMA_VERSION);

$bundled = DIST . '/bundled_modules/';
$own     = DIST . '/vendor/fisharebest/webtrees/modules_v4/';

$remove = static function (string $folder): void {
    if (is_dir($folder)) {
        exec('rm -rf ' . escapeshellarg($folder), $output, $status);

        if ($status !== 0) {
            throw new RuntimeException('cannot remove ' . $folder);
        }
    }
};

// The title of the module names its folder, so the test sees whose code ran.
$add = static function (string $folder, ?string $package): void {
    mkdir($folder, 0777, true);
    file_put_contents($folder . '/module.php', <<<'PHP'
        <?php
        return new class extends \Fisharebest\Webtrees\Module\AbstractModule implements \Fisharebest\Webtrees\Module\ModuleCustomInterface {
            use \Fisharebest\Webtrees\Module\ModuleCustomTrait;

            public function title(): string
            {
                return basename(dirname(__DIR__)) . '/' . basename(__DIR__);
            }
        };
        PHP);

    if ($package !== null) {
        file_put_contents($folder . '/composer.json', json_encode(['name' => $package]));
    }
};

$failures = [];

/**
 * Loads the modules with the given own folders and, unless switched off, the bundled
 * charts "fan" and "tree".
 *
 * @param string                    $case        The name of the case in a failure message
 * @param array<string,string|null> $folders     The package per own folder
 * @param array<string,string>      $expected    The folder of the code per module name
 * @param bool                      $withBundled Whether the image has the bundled charts
 */
$check = static function (
    string $case,
    array $folders,
    array $expected,
    bool $withBundled = true,
) use ($add, $bundled, $own, $remove, &$failures): void {
    $remove($bundled);
    $remove($own);
    mkdir($own);

    if ($withBundled) {
        $add($bundled . 'fan', 'example/fan');
        $add($bundled . 'tree', 'example/tree');
    }

    foreach ($folders as $folder => $package) {
        $add($own . $folder, $package);
    }

    Registry::cache(new CacheFactory());

    $loaded = [];

    foreach ((new ModuleService())->all(true) as $name => $module) {
        if (str_starts_with($name, '_') && !str_starts_with($name, '_webtrees-')) {
            $loaded[$name] = $module->title();
        }
    }

    ksort($loaded);

    if ($loaded !== $expected) {
        $failures[] = $case . ': expected ' . json_encode($expected) . ', got ' . json_encode($loaded);
    }
};

$check('no own module', [], [
    '_fan_'  => 'bundled_modules/fan',
    '_tree_' => 'bundled_modules/tree',
]);
$check('an own copy in another folder', ['my-fan' => 'example/fan'], [
    '_my-fan_' => 'modules_v4/my-fan',
    '_tree_'   => 'bundled_modules/tree',
]);
$check('an own copy without a manifest', ['fan' => null], [
    '_fan_'  => 'modules_v4/fan',
    '_tree_' => 'bundled_modules/tree',
]);
$check('another package in a folder of the same name', ['fan' => 'example/other'], [
    '_fan_'  => 'modules_v4/fan',
    '_tree_' => 'bundled_modules/tree',
]);
$check('a disabled own copy', ['fan.disable' => 'example/fan'], [
    '_fan_'  => 'bundled_modules/fan',
    '_tree_' => 'bundled_modules/tree',
]);
$check('an image without bundled modules', ['my-fan' => 'example/fan'], [
    '_my-fan_' => 'modules_v4/my-fan',
], false);

foreach ($failures as $failure) {
    fwrite(STDERR, $failure . "\n");
}

exit($failures === [] ? 0 : 1);
