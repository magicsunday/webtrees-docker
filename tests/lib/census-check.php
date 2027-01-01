<?php

/**
 * Runs the Census Assistant of the webtrees release in this image.
 */

declare(strict_types=1);

use Fisharebest\Webtrees\Census\Census;
use Fisharebest\Webtrees\Census\CensusInterface;
use Fisharebest\Webtrees\Factories\IndividualFactory;
use Fisharebest\Webtrees\Http\Exceptions\HttpBadRequestException;
use Fisharebest\Webtrees\I18N;
use Fisharebest\Webtrees\Individual;
use Fisharebest\Webtrees\Module\CensusAssistantModule;
use Fisharebest\Webtrees\Registry;
use Fisharebest\Webtrees\Tree;
use Fisharebest\Webtrees\Webtrees;
use Illuminate\Support\Collection;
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

// The individual form changes the language, which asks for the modules of the database.
Registry::cache()->array()->remember(
    'all-modules',
    static fn (): Collection => (new Collection(glob('app/Module/Language*.php')))
        ->map(static fn (string $file): string => 'Fisharebest\\Webtrees\\Module\\' . basename($file, '.php'))
        ->filter(static fn (string $class): bool => class_exists($class))
        ->map(static fn (string $class): object => new $class()),
);

// It also reads the tree and the individuals, which need a database.
$tree = (new ReflectionClass(Tree::class))->newInstanceWithoutConstructor();
Registry::individualFactory(new class () extends IndividualFactory {
    /**
     * No individual is stored, so none is found.
     */
    public function make(string $xref, Tree $tree, ?string $gedcom = null): ?Individual
    {
        return null;
    }

    /**
     * A bare instance, as its constructor needs a database.
     */
    public function new(string $xref, string $gedcom, ?string $pending, Tree $tree): Individual
    {
        return (new ReflectionClass(Individual::class))->newInstanceWithoutConstructor();
    }
});

$row = static fn (string $class): string => (string) $module
    ->postCensusIndividualAction($request->withAttribute('tree', $tree)->withParsedBody(['census' => $class]))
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

foreach (Census::censusPlaces('en-US') as $place) {
    foreach ($place->allCensusDates() as $census) {
        ++$offered;

        $columns = $census->columns();

        try {
            preg_match_all('~<th class="wt-census-assistant-field"[^>]*>(.*?)</th>~', $header($census::class), $cells);

            if ($cells[1] !== array_map(static fn ($column): string => $column->abbreviation(), $columns)) {
                $failures[] = 'header shows other columns than those of ' . $census::class;
            }
        } catch (HttpBadRequestException) {
            $failures[] = 'header refused the offered class ' . $census::class;
        }

        try {
            // One field for the individual and one for each column.
            if (substr_count($row($census::class), 'name="ca_individuals[') !== count($columns) + 1) {
                $failures[] = 'the form of the individual has other columns than ' . $census::class;
            }
        } catch (HttpBadRequestException) {
            $failures[] = 'the form of the individual refused the offered class ' . $census::class;
        }

        try {
            $save($census::class);
        } catch (HttpBadRequestException) {
            $failures[] = 'save refused the offered class ' . $census::class;
        } catch (Error $error) {
            // The class passed the check, only then the note needs the tree of the individual.
            if (!str_contains($error->getMessage(), 'GedcomRecord::$tree must not be accessed before initialization')) {
                $failures[] = 'save failed for ' . $census::class . ': ' . $error->getMessage();
            }
        }
    }
}

if ($offered === 0) {
    $failures[] = 'webtrees offers no census class, so nothing was checked';
}

foreach (['header' => $header, 'individual' => $row, 'save' => $save] as $name => $action) {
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
