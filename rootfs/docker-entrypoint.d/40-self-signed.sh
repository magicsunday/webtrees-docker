#!/bin/sh
# Serves HTTPS with a certificate of its own when SELF_SIGNED_HOST names the address of
# the site, for a home network where no public certificate exists.
#
# Key and certificate stay in /etc/nginx/tls, which is a volume, so that a browser keeps
# its exception. Without the variable this script adds no listener on 443.

set -eu

DIR=/etc/nginx/tls
CONF=$DIR/listen.conf
HOST=${SELF_SIGNED_HOST:-}

mkdir -p "$DIR"
if [ -z "$HOST" ]; then
    rm -f "$CONF"
    exit 0
fi

case $HOST in
    *[!A-Za-z0-9.:-]*)
        echo "SELF_SIGNED_HOST takes the name or the address of this computer only." >&2
        exit 1
        ;;
    *:*:*) kind=IP ;;
    *:*)
        echo "SELF_SIGNED_HOST takes the name or the address without a port. Set the port with APP_PORT." >&2
        exit 1
        ;;
    *[!0-9.]*) kind=DNS ;;
    *) kind=IP ;;
esac
names="$kind:$HOST,DNS:localhost,IP:127.0.0.1"

# A new certificate only when none fits, or the present one ends within 30 days.
if [ "$names" != "$(cat "$DIR/names" 2>/dev/null)" ] \
    || ! openssl x509 -in "$DIR/cert.pem" -noout -checkend 2592000 >/dev/null 2>&1; then
    rm -f "$DIR/names" "$CONF"
    # Apple accepts no server certificate with a longer life, and Firefox none that
    # could sign others.
    (
        umask 077
        openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj /CN=webtrees \
            -addext "subjectAltName=$names" \
            -addext extendedKeyUsage=serverAuth \
            -addext basicConstraints=critical,CA:FALSE \
            -keyout "$DIR/key.pem" -out "$DIR/cert.pem" 2>/dev/null
    )
    printf '%s\n' "$names" >"$DIR/names"
    echo "Made a certificate for $HOST"
fi

# Status 497 is a plain request on this port.
cat >"$CONF" <<'EOF_CONF'
listen 443 ssl;
listen [::]:443 ssl;
ssl_certificate     /etc/nginx/tls/cert.pem;
ssl_certificate_key /etc/nginx/tls/key.pem;
error_page 497 =301 https://$http_host$request_uri;
EOF_CONF
