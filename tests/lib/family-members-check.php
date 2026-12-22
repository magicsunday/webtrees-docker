<?php

/**
 * Counts the queries for the members of a family in the webtrees release in this image.
 * tests/test-webtrees-patches.sh mounts the code under test over the one in the image.
 */

declare(strict_types=1);

use Fisharebest\Webtrees\Contracts\UserInterface;
use Fisharebest\Webtrees\DB;
use Fisharebest\Webtrees\Factories\CacheFactory;
use Fisharebest\Webtrees\Family;
use Fisharebest\Webtrees\I18N;
use Fisharebest\Webtrees\Registry;
use Fisharebest\Webtrees\Services\MigrationService;
use Fisharebest\Webtrees\Services\UserService;
use Fisharebest\Webtrees\Session;
use Fisharebest\Webtrees\Tree;
use Fisharebest\Webtrees\Webtrees;

const DIST = '/opt/webtrees-dist/html';

chdir(DIST . '/vendor/fisharebest/webtrees');
require DIST . '/vendor/autoload.php';

Webtrees::new()->bootstrap();
I18N::init('en-US', true);

DB::connect(DB::SQLITE, '', '', ':memory:', '', '', 'wt_', '', '', '', false);
(new MigrationService())->updateSchema('\Fisharebest\Webtrees\Schema', 'WT_SCHEMA_VERSION', Webtrees::SCHEMA_VERSION);

$newTree = static function (string $name): Tree {
    $id = DB::table('gedcom')->insertGetId(['gedcom_name' => $name]);

    foreach (['H1' => 'M', 'W1' => 'F', 'C1' => 'U', 'C2' => 'U'] as $xref => $sex) {
        DB::table('individuals')->insert([
            'i_id'     => $xref,
            'i_file'   => $id,
            'i_rin'    => $xref,
            'i_sex'    => $sex,
            'i_gedcom' => "0 @$xref@ INDI\n1 SEX $sex",
        ]);
    }

    return new Tree($id, $name, $name, 'media/', '', true, false, null, null);
};

$tree   = $newTree('first');
$other  = $newTree('second');
$gedcom = "0 @F1@ FAM\n1 HUSB @H1@\n1 WIFE @W1@\n1 CHIL @C1@";

$failures = [];

/**
 * Creates the family with an empty request cache that holds only the given members.
 * Returns the XREFs of each query on the individuals.
 *
 * @param array<int, array{string, Tree}> $loaded
 *
 * @return array<int, array<int, string>>
 */
$queries = static function (
    string $gedcom,
    array $loaded,
) use ($tree, &$failures): array {
    Registry::cache(new CacheFactory());

    $individuals = [];

    foreach ($loaded as [$xref, $memberTree]) {
        $individuals[$xref] = Registry::individualFactory()->make($xref, $memberTree);
    }

    DB::connection()->flushQueryLog();
    DB::connection()->enableQueryLog();
    $family = Registry::familyFactory()->make('F1', $tree, $gedcom);
    DB::connection()->disableQueryLog();

    if (!($family instanceof Family)) {
        $failures[] = 'the family was not created';

        return [];
    }

    if (
        ($family->husband()?->xref() !== 'H1')
        || ($family->husband()?->tree() !== $tree)
    ) {
        $failures[] = 'the family has another husband';
    }

    if (
        (($loaded[0] ?? null) === ['H1', $tree])
        && ($family->husband() !== $individuals['H1'])
    ) {
        $failures[] = 'the loaded husband was not used';
    }

    $found = [];

    foreach (DB::connection()->getQueryLog() as $query) {
        if (str_contains($query['query'], 'wt_individuals')) {
            $found[] = array_values(array_filter($query['bindings'], is_string(...)));
        }
    }

    return $found;
};

$expect = static function (
    string $case,
    array $expected,
    array $actual,
) use (&$failures): void {
    if ($actual !== $expected) {
        $failures[] = $case . ': expected ' . json_encode($expected) . ', got ' . json_encode($actual);
    }
};

$expect('no member loaded', [['H1', 'W1', 'C1']], $queries($gedcom, []));
$expect('one member loaded', [['W1', 'C1']], $queries($gedcom, [['H1', $tree]]));
$expect('all members loaded', [], $queries($gedcom, [['H1', $tree], ['W1', $tree], ['C1', $tree]]));
$expect(
    'a member known to be missing',
    [],
    $queries("0 @F1@ FAM\n1 HUSB @H1@\n1 CHIL @X9@", [['H1', $tree], ['X9', $tree]])
);
$expect(
    'the same members loaded for another tree',
    [['H1', 'W1', 'C1']],
    $queries($gedcom, [['H1', $other], ['W1', $other], ['C1', $other]])
);

// Only an editor sees a pending change, here one that adds a child.
$user = (new UserService())->create('editor', 'Editor', 'editor@example.com', 'secret');
$user->setPreference(UserInterface::PREF_IS_ADMINISTRATOR, '1');
Session::put('wt_user', $user->id());
DB::table('change')->insert([
    'gedcom_id'  => $tree->id(),
    'xref'       => 'F1',
    'old_gedcom' => $gedcom,
    'new_gedcom' => $gedcom . "\n1 CHIL @C2@",
    'status'     => 'pending',
    'user_id'    => $user->id(),
]);
$expect(
    'a child in a pending change',
    [['C2']],
    $queries($gedcom, [['H1', $tree], ['W1', $tree], ['C1', $tree]])
);

foreach ($failures as $failure) {
    fwrite(STDERR, $failure . "\n");
}

exit($failures === [] ? 0 : 1);
