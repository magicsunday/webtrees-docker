# webtrees behind Traefik

This guide puts webtrees behind a Traefik that runs already on the same host and does the encryption.

## What you need first

| Requirement | Why |
|---|---|
| A Docker network that Traefik uses, named `traefik` | webtrees joins it. Another name goes into `TRAEFIK_NETWORK` |
| An entry point `websecure` with TLS, published on port 443 | The router of webtrees uses it |
| A certificate resolver, or a certificate for the domain in the files of Traefik | The name of the resolver goes into `TRAEFIK_CERTRESOLVER` |
| `--providers.docker=true` | Traefik reads the labels of the containers |
| A DNS record of the domain that points to the host | Visitors and the certificate service need it |

With a certificate resolver, Traefik gets the certificate and renews it, and backups of webtrees do not need it. A certificate from the files of Traefik you renew and back up yourself. That is also the way for a name that no public authority can check, such as `webtrees.lan`, through the file provider of Traefik:

```yaml
tls:
    certificates:
        - certFile: /etc/traefik/certs/webtrees.crt
          keyFile: /etc/traefik/certs/webtrees.key
```

## Install

Write the domain and the name of your certificate resolver into the file `.env` of an empty folder and run the installer there. The name stands in the settings of Traefik, for example `letsencrypt` in `--certificatesresolvers.letsencrypt.acme.email=…`:

```bash
mkdir webtrees && cd webtrees
echo 'DOMAIN=tree.example.org' > .env
echo 'TRAEFIK_CERTRESOLVER=letsencrypt' >> .env
curl -fsSL https://raw.githubusercontent.com/magicsunday/webtrees-docker/main/install | bash
```

Without the line `TRAEFIK_CERTRESOLVER` Traefik takes a certificate from its files, or shows its own one, of which browsers warn. Then `.env` needs a line `TRAEFIK_NETWORK=traefik` with the name of the network, because `DOMAIN` alone selects `compose.https.yaml`, where webtrees serves the domain itself (see [Own domain](https-certs.md#own-domain)). The router of webtrees does not take a default resolver that your Traefik sets on the entry point.

If the network of your Traefik has another name, add it before:

```dotenv
TRAEFIK_NETWORK=proxy
```

With `TRAEFIK_CERTRESOLVER` or `TRAEFIK_NETWORK` the installer takes `compose.traefik.yaml`. webtrees opens no port of its own. It answers at the `websecure` entry point of Traefik, so `http` leads to `https` only when your Traefik redirects it.

## An installation that has a port already

Add the domain and the resolver to `.env`:

```dotenv
DOMAIN=tree.example.org
TRAEFIK_CERTRESOLVER=letsencrypt
```

Then change one name in the line `COMPOSE_FILE`, where `compose.selfsigned.yaml` becomes `compose.traefik.yaml`. Leave all other names as they are. They stand for your database and your own folder for pictures.

Remove a line `WEBTREES_BASE_URL` with the former address, because webtrees would go on using it for its links. Then run `./webtrees start`.

## More than one webtrees

The router has the name of the project, which is the name of the folder. Two installations in folders with different names do not get in the way of each other.

## Troubleshooting

### TLS error on the first visit

Traefik asks for the certificate when the router appears, so the first visit can come too early. If the error stays, look for `unable to obtain ACME certificate` in the messages of Traefik:

```bash
docker logs traefik 2>&1 | grep -i -E 'acme|certificate'
```

If there is no such message, compare `TRAEFIK_CERTRESOLVER` in `.env` with the name in the settings of Traefik. Most often the DNS record is missing, or earlier attempts reached the limit of the certificate service.

### 502 or 504 on every request

Traefik and webtrees are in different networks. `docker network ls` shows the names. Write the one of Traefik into `TRAEFIK_NETWORK` and run `./webtrees start`.

### The browser reports too many redirects

webtrees trusts the header `X-Forwarded-Proto` of Traefik from private networks such as `172.16.0.0/12` and `192.168.0.0/16`, from which Docker takes its addresses. If the network of your Traefik has another subnet, write it into `.env` and run `./webtrees start`:

```dotenv
NGINX_TRUSTED_PROXIES=10.42.0.0/16
```

`docker network inspect traefik` shows the subnet. Other programs in the same Docker network can send this header too, see [Too many redirects behind your own proxy](https-certs.md#too-many-redirects-behind-your-own-proxy).
