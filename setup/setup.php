<?php

/**
 * This file is part of the package magicsunday/webtrees-docker.
 *
 * For the full copyright and license information, please read the
 * LICENSE file that was distributed with this source code.
 */

declare(strict_types=1);

namespace MagicSunday\WebtreesDocker;

use Fisharebest\Webtrees\Contracts\UserInterface;
use Fisharebest\Webtrees\DB;
use Fisharebest\Webtrees\Http\Middleware\UseDatabase;
use Fisharebest\Webtrees\Services\MigrationService;
use Fisharebest\Webtrees\Services\UserService;
use Fisharebest\Webtrees\Site;
use Fisharebest\Webtrees\User;
use Fisharebest\Webtrees\Webtrees;
use Nyholm\Psr7\Response;
use Nyholm\Psr7\ServerRequest;
use PDOException;
use Psr\Http\Message\ResponseInterface;
use Psr\Http\Message\ServerRequestInterface;
use Psr\Http\Server\RequestHandlerInterface;
use RuntimeException;
use Throwable;

use function addcslashes;
use function array_diff_assoc;
use function array_slice;
use function bin2hex;
use function chmod;
use function error_reporting;
use function fclose;
use function file_exists;
use function fopen;
use function fwrite;
use function getenv;
use function in_array;
use function is_string;
use function ltrim;
use function mb_strlen;
use function parse_ini_file;
use function password_verify;
use function preg_match;
use function random_bytes;
use function rename;
use function restore_error_handler;
use function rtrim;
use function set_error_handler;
use function sleep;
use function sprintf;
use function str_contains;
use function strlen;
use function time;
use function touch;
use function umask;
use function unlink;

use const E_ALL;
use const E_DEPRECATED;
use const STDERR;
use const STDOUT;

// Libraries of the 2.1 line report deprecations on newer PHP versions.
error_reporting(E_ALL & ~E_DEPRECATED);

require '/var/www/html/vendor/autoload.php';

/**
 * A problem that the user can solve. The message contains no password.
 *
 * @author  Rico Sonntag <mail@ricosonntag.de>
 * @license https://opensource.org/licenses/MIT
 * @link    https://github.com/magicsunday/webtrees-docker/
 */
final class SetupException extends RuntimeException
{
}

/**
 * Sets webtrees up from the environment. It uses only classes that every supported
 * line of webtrees has, because the 2.1 line has no command line.
 *
 * @author  Rico Sonntag <mail@ricosonntag.de>
 * @license https://opensource.org/licenses/MIT
 * @link    https://github.com/magicsunday/webtrees-docker/
 */
final class Setup
{
    /**
     * The seconds that the database gets to answer, below the time after which the
     * health check of the container fails.
     */
    private const DATABASE_PATIENCE = 30;

    /**
     * The settings that an account needs besides the administrator role. webtrees refuses
     * the sign-in without the first two and drops messages without the contact method.
     */
    private const ACCOUNT_SETTINGS = [
        UserInterface::PREF_IS_EMAIL_VERIFIED   => '1',
        UserInterface::PREF_IS_ACCOUNT_APPROVED => '1',
        UserInterface::PREF_CONTACT_METHOD      => 'messaging2',
        UserInterface::PREF_IS_VISIBLE_ONLINE   => '1',
    ];

    /**
     * Whether an earlier step has opened the database.
     */
    private bool $connected = false;

    /**
     * Runs one step.
     *
     * @param string $step The name of the step
     *
     * @return void
     */
    public function run(string $step): void
    {
        match ($step) {
            'config'      => $this->writeConfiguration(),
            'database'    => $this->updateDatabase(),
            'defaults'    => $this->addDefaultRows(),
            'admin'       => $this->ensureAnyAdministrator(),
            'named-admin' => $this->ensureNamedAdministrator(),
            'mail'        => $this->configureMail(),
            default       => throw new SetupException('Unknown setup step ' . $step),
        };
    }

    /**
     * Writes the variables that are set to the configuration file and keeps all other keys.
     *
     * @return void
     */
    private function writeConfiguration(): void
    {
        $stored = file_exists(Webtrees::CONFIG_FILE) ? $this->readConfiguration() : [];
        $config = $stored + [
            'dbtype'       => 'mysql',
            'dbhost'       => 'db',
            'dbport'       => '3306',
            'dbuser'       => 'webtrees',
            'dbpass'       => '',
            'dbname'       => 'webtrees',
            'tblpfx'       => 'wt_',
            'base_url'     => '',
            'rewrite_urls' => '0',
        ];

        $variables = ['tblpfx' => 'WEBTREES_TABLE_PREFIX'];

        $sqliteName = $this->environment('SQLITE_DBNAME');

        if ($sqliteName !== null) {
            // A path would leave data/, and public/ next to it is served to anyone.
            if (preg_match('/^\w[\w.-]*$/D', $sqliteName) !== 1) {
                throw new SetupException('SQLITE_DBNAME must be a file name of letters, digits, dot, underscore or hyphen, not a path');
            }

            $config['dbtype'] = 'sqlite';
            $config['dbname'] = $sqliteName;

            $databaseFile = Webtrees::DATA_DIR . $sqliteName . '.sqlite';

            // webtrees cannot connect to a database file that does not exist yet. The
            // file holds the family tree and accounts, so only webtrees may read it.
            if (!file_exists($databaseFile) && (!touch($databaseFile) || !chmod($databaseFile, 0600))) {
                throw new SetupException('Cannot create the SQLite database file in data/');
            }
        } elseif ($this->environment('MARIADB_PASSWORD') !== null) {
            if (!in_array($config['dbtype'], ['mysql', 'mariadb'], true)) {
                $config['dbtype'] = 'mysql';
            }

            $variables += [
                'dbhost' => 'MARIADB_HOST',
                'dbport' => 'MARIADB_PORT',
                'dbuser' => 'MARIADB_USER',
                'dbpass' => 'MARIADB_PASSWORD',
                'dbname' => 'MARIADB_DATABASE',
            ];
        } elseif ($stored === []) {
            throw new SetupException('MARIADB_PASSWORD is empty. Set it, or MARIADB_PASSWORD_FILE, or SQLITE_DBNAME for a database in a file.');
        }

        foreach ($variables as $key => $variable) {
            $config[$key] = $this->environment($variable) ?? $config[$key];
        }

        $config['rewrite_urls'] = match ($this->environment('WEBTREES_REWRITE_URLS')) {
            '1', 'true', 'TRUE'   => '1',
            '0', 'false', 'FALSE' => '0',
            default               => $config['rewrite_urls'],
        };

        $baseUrl = $this->environment('WEBTREES_BASE_URL');

        if ($baseUrl !== null) {
            if (preg_match('~^https?://\S+$~D', $baseUrl) !== 1) {
                throw new SetupException('WEBTREES_BASE_URL must start with http:// or https:// and contain no whitespace. Behind Traefik the address comes from DOMAIN.');
            }

            $config['base_url'] = rtrim($baseUrl, '/');
        }

        // webtrees guesses a missing base URL from the address and then finds no page.
        if (
            ($config['rewrite_urls'] === '1')
            && ($config['base_url'] === '')
        ) {
            throw new SetupException('WEBTREES_REWRITE_URLS=1 needs the address of the site in WEBTREES_BASE_URL, for example http://192.168.1.10:28080. WEBTREES_REWRITE_URLS=0 turns it off.');
        }

        if ($config === $stored) {
            return;
        }

        $this->replaceConfiguration($config);
        $this->success('Wrote the configuration of webtrees');
    }

    /**
     * Reads the configuration file as webtrees does.
     *
     * @return array<string, string>
     */
    private function readConfiguration(): array
    {
        // The warning of the parser can quote a part of the file.
        set_error_handler(static fn (): bool => true);

        try {
            $config = parse_ini_file(Webtrees::CONFIG_FILE);
        } finally {
            restore_error_handler();
        }

        if ($config === false) {
            throw new SetupException('Cannot read data/config.ini.php. Check its owner and its syntax.');
        }

        foreach ($config as $key => $value) {
            if (!is_string($value)) {
                throw new SetupException('The key ' . $key . ' in data/config.ini.php holds a list, which webtrees does not know');
            }
        }

        return $config;
    }

    /**
     * Replaces the configuration file by a rename, so a break never leaves a part of it.
     *
     * @param array<string, string> $config The complete configuration
     *
     * @return void
     */
    private function replaceConfiguration(array $config): void
    {
        $content = '; <?php return; ?> DO NOT DELETE THIS LINE' . "\n";

        foreach ($config as $key => $value) {
            $content .= $key . '="' . addcslashes($value, '"\\$') . '"' . "\n";
        }

        $temporaryFile = Webtrees::CONFIG_FILE . '.' . bin2hex(random_bytes(8));
        $previousMask  = umask(0077);
        $stream        = fopen($temporaryFile, 'xb');
        umask($previousMask);

        if ($stream === false) {
            throw new SetupException('Cannot write to data/. Check its owner and the free space.');
        }

        // The volume of a NAS can ignore the umask.
        $written = chmod($temporaryFile, 0600) ? fwrite($stream, $content) : false;

        if (
            !fclose($stream)
            || ($written !== strlen($content))
            || !rename($temporaryFile, Webtrees::CONFIG_FILE)
        ) {
            unlink($temporaryFile);

            throw new SetupException('Cannot write data/config.ini.php. Check its owner and the free space.');
        }
    }

    /**
     * Brings the tables to the version of the code and adds the default rows once.
     *
     * @return void
     */
    private function updateDatabase(): void
    {
        $this->connect();

        try {
            $migrationService = new MigrationService();
            $migrationService->updateSchema('\Fisharebest\Webtrees\Schema', 'WT_SCHEMA_VERSION', Webtrees::SCHEMA_VERSION);

            // The first page of a user copies rows of the default user.
            if (DB::table('user')->where('user_id', '=', -1)->doesntExist()) {
                DB::connection()->transaction(static fn () => $migrationService->seedDatabase());
            }
        } catch (PDOException $exception) {
            $message = 'The update of the tables failed: ' . ($exception->getPrevious() ?? $exception)->getMessage();

            // webtrees stores the version of the tables after all of them exist.
            if (str_contains($message, 'already exists')) {
                $message .= "\nIf the first start of this installation broke off, the tables that it left behind have to go. See the help in the README.";
            }

            throw new SetupException(
                $message,
                0,
                $exception,
            );
        }
    }

    /**
     * Adds the default rows to an installation of an image that left them out.
     *
     * @return void
     */
    private function addDefaultRows(): void
    {
        $this->connect();

        (new MigrationService())->seedDatabase();

        // The default rules give each new tree a rule for SSN, so its absence can mean that the
        // tree was created without them. A rule with an xref covers a single record only.
        $protectedTrees = DB::table('default_resn')
            ->where('tag_type', '=', 'SSN')
            ->whereNull('xref')
            ->select(['gedcom_id']);

        $hasUnprotectedTree = DB::table('gedcom')
            ->where('gedcom_id', '>', 0)
            ->whereNotIn('gedcom_id', $protectedTrees)
            ->exists();

        if ($hasUnprotectedTree) {
            $this->warning('At least one tree has no privacy rule for SSN. A tree from before the default rules can also lack those for SOUR, REPO, SUBM and SUBN, so check the privacy page of each tree.');
        }
    }

    /**
     * Creates the administrator when the database has none. Any existing one is enough, so
     * a renamed, demoted or deleted account never stops the start.
     *
     * @return void
     */
    private function ensureAnyAdministrator(): void
    {
        $this->connect();

        if ((new UserService())->administrators()->isNotEmpty()) {
            return;
        }

        if ($this->environment('WT_ADMIN_USER') === null) {
            throw new SetupException('webtrees has no administrator yet. Set WT_ADMIN_USER and WT_ADMIN_PASSWORD.');
        }

        $this->ensureNamedAdministrator();
    }

    /**
     * Creates the administrator of the environment or completes the account that an
     * interrupted start left behind. An existing administrator stays unchanged.
     *
     * @return void
     */
    private function ensureNamedAdministrator(): void
    {
        $userName = $this->environment('WT_ADMIN_USER');
        $password = $this->environment('WT_ADMIN_PASSWORD');

        if (
            ($userName === null)
            || ($password === null)
        ) {
            throw new SetupException('WT_ADMIN_USER or WT_ADMIN_PASSWORD is empty. The password can also come from WT_ADMIN_PASSWORD_FILE.');
        }

        $realName = $this->environment('WT_ADMIN_REAL_NAME') ?? $userName;
        $email    = $this->environment('WT_ADMIN_EMAIL') ?? 'admin@example.org';

        $this->connect();

        $userService = new UserService();
        $user        = $userService->findByUserName($userName);

        if (
            ($user !== null)
            && ($user->getPreference(UserInterface::PREF_IS_ADMINISTRATOR) === '1')
        ) {
            $this->warning('The administrator of WT_ADMIN_USER already exists, the account stays unchanged');

            return;
        }

        if ($user === null) {
            $limits = [
                'WT_ADMIN_USER'      => [$userName, 32],
                'WT_ADMIN_REAL_NAME' => [$realName, 64],
                'WT_ADMIN_EMAIL'     => [$email, 64],
            ];

            foreach ($limits as $variable => [$value, $limit]) {
                if (mb_strlen($value) > $limit) {
                    throw new SetupException(sprintf('%s is longer than the %d characters that webtrees allows', $variable, $limit));
                }
            }

            if ($userService->findByEmail($email) !== null) {
                throw new SetupException('Another account has the email address of the new administrator. Set WT_ADMIN_EMAIL to an address that no account uses.');
            }
        } elseif (!$this->isAccountOfInterruptedStart($user, $password)) {
            throw new SetupException('The name in WT_ADMIN_USER belongs to an account that is no admin and is in use or has another password than WT_ADMIN_PASSWORD. If a first start broke off and the password was changed since, restore the earlier one. Otherwise choose another WT_ADMIN_USER and a WT_ADMIN_EMAIL that no account uses. Names that differ only in case can count as the same.');
        }

        DB::connection()->transaction(static function () use ($user, $userService, $userName, $realName, $email, $password): void {
            $user ??= $userService->create($userName, $realName, $email, $password);

            foreach (self::ACCOUNT_SETTINGS + [UserInterface::PREF_IS_ADMINISTRATOR => '1'] as $name => $value) {
                $user->setPreference($name, $value);
            }
        });

        $this->success('Created the administrator');
    }

    /**
     * Returns whether the account can come from an interrupted start. It has the password
     * of the environment and no trace of use.
     *
     * @param User   $user     The account
     * @param string $password The password of the environment
     *
     * @return bool
     */
    private function isAccountOfInterruptedStart(
        User $user,
        string $password,
    ): bool {
        $settings = DB::table('user_setting')
            ->where('user_id', '=', $user->id())
            ->whereNotIn('setting_name', [UserInterface::PREF_LANGUAGE, UserInterface::PREF_TIME_ZONE])
            ->pluck('setting_value', 'setting_name')
            ->all();

        $hasTreeRole = DB::table('user_gedcom_setting')
            ->where('user_id', '=', $user->id())
            ->exists();

        $passwordHash = DB::table('user')
            ->where('user_id', '=', $user->id())
            ->value('password');

        // User::checkPassword() would also store a new hash.
        return (array_diff_assoc($settings, self::ACCOUNT_SETTINGS) === [])
            && !$hasTreeRole
            && is_string($passwordHash)
            && password_verify($password, $passwordHash);
    }

    /**
     * Stores the mail server of the environment. Without WT_SMTP_HOST the settings of the
     * control panel stay as they are.
     *
     * @return void
     */
    private function configureMail(): void
    {
        $host = $this->environment('WT_SMTP_HOST');

        if ($host === null) {
            return;
        }

        foreach (['HELO', 'FROM_NAME', 'AUTH_USER', 'AUTH_PASSWORD'] as $name) {
            if (preg_match('/[[:cntrl:]]/', $this->environment('WT_SMTP_' . $name) ?? '') === 1) {
                throw new SetupException('WT_SMTP_' . $name . ' contains control characters');
            }
        }

        if (preg_match('/^[[:graph:]]+$/D', $host) !== 1) {
            throw new SetupException('WT_SMTP_HOST contains whitespace or characters that a host name cannot have');
        }

        $port = ltrim($this->environment('WT_SMTP_PORT') ?? '25', '0');

        if (
            (preg_match('/^\d{1,5}$/D', $port) !== 1)
            || ((int) $port > 65535)
        ) {
            throw new SetupException('WT_SMTP_PORT must be a number between 1 and 65535');
        }

        $encryption = $this->environment('WT_SMTP_SSL') ?? 'none';

        if (!in_array($encryption, ['none', 'tls', 'ssl'], true)) {
            throw new SetupException('WT_SMTP_SSL must be one of: none, tls, ssl');
        }

        $user     = $this->environment('WT_SMTP_AUTH_USER');
        $password = $this->environment('WT_SMTP_AUTH_PASSWORD');

        if (
            ($user !== null)
            && ($password === null)
        ) {
            throw new SetupException('WT_SMTP_AUTH_USER set but WT_SMTP_AUTH_PASSWORD is empty');
        }

        if (!file_exists(Webtrees::CONFIG_FILE)) {
            $this->warning('WT_SMTP_HOST applies at the next start after the setup of webtrees in the browser');

            return;
        }

        $this->connect();

        $settings = [
            'SMTP_ACTIVE'    => 'external',
            'SMTP_HOST'      => $host,
            'SMTP_PORT'      => $port,
            'SMTP_SSL'       => $encryption,
            'SMTP_HELO'      => $this->environment('WT_SMTP_HELO') ?? '',
            'SMTP_FROM_NAME' => $this->environment('WT_SMTP_FROM_NAME') ?? '',
            'SMTP_AUTH'      => $user === null ? '0' : '1',
            'SMTP_AUTH_USER' => $user ?? '',
            'SMTP_AUTH_PASS' => $user === null ? '' : (string) $password,
        ];

        foreach ($settings as $name => $value) {
            Site::setPreference($name, $value);
        }

        $this->success('Stored the mail server of webtrees');
    }

    /**
     * Opens the database of the configuration file and waits for a server that is starting.
     *
     * @return void
     */
    private function connect(): void
    {
        if ($this->connected) {
            return;
        }

        $config  = $this->readConfiguration();
        $request = new ServerRequest('GET', '/');

        foreach ($config as $key => $value) {
            $request = $request->withAttribute($key, $value);
        }

        $handler = new class implements RequestHandlerInterface {
            public function handle(ServerRequestInterface $request): ResponseInterface
            {
                return new Response();
            }
        };

        $deadline = time() + self::DATABASE_PATIENCE;

        while (true) {
            try {
                (new UseDatabase())->process($request, $handler);
                $this->connected = true;

                return;
            } catch (RuntimeException $exception) {
                if (
                    (($config['dbtype'] ?? '') === 'sqlite')
                    || (time() >= $deadline)
                ) {
                    throw new SetupException(
                        'Cannot open the database: ' . $exception->getMessage(),
                        0,
                        $exception,
                    );
                }
            }

            sleep(1);
        }
    }

    /**
     * Returns the value of a variable. An empty one counts as not set.
     *
     * @param string $name The name of the variable
     *
     * @return string|null
     */
    private function environment(string $name): ?string
    {
        $value = getenv($name);

        return ($value === false) || ($value === '') ? null : $value;
    }

    /**
     * Reports a completed step in the form of the entrypoint.
     *
     * @param string $message The message
     *
     * @return void
     */
    private function success(string $message): void
    {
        fwrite(STDOUT, "\033[0;32m ✔\033[0m " . $message . "\n");
    }

    /**
     * Reports something that needs attention but does not stop the start.
     *
     * @param string $message The message
     *
     * @return void
     */
    private function warning(string $message): void
    {
        fwrite(STDERR, "\033[0;33m ⚠\033[0m " . $message . "\n");
    }
}

$step = '';

try {
    (new Webtrees())->bootstrap();

    $setup = new Setup();

    foreach (array_slice($argv, 1) as $step) {
        $setup->run($step);
    }
} catch (SetupException $exception) {
    fwrite(STDERR, "\033[0;31m ✘\033[0m " . $exception->getMessage() . "\n");

    exit(1);
} catch (Throwable $exception) {
    // The message of a failed query can hold a password or its hash.
    fwrite(STDERR, sprintf("\033[0;31m ✘\033[0m The setup step %s failed: %s, code %s\n", $step, $exception::class, $exception->getCode()));

    exit(1);
}
