<?php

/**
 * Answers logins on 127.0.0.1:3307 like a MariaDB server.
 *
 * Usage: php database-stand-in.php login <user> <password> [<certificate>]
 *        php database-stand-in.php method
 *        php database-stand-in.php refuse <error code>
 *        php database-stand-in.php drop
 *
 * `login` checks the user and the password. With a certificate, a file that also
 * holds its key, it accepts only logins over TLS. `method` demands a login method
 * that PHP does not know, `refuse` answers every connection with the error
 * code and `drop` closes every connection without an answer.
 */

declare(strict_types=1);

/**
 * The challenge that a login mixes into the password hash. A real server sends
 * random bytes, a fixed value is enough here.
 */
const SCRAMBLE = 'abcdefghijklmnopqrst';

/**
 * Puts the length and the sequence number in front of a payload.
 *
 * @param int    $sequence The number of the packet within the login
 * @param string $payload  The content of the packet
 *
 * @return string The packet as it goes over the connection
 */
function packet(
    int $sequence,
    string $payload,
): string {
    return substr(pack('V', strlen($payload)), 0, 3) . chr($sequence) . $payload;
}

/**
 * Builds the packet that refuses a connection with an error code.
 *
 * @param int $sequence The number of the packet within the login
 * @param int $code     The error code of the server
 *
 * @return string The packet as it goes over the connection
 */
function errorPacket(
    int $sequence,
    int $code,
): string {
    return packet($sequence, "\xff" . pack('v', $code) . '#HY000stand-in error ' . $code);
}

$server = stream_socket_server('tcp://127.0.0.1:3307');

if ($server === false) {
    exit(1);
}

while (true) {
    $client = stream_socket_accept($server, -1);

    if ($client === false) {
        continue;
    }

    if ($argv[1] === 'refuse') {
        fwrite($client, errorPacket(0, (int) $argv[2]));
    }

    if (($argv[1] === 'refuse') || ($argv[1] === 'drop')) {
        fclose($client);

        continue;
    }

    $certificate = $argv[4] ?? null;

    // Protocol 10 greeting with the capabilities of a 4.1 server, TLS only with
    // a certificate, the character set utf8mb4 and mysql_native_password.
    fwrite(
        $client,
        packet(
            0,
            "\x0a" . "11.8.0-MariaDB\0" . pack('V', 1) . substr(SCRAMBLE, 0, 8) . "\0"
            . "\x08" . (($certificate === null) ? "\xa2" : "\xaa") . "\x2d" . "\x02\x00"
            . "\x08\x00" . chr(21) . str_repeat("\0", 10)
            . substr(SCRAMBLE, 8) . "\0" . "mysql_native_password\0"
        )
    );

    $sequence = 2;

    if ($certificate !== null) {
        // The request for TLS has 36 bytes and the handshake follows at once, so
        // a buffered read would swallow the start of the handshake.
        stream_socket_recvfrom($client, 36);
        stream_context_set_option($client, 'ssl', 'local_cert', $certificate);
        stream_context_set_option($client, 'ssl', 'verify_peer', false);

        if (stream_socket_enable_crypto($client, true, STREAM_CRYPTO_METHOD_TLS_SERVER) !== true) {
            fclose($client);

            continue;
        }

        $sequence = 3;
    }

    $response = (string) fread($client, 4096);

    if ($argv[1] === 'method') {
        fwrite($client, packet(2, "\xfe" . "client_ed25519\0" . SCRAMBLE));
    } else {
        $hash  = sha1($argv[3], true);
        $proof = ($argv[3] === '') ? '' : ($hash ^ sha1(SCRAMBLE . sha1($hash, true), true));
        $login = "\0" . $argv[2] . "\0" . chr(strlen($proof)) . $proof;

        fwrite(
            $client,
            str_contains($response, $login)
                ? packet($sequence, "\x00\x00\x00\x02\x00\x00\x00")
                : errorPacket($sequence, 1045)
        );
    }

    // Hold the connection until the client leaves.
    fread($client, 4096);
    fclose($client);
}
