<?php

/**
 * Runs the Census Assistant of the webtrees release in this image.
 * tests/test-webtrees-patches.sh mounts the code under test over the one in the image.
 */

declare(strict_types=1);

use Fisharebest\Webtrees\Census\Census;
use Fisharebest\Webtrees\Census\CensusInterface;
use Fisharebest\Webtrees\Http\Exceptions\HttpBadRequestException;
use Fisharebest\Webtrees\I18N;
use Fisharebest\Webtrees\Individual;
use Fisharebest\Webtrees\Module\CensusAssistantModule;
use Fisharebest\Webtrees\Webtrees;
use Nyholm\Psr7\Factory\Psr17Factory;

// The dependencies of the 2.1 line are older than the PHP versions of its images.
error_reporting(E_ALL & ~E_DEPRECATED);

const DIST = '/opt/webtrees-dist/html';

chdir(DIST . '/vendor/fisharebest/webtrees');
require DIST . '/vendor/autoload.php';

// The 2.1 line has no named constructor.
$webtrees = method_exists(Webtrees::class, 'new') ? Webtrees::new() : new Webtrees();
$webtrees->bootstrap();
I18N::init('en-US', true);

$module  = new CensusAssistantModule();
$request = (new Psr17Factory())->createServerRequest('POST', 'https://example.com/');

$header = static fn (string $class): string => (string) $module
    ->postCensusHeaderAction($request->withParsedBody(['census' => $class]))
    ->getBody();

// The check comes before the first use of the individual.
$individual = (new ReflectionClass(Individual::class))->newInstanceWithoutConstructor();
$save       = static fn (string $class): string => $module->updateCensusAssistant(
    $request->withParsedBody([
        'ca_title'       => '',
        'ca_place'       => '',
        'ca_citation'    => '',
        'ca_individuals' => ['xref' => []],
        'ca_notes'       => '',
        'ca_census'      => $class,
    ]),
    $individual,
    '',
    '',
    false
);

$failures = [];
$offered  = 0;
$headers  = [];

foreach (Census::censusPlaces('en-US') as $place) {
    foreach ($place->allCensusDates() as $census) {
        ++$offered;

        try {
            $headers[] = $header($census::class);
        } catch (HttpBadRequestException) {
            $failures[] = 'header refused the offered class ' . $census::class;
        }

        try {
            $save($census::class);
        } catch (HttpBadRequestException) {
            $failures[] = 'save refused the offered class ' . $census::class;
        } catch (Throwable) {
            // The class passed the check, the note itself needs a database.
        }
    }
}

if ($offered === 0) {
    $failures[] = 'webtrees offers no census class, so nothing was checked';
}

if (count(array_unique($headers)) < 2) {
    $failures[] = 'every census class leads to the same table header';
}

foreach (['header' => $header, 'save' => $save] as $name => $action) {
    foreach ([ArrayObject::class, CensusInterface::class, 'NoSuchClass', ''] as $class) {
        // An empty class means that the form was saved without the assistant.
        if (
            ($name === 'save')
            && ($class === '')
        ) {
            continue;
        }

        try {
            $action($class);
            $failures[] = $name . ' accepted "' . $class . '"';
        } catch (HttpBadRequestException) {
            // This is the expected refusal.
        } catch (Throwable $exception) {
            $failures[] = $name . ' did not refuse "' . $class . '": ' . $exception::class;
        }
    }
}

foreach ($failures as $failure) {
    fwrite(STDERR, $failure . PHP_EOL);
}

exit($failures === [] ? 0 : 1);
