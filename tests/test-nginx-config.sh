#!/usr/bin/env bash
#
# nginx config tests covering the rootfs/etc/nginx/ source-tree state:
#
#   (a) nginx -t syntax check on conf.d and includes, with a stand-in for the
#       rendered variable template.
#   (b) Regression guard for the X-Forwarded-Proto trust gate (#76):
#       trust-proxy-map.conf carries the expected CIDR set, and
#       default.conf reads $xfp_https rather than the raw header — so a
#       future "cleanup" cannot silently re-open the LAN bypass.
#   (c) The values of ENFORCE_HTTPS that switch the redirect on and off.
#   (d) The certificate and port 443 that SELF_SIGNED_HOST adds.
#   (e) The public certificate that ACME_DOMAIN makes nginx get, from a test
#       authority.
#
# Usage:
#   ./tests/test-nginx-config.sh
#   TEST_NGINX_IMAGE=ghcr.io/magicsunday/webtrees-nginx:1.30-r3 ./tests/test-nginx-config.sh

set -o errexit -o nounset -o pipefail

NGINX_IMAGE="${TEST_NGINX_IMAGE:-ghcr.io/magicsunday/webtrees-nginx:1.30-r3}"
ROOTFS_NGINX="$(cd "$(dirname "$0")/.." && pwd)/rootfs/etc/nginx"

pass=0
fail=0
results=()

# shellcheck source=scripts/lib/images.env
source "$(dirname "$0")/../scripts/lib/images.env"

cleanup_dir=""
acme_name=""
cleanup() {
    if [[ -n "$acme_name" ]]; then
        docker rm -f "$acme_name-src" "$acme_name-ca" "$acme_name-web" >/dev/null 2>&1 || true
        docker network rm "$acme_name" >/dev/null 2>&1 || true
        docker volume rm "$acme_name" >/dev/null 2>&1 || true
    fi
    [[ -n "$cleanup_dir" ]] && rm -rf "$cleanup_dir"
}
trap cleanup EXIT

# Writes a stand-in for the rendered variable template, so nginx -t can resolve
# $enforce_https without the entrypoint of the image.
prepare_test_tree() {
    cleanup_dir=$(mktemp -d)
    cp -R "$ROOTFS_NGINX/conf.d" "$cleanup_dir/"
    cp -R "$ROOTFS_NGINX/includes" "$cleanup_dir/"
    cat > "$cleanup_dir/conf.d/00-variables.conf" <<EOF
map \$host \$enforce_https {
    default "TRUE";
}
EOF
}

test_nginx_config_syntax() {
    local name="nginx -t: rootfs config parses cleanly"
    local output
    set +e
    output=$(docker run --rm \
        --add-host=phpfpm:127.0.0.1 \
        -v "$cleanup_dir/conf.d:/etc/nginx/conf.d:ro" \
        -v "$cleanup_dir/includes:/etc/nginx/includes:ro" \
        --entrypoint nginx \
        "$NGINX_IMAGE" -t 2>&1)
    local rc=$?
    set -e

    # Avoid `echo … | grep -q` under pipefail (AGENTS.md "Recent traps"):
    # grep -q closes stdin early, echo gets SIGPIPE, pipefail fails the
    # whole pipeline. Use a here-string instead.
    if [[ "$rc" == 0 ]] && grep -q "syntax is ok" <<<"$output"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — exit $rc")
        results+=("      output: $output")
        fail=$((fail + 1))
    fi
}

test_trust_proxy_map_invariants() {
    local name="trust-proxy-map.conf: trusted CIDRs map to 1, LAN ranges absent, map keys intact"
    local conf="$ROOTFS_NGINX/includes/trust-proxy-map.conf"

    # Strip full-line comments so the cautionary "do NOT trust" comment
    # block does not register as live config.
    local active
    active=$(grep -vE '^[[:space:]]*#' "$conf")

    # geo block must declare `default 0;` — flipping to 1 would invert
    # the trust default and trust every previously-untrusted source.
    if ! grep -qE '^[[:space:]]+default[[:space:]]+0;' <<<"$active"; then
        results+=("FAIL  $name — geo block missing 'default 0;' fallback")
        fail=$((fail + 1))
        return
    fi

    # Trusted CIDRs: each must appear as `<cidr> 1;` on its own line.
    # The pattern subsumes the membership check (present AND maps to 1).
    local trusted=("127.0.0.0/8" "::1/128" "172.16.0.0/12" "fc00::/7")
    local missing=()
    for cidr in "${trusted[@]}"; do
        local escaped="${cidr//./\\.}"
        grep -qE "^[[:space:]]+${escaped}[[:space:]]+1;" <<<"$active" \
            || missing+=("$cidr")
    done

    # Forbidden CIDRs: common LAN ranges must NOT be in default trust —
    # adding them re-opens the LAN-attacker spoof path the include
    # exists to close.
    local lan=("10.0.0.0/8" "192.168.0.0/16")
    local forbidden=()
    for cidr in "${lan[@]}"; do
        grep -qF "$cidr" <<<"$active" && forbidden+=("$cidr") || true
    done

    # Map header signatures — single source of truth for both the
    # existence-greps and the awk block extractors below. A future
    # rename only needs to change these two lines.
    # shellcheck disable=SC2016  # nginx variables are literal strings in the config
    local xfp_https_map_header='map "$trusted_proxy:$xfp_scheme" $xfp_https'
    # shellcheck disable=SC2016  # nginx variables are literal strings in the config
    local xfp_scheme_map_header='map $http_x_forwarded_proto $xfp_scheme'

    # $xfp_https composite map must key on (trust × normalised scheme).
    # A bare-header key here would silently re-open the bypass.
    local map_key_ok=1
    grep -qF "$xfp_https_map_header" "$conf" || map_key_ok=0

    # The scheme-normalise map must exist so case variants and comma-lists
    # (RFC 7239 §5.4) collapse to a fixed token before the trust composite.
    local scheme_map_ok=1
    grep -qF "$xfp_scheme_map_header" "$conf" || scheme_map_ok=0

    # Both maps' `default` branch MUST resolve to empty-string. A typo
    # flipping $xfp_https default to `on` (or to `"on"`, or to any
    # truthy value, quoted or bare) would treat every untrusted source
    # as legitimate and reopen the bypass. The same hardening applies
    # to $xfp_scheme as defence in depth. Scope each assertion to the
    # specific map block (awk extracts the body) so a stray `default ""`
    # in some unrelated future map cannot "cover for" a flipped default
    # in the gate-critical maps.
    extract_map_block() {
        local header="$1"
        # Use index() so the header is a literal-string match — no regex
        # escaping needed for `$`, `"`, or `{`. The block opens on the
        # line containing both `$header` and `{`, and closes on the next
        # line that starts with `}`.
        awk -v hdr="$header" '
            index($0, hdr) && /\{/ { in_block=1 }
            in_block
            in_block && /^\}/ { exit }
        ' "$conf"
    }

    check_map_default_closed() {
        local block="$1"
        # Empty block → header pattern did not match. Caller surfaces.
        [[ -n "$block" ]] || return 1
        # Structural invariant rather than truthy-keyword allowlist:
        # the block must carry EXACTLY ONE `default` branch, and that
        # branch must resolve to empty-string. Any other shape — two
        # `default` lines (nginx applies the last one), a truthy literal,
        # a $var-driven value — fails the gate. This is exhaustive and
        # future-proof: it does not depend on tracking nginx's evolving
        # truthy-token vocabulary.
        local default_lines
        mapfile -t default_lines < <(
            grep -E '^[[:space:]]+default[[:space:]]' <<<"$block"
        )
        [[ ${#default_lines[@]} -eq 1 ]] || return 1
        # Allow optional whitespace + optional trailing comment after
        # the `;` — `default "";` and `default "" ; # note` are both
        # legal nginx; rejecting either would be a stylistic
        # false-positive, not a security one.
        [[ "${default_lines[0]}" =~ ^[[:space:]]+default[[:space:]]+\"\"[[:space:]]*\;[[:space:]]*(#.*)?$ ]] \
            || return 1
        return 0
    }

    local xfp_block scheme_block
    xfp_block=$(extract_map_block "$xfp_https_map_header")
    scheme_block=$(extract_map_block "$xfp_scheme_map_header")

    local xfp_default_closed=1 scheme_default_closed=1
    check_map_default_closed "$xfp_block"    || xfp_default_closed=0
    check_map_default_closed "$scheme_block" || scheme_default_closed=0

    if [[ ${#missing[@]} -eq 0 ]] \
        && [[ ${#forbidden[@]} -eq 0 ]] \
        && [[ "$map_key_ok" == 1 ]] \
        && [[ "$scheme_map_ok" == 1 ]] \
        && [[ "$xfp_default_closed" == 1 ]] \
        && [[ "$scheme_default_closed" == 1 ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name")
        [[ ${#missing[@]}          -gt 0 ]] && results+=("      CIDRs not mapped to 1: ${missing[*]}")
        [[ ${#forbidden[@]}        -gt 0 ]] && results+=("      LAN CIDRs in default trust: ${forbidden[*]}")
        [[ "$map_key_ok"           == 0 ]] && results+=("      \$xfp_https map key not '\$trusted_proxy:\$xfp_scheme'")
        [[ "$scheme_map_ok"        == 0 ]] && results+=("      \$xfp_scheme normalisation map missing")
        [[ "$xfp_default_closed"   == 0 ]] && results+=("      \$xfp_https default branch is not 'default \"\";' (typo would reopen bypass)")
        [[ "$scheme_default_closed" == 0 ]] && results+=("      \$xfp_scheme default branch is not 'default \"\";'")
        fail=$((fail + 1))
    fi
}

test_default_conf_reads_xfp_https_not_raw_header() {
    local name="default.conf reads \$xfp_https; no raw \$http_x_forwarded_proto consumer"
    local conf="$ROOTFS_NGINX/conf.d/default.conf"

    # Inside the $isHttps `if` block we want $xfp_https, NOT the raw header.
    # shellcheck disable=SC2016  # nginx variable is a literal grep target
    if ! grep -qE 'if \(\$xfp_https = on\)' "$conf"; then
        results+=("FAIL  $name — \$xfp_https reference not found")
        fail=$((fail + 1))
        return
    fi

    # Catch-all assertion: $http_x_forwarded_proto must not appear in
    # default.conf at all. The only legitimate consumer is the geo+map
    # in trust-proxy-map.conf. This catches not just the
    # `if ($http_x_forwarded_proto = https)` form but also quoted
    # variants, regex-tilde shapes, and `set $isHttps $http_x_forwarded_proto;`
    # — every shape that reintroduces a non-gated reader of the header.
    # shellcheck disable=SC2016  # nginx variable is a literal grep target
    if grep -qF '$http_x_forwarded_proto' <<<"$(grep -vE '^[[:space:]]*#' "$conf")"; then
        results+=("FAIL  $name — raw \$http_x_forwarded_proto consumer still in default.conf")
        fail=$((fail + 1))
        return
    fi

    results+=("PASS  $name")
    pass=$((pass + 1))
}

test_default_conf_includes_trust_proxy_map() {
    local name="default.conf includes trust-proxy-map.conf"
    local conf="$ROOTFS_NGINX/conf.d/default.conf"

    if grep -qE 'include includes/trust-proxy-map\.conf;' "$conf"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — include directive missing")
        fail=$((fail + 1))
    fi
}

# The template runs through the start script of the image, so the test sees what
# a value in .env does.
test_enforce_https_values() {
    local value expected status container name
    for value in TRUE true FALSE false no ""; do
        expected=404
        [[ "${value^^}" != TRUE ]] || expected=301
        name="ENFORCE_HTTPS='$value' answers a plain request with $expected"
        container=$(docker run -d --network none \
            --add-host=phpfpm:127.0.0.1 \
            -e ENFORCE_HTTPS="$value" \
            -v "$ROOTFS_NGINX/templates:/etc/nginx/templates:ro" \
            "$NGINX_IMAGE")
        status=
        for _ in {1..20}; do
            status=$(docker exec "$container" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/ || true)
            [[ "$status" == 000 || -z "$status" ]] || break
            sleep 0.5
        done
        docker rm -f "$container" >/dev/null
        if [[ "$status" == "$expected" ]]; then
            results+=("PASS  $name")
            pass=$((pass + 1))
        else
            results+=("FAIL  $name, got $status")
            fail=$((fail + 1))
        fi
    done
}

# Behind a trusted proxy the log and webtrees get the address of the visitor, and
# the decision on X-Forwarded-Proto still looks at the address of the proxy.
test_visitor_address() {
    local trusted container status log name
    for trusted in 192.168.0.0/16 ""; do
        container=$(docker run -d --network none \
            --add-host=phpfpm:127.0.0.1 \
            -e ENFORCE_HTTPS=TRUE \
            -e NGINX_TRUSTED_PROXIES="$trusted" \
            -v "$ROOTFS_NGINX/templates:/etc/nginx/templates:ro" \
            "$NGINX_IMAGE")
        for _ in {1..20}; do
            ! docker exec "$container" curl -s -o /dev/null http://127.0.0.1/ || break
            sleep 0.5
        done
        status=$(docker exec "$container" curl -s -o /dev/null -w '%{http_code}' \
            -H 'X-Forwarded-For: 203.0.113.7' -H 'X-Forwarded-Proto: https' http://127.0.0.1/ || true)
        log=$(docker logs "$container" 2>/dev/null)
        docker rm -f "$container" >/dev/null
        expect "trusted='$trusted': X-Forwarded-Proto of the proxy counts" 404 "$status"
        name="trusted='$trusted': the log names the visitor only behind a named proxy"
        if [[ -n "$trusted" && "$log" == *"203.0.113.7 - "* ]] || [[ -z "$trusted" && "$log" != *"203.0.113.7 - "* ]]; then
            results+=("PASS  $name")
            pass=$((pass + 1))
        else
            results+=("FAIL  $name")
            fail=$((fail + 1))
        fi
    done
}

# Runs a container of the image with a certificate volume and waits for nginx.
start_tls() {
    local volume=$1 host=$2 container
    container=$(docker run -d --network none \
        --add-host=phpfpm:127.0.0.1 \
        -e SELF_SIGNED_HOST="$host" \
        -v "$volume:/etc/nginx/tls" \
        -v "$ROOTFS_NGINX/templates:/etc/nginx/templates:ro" \
        "$NGINX_IMAGE")
    for _ in {1..40}; do
        ! docker exec "$container" curl -s -o /dev/null http://127.0.0.1/ || break
        sleep 0.5
    done
    printf '%s' "$container"
}

expect() {
    local name=$1 expected=$2 got=$3
    if [[ "$got" == *"$expected"* ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name, got ${got:-nothing}")
        fail=$((fail + 1))
    fi
}

# What a client of the container sees, and the certificate it gets.
ask_tls() {
    docker exec "$1" curl -s --cacert /etc/nginx/tls/cert.pem -o /dev/null -w '%{http_code}' https://127.0.0.1/ || true
}
certificate() {
    docker exec "$1" openssl x509 -in /etc/nginx/tls/cert.pem -noout "${@:2}" 2>&1 || true
}

# listener <volume> prints whether nginx is told to listen on 443.
listener() {
    docker run --rm --network none -v "$1:/etc/nginx/tls" --entrypoint sh "$NGINX_IMAGE" \
        -c 'test -e /etc/nginx/tls/listen.conf && echo kept || echo gone' 2>&1
}

test_self_signed() {
    local volume container first
    volume=$(docker volume create)
    container=$(start_tls "$volume" 192.168.1.50)
    expect "TLS: https answers" 404 "$(ask_tls "$container")"
    expect "TLS: the certificate names the address" "IP Address:192.168.1.50" \
        "$(certificate "$container" -ext subjectAltName)"
    expect "TLS: the certificate is for a server" "TLS Web Server Authentication" \
        "$(certificate "$container" -ext extendedKeyUsage)"
    expect "TLS: the certificate is no authority" "CA:FALSE" \
        "$(certificate "$container" -ext basicConstraints)"
    expect "TLS: only root reads the key" 600 \
        "$(docker exec "$container" stat -c %a /etc/nginx/tls/key.pem 2>&1 || true)"
    expect "TLS: a plain request is sent to https" "301 https://127.0.0.1:443/a?b=1" \
        "$(docker exec "$container" curl -s -o /dev/null -w '%{http_code} %{redirect_url}' 'http://127.0.0.1:443/a?b=1' || true)"
    first=$(certificate "$container" -fingerprint)
    docker rm -f "$container" >/dev/null

    container=$(start_tls "$volume" 192.168.1.50)
    expect "TLS: a new container keeps the certificate" "$first" "$(certificate "$container" -fingerprint)"
    docker rm -f "$container" >/dev/null

    container=$(start_tls "$volume" nas.lan)
    expect "TLS: another host gets its certificate" "DNS:nas.lan" "$(certificate "$container" -ext subjectAltName)"
    docker rm -f "$container" >/dev/null

    # A certificate that ends within 30 days, under the same names.
    docker run --rm --network none -v "$volume:/etc/nginx/tls" --entrypoint openssl "$NGINX_IMAGE" \
        req -x509 -newkey rsa:2048 -nodes -days 10 -subj /CN=webtrees \
        -keyout /etc/nginx/tls/key.pem -out /etc/nginx/tls/cert.pem >/dev/null 2>&1
    container=$(start_tls "$volume" nas.lan)
    expect "TLS: a certificate that ends soon is replaced" "DNS:nas.lan" "$(certificate "$container" -ext subjectAltName)"
    docker rm -f "$container" >/dev/null

    container=$(start_tls "$volume" fd00::5)
    expect "TLS: an IPv6 address gets its certificate" "IP Address:FD00:0:0:0:0:0:0:5" \
        "$(certificate "$container" -ext subjectAltName)"
    docker rm -f "$container" >/dev/null

    expect "TLS: a listener is there before a failed replacement" kept "$(listener "$volume")"
    # An address that openssl refuses makes the replacement fail.
    docker run --rm --network none -v "$volume:/etc/nginx/tls" -e SELF_SIGNED_HOST=999.1 \
        --entrypoint /docker-entrypoint.d/40-self-signed.sh "$NGINX_IMAGE" >/dev/null 2>&1 || true
    expect "TLS: a failed replacement leaves no listener" gone "$(listener "$volume")"

    local ported ported_status=0
    ported=$(docker run --rm --network none --add-host=phpfpm:127.0.0.1 -e SELF_SIGNED_HOST=nas.lan:443 \
        -v "$ROOTFS_NGINX/templates:/etc/nginx/templates:ro" "$NGINX_IMAGE" nginx -t 2>&1) || ported_status=$?
    expect "TLS: a port in the value is named" "without a port" "$ported"
    expect "TLS: and the setting for the port" "APP_PORT" "$ported"
    expect "TLS: and it stops the start as well" "status 1" "status $ported_status"

    local refusal status=0
    refusal=$(docker run --rm --network none --add-host=phpfpm:127.0.0.1 -e 'SELF_SIGNED_HOST=a;b' \
        -v "$ROOTFS_NGINX/templates:/etc/nginx/templates:ro" "$NGINX_IMAGE" nginx -t 2>&1) || status=$?
    expect "TLS: a host that is no name is named" "SELF_SIGNED_HOST takes" "$refusal"
    expect "TLS: and it stops the start" "status 1" "status $status"

    # A listener of an earlier start, which the empty value has to take away.
    docker rm -f "$(start_tls "$volume" nas.lan)" >/dev/null
    expect "TLS: a listener is there before the empty value" kept "$(listener "$volume")"
    container=$(start_tls "$volume" "")
    expect "TLS: without a host nothing listens on 443" 000 "$(ask_tls "$container")"
    expect "ACME: without a domain no authority is configured" "none" \
        "$(docker exec "$container" sh -c 'ls /etc/nginx/acme/*.conf 2>/dev/null || echo none')"
    docker rm -f "$container" >/dev/null
    docker volume rm "$volume" >/dev/null
}

# Runs a container of the image that gets the certificate of tree.acme.test.
start_acme() {
    docker run -d --name "$acme_name-web" --network "$acme_name" --network-alias tree.acme.test \
        --add-host=phpfpm:127.0.0.1 \
        -e ENFORCE_HTTPS=TRUE \
        -e ACME_DOMAIN=tree.acme.test \
        -e ACME_DIRECTORY=https://pebble:14000/dir \
        -v "$cleanup_dir/ca.pem:/etc/ssl/certs/ca-certificates.crt:ro" \
        -v "$acme_name:/var/lib/nginx-acme" \
        -v "$ROOTFS_NGINX/templates:/etc/nginx/templates:ro" \
        "$NGINX_IMAGE" >/dev/null
    for _ in {1..40}; do
        ! docker exec "$acme_name-web" curl -s -o /dev/null http://127.0.0.1/ || break
        sleep 0.5
    done
}

# The status of a request for the domain that accepts the given root only.
ask_acme() {
    docker exec "$acme_name-web" curl -s --cacert "$1" -o /dev/null -w '%{http_code}' \
        https://tree.acme.test/ 2>/dev/null || true
}

test_acme() {
    local ca source status output
    acme_name=wt-acme-test-$$
    docker network create --internal "$acme_name" >/dev/null

    # The test authority signs its own address with a root that nginx has to trust.
    source=$(docker create --name "$acme_name-src" "$CI_IMAGE_PEBBLE")
    docker cp "$source:/test/certs/pebble.minica.pem" "$cleanup_dir/ca.pem"
    docker rm "$source" >/dev/null
    cat >"$cleanup_dir/pebble.json" <<'EOF_PEBBLE'
{
    "pebble": {
        "listenAddress": "0.0.0.0:14000",
        "managementListenAddress": "0.0.0.0:15000",
        "certificate": "test/certs/localhost/cert.pem",
        "privateKey": "test/certs/localhost/key.pem",
        "httpPort": 80,
        "tlsPort": 443
    }
}
EOF_PEBBLE
    chmod 644 "$cleanup_dir/ca.pem" "$cleanup_dir/pebble.json"
    ca="$acme_name-ca"
    docker run -d --name "$ca" --network "$acme_name" --network-alias pebble \
        -e PEBBLE_VA_NOSLEEP=1 -v "$cleanup_dir/pebble.json:/test/config/pebble-config.json:ro" \
        "$CI_IMAGE_PEBBLE" >/dev/null

    start_acme
    # The root that signs the certificates, new with every start of the authority.
    for _ in {1..40}; do
        ! docker exec "$acme_name-web" curl -sf --cacert /etc/ssl/certs/ca-certificates.crt \
            -o /tmp/root.pem https://pebble:15000/roots/0 || break
        sleep 0.5
    done
    status=
    for _ in {1..120}; do
        status=$(ask_acme /tmp/root.pem)
        [[ "$status" == 000 || -z "$status" ]] || break
        sleep 0.5
    done
    expect "ACME: https answers with a certificate for the domain" 404 "$status"
    expect "ACME: a plain request is sent to https" "301 https://tree.acme.test/a?b=1" \
        "$(docker exec "$acme_name-web" curl -s -o /dev/null -w '%{http_code} %{redirect_url}' 'http://tree.acme.test/a?b=1' || true)"
    expect "ACME: the connection offers HTTP/2" 2 \
        "$(docker exec "$acme_name-web" curl -s --cacert /tmp/root.pem -o /dev/null -w '%{http_version}' https://tree.acme.test/ || true)"
    expect "ACME: only the owner reads the keys" "600 600" \
        "$(docker exec "$acme_name-web" sh -c 'stat -c %a /var/lib/nginx-acme/*.key' | tr '\n' ' ' || true)"

    # A new container without the authority serves what the volume holds.
    # Without a root the next check fails and the results are still printed.
    docker cp "$acme_name-web:/tmp/root.pem" "$cleanup_dir/root.pem" || : >"$cleanup_dir/root.pem"
    docker rm -f "$acme_name-web" "$ca" >/dev/null
    start_acme
    docker cp "$cleanup_dir/root.pem" "$acme_name-web:/tmp/root.pem"
    expect "ACME: a new container keeps the certificate" 404 "$(ask_acme /tmp/root.pem)"
    docker rm -f "$acme_name-web" >/dev/null

    status=0
    output=$(docker run --rm --network none --add-host=phpfpm:127.0.0.1 -e 'ACME_DOMAIN=a;b' \
        -v "$ROOTFS_NGINX/templates:/etc/nginx/templates:ro" "$NGINX_IMAGE" nginx -t 2>&1) || status=$?
    expect "ACME: a domain that is no name is named" "DOMAIN takes" "$output"
    expect "ACME: and it stops the start" "status 1" "status $status"

    # compose.https.yaml passes ACME_DIRECTORY empty unless .env names one.
    output=$(docker run --rm --network none --add-host=phpfpm:127.0.0.1 \
        -e ACME_DOMAIN=my-tree.example.org -e ACME_DIRECTORY= \
        -v "$ROOTFS_NGINX/templates:/etc/nginx/templates:ro" "$NGINX_IMAGE" nginx -T 2>&1 || true)
    expect "ACME: a domain with a hyphen is configured for a certificate" \
        "acme_certificate public my-tree.example.org;" "$output"
    expect "ACME: without a directory the configuration names Let's Encrypt" \
        "uri https://acme-v02.api.letsencrypt.org/directory;" "$output"

    docker network rm "$acme_name" >/dev/null
    docker volume rm "$acme_name" >/dev/null
    acme_name=""
}

main() {
    if ! docker image inspect "$NGINX_IMAGE" >/dev/null 2>&1; then
        printf "Image %s not found locally — build it first (make build).\n" "$NGINX_IMAGE" >&2
        exit 2
    fi

    printf "Running nginx config tests against %s\n\n" "$NGINX_IMAGE"

    prepare_test_tree

    test_nginx_config_syntax
    test_default_conf_includes_trust_proxy_map
    test_default_conf_reads_xfp_https_not_raw_header
    test_trust_proxy_map_invariants
    test_enforce_https_values
    test_visitor_address
    test_self_signed
    test_acme

    for line in "${results[@]}"; do
        printf "%s\n" "$line"
    done

    printf "\n%d passed, %d failed\n" "$pass" "$fail"

    [[ "$fail" -eq 0 ]] || exit 1
}

main "$@"
