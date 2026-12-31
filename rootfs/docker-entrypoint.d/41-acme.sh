#!/bin/sh
# Serves HTTPS with a public certificate when ACME_DOMAIN names the domain of the site.
# The ACME module of nginx gets the certificate and renews it, by default from Let's
# Encrypt, whose terms of service are accepted with that. ACME_DIRECTORY names another
# authority, for example the staging one of Let's Encrypt.
#
# The account key and the certificates stay in /var/lib/nginx-acme, which is a volume, so
# that a new container asks for no new ones. Without ACME_DOMAIN this script adds no
# listener on 443.

set -eu

DIR=/etc/nginx/acme
DOMAIN=${ACME_DOMAIN:-}

[ -n "$DOMAIN" ] || exit 0

case $DOMAIN in
    *[!A-Za-z0-9.-]*)
        echo "DOMAIN takes the name of the site only, like webtrees.example.org." >&2
        exit 1
        ;;
esac

# nginx looks up the address of the authority itself and needs the name server for it.
# It asks for no IPv6 address, because a network of Compose has no IPv6 by default.
resolvers=$(awk '$1 == "nameserver" { printf "%s ", ($2 ~ /:/ ? "[" $2 "]" : $2) }' /etc/resolv.conf)

mkdir -p "$DIR"
cat >"$DIR/http.conf" <<EOF_CONF
resolver ${resolvers}ipv6=off;

acme_issuer public {
    uri ${ACME_DIRECTORY:-https://acme-v02.api.letsencrypt.org/directory};
    ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    state_path /var/lib/nginx-acme;
    accept_terms_of_service;
}
EOF_CONF

cat >"$DIR/server.conf" <<EOF_CONF
listen 443 ssl;
listen [::]:443 ssl;
http2 on;
acme_certificate public $DOMAIN;
ssl_certificate       \$acme_certificate;
ssl_certificate_key   \$acme_certificate_key;
ssl_certificate_cache max=2;
EOF_CONF
