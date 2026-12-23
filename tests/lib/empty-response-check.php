<?php

/**
 * Sends responses through the compression of the webtrees release in this image.
 * tests/test-webtrees-patches.sh mounts the code under test over the one in the image.
 */

declare(strict_types=1);

use Fisharebest\Webtrees\Http\Middleware\CompressResponse;
use Fisharebest\Webtrees\Http\Middleware\ContentLength;
use Fisharebest\Webtrees\Services\PhpService;
use Fisharebest\Webtrees\Webtrees;
use Nyholm\Psr7\Factory\Psr17Factory;
use Psr\Http\Message\ResponseInterface;
use Psr\Http\Message\ServerRequestInterface;
use Psr\Http\Server\RequestHandlerInterface;

// The dependencies of the 2.1 line are older than the PHP versions of its images.
error_reporting(E_ALL & ~E_DEPRECATED);

const DIST = '/opt/webtrees-dist/html';

chdir(DIST . '/vendor/fisharebest/webtrees');
require DIST . '/vendor/autoload.php';

// The 2.1 line has no named constructor.
$webtrees = method_exists(Webtrees::class, 'new') ? Webtrees::new() : new Webtrees();
$webtrees->bootstrap();

$factory = new Psr17Factory();

// The 2.1 line has no service for the PHP functions.
$compress = class_exists(PhpService::class)
    ? new CompressResponse(new PhpService(), $factory)
    : new CompressResponse($factory);

$send = static function (ResponseInterface $response, string $encoding) use ($compress, $factory): ResponseInterface {
    $webtreesResponse = new class ($response) implements RequestHandlerInterface {
        public function __construct(private ResponseInterface $response)
        {
        }

        public function handle(ServerRequestInterface $request): ResponseInterface
        {
            return $this->response;
        }
    };

    $compression = new class ($compress, $webtreesResponse) implements RequestHandlerInterface {
        public function __construct(private CompressResponse $compress, private RequestHandlerInterface $next)
        {
        }

        public function handle(ServerRequestInterface $request): ResponseInterface
        {
            return $this->compress->process($request, $this->next);
        }
    };

    $request = $factory
        ->createServerRequest('POST', 'https://example.com/')
        ->withHeader('accept-encoding', $encoding);

    return (new ContentLength())->process($request, $compression);
};

$failures = [];

foreach (['gzip' => 'gzdecode', 'deflate' => 'gzinflate'] as $encoding => $decode) {
    $empty = $send(response(), $encoding);

    if ($empty->getStatusCode() !== 204) {
        $failures[] = $encoding . ': an empty response has the status ' . $empty->getStatusCode();
    }

    if ($empty->hasHeader('content-encoding')) {
        $failures[] = $encoding . ': an empty response is compressed';
    }

    if ($empty->getHeaderLine('content-length') !== '0') {
        $failures[] = $encoding . ': an empty response announces ' . $empty->getHeaderLine('content-length') . ' bytes';
    }

    $filled = $send(response('content'), $encoding);

    if ($filled->getHeaderLine('content-encoding') !== $encoding) {
        $failures[] = $encoding . ': a response with content is not compressed';
    } elseif ($decode((string) $filled->getBody()) !== 'content') {
        $failures[] = $encoding . ': a response with content is damaged';
    }
}

foreach ($failures as $failure) {
    fwrite(STDERR, $failure . PHP_EOL);
}

exit($failures === [] ? 0 : 1);
