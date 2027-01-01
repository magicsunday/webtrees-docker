# HTTPS and certificates

Browsers reach webtrees over HTTPS. Only behind your own proxy does webtrees serve the site on a plain HTTP port, and nobody but the proxy must be able to reach that port. Which way fits depends on where the site is reachable:

| Where | What does the encryption | File for the access in the line `COMPOSE_FILE` |
|---|---|---|
| Home network | webtrees, with a certificate that it makes itself | `compose.selfsigned.yaml` |
| Own domain on the internet | webtrees, with a public certificate from Let's Encrypt | `compose.https.yaml` |
| A Traefik that runs already | Traefik | `compose.traefik.yaml` |
| Your own proxy | that proxy | `compose.publish.yaml` |

The installer picks the first two by itself. It picks Traefik when `.env` has `DOMAIN` and also `TRAEFIK_CERTRESOLVER` or `TRAEFIK_NETWORK`. For your own proxy you write the line yourself.

## Home network

The web server of webtrees listens on port `28443` with a certificate for the address in `SELF_SIGNED_HOST`. It is made at the first start and lies in a volume. It lasts 825 days, and a start in the last 30 days before it ends makes a new one. The running web server keeps the old one until `./webtrees start` restarts it. A browser warns at the first visit, because no authority signed the certificate. Confirm the exception, then the browser remembers it.

When the computer gets another address, write it into `SELF_SIGNED_HOST` in `.env`, also into a line `WEBTREES_BASE_URL` if there is one, and run `./webtrees start`. webtrees makes a new certificate, and the browser asks once more.

## Own domain

Install with `--domain tree.example.org` or answer the first question of the installer with `2`. Before that:

- The DNS entry of the domain points at the server.
- Ports 80 and 443 are free and reachable from outside. Port 80 is used for the check of the authority and only sends visitors to `https`.

The web server of webtrees gets the certificate from Let's Encrypt and renews it, and with that you accept the terms of service of Let's Encrypt. The certificate, its key and the account lie in a volume, not in the folder. Until the first certificate has arrived, which takes a moment after the first start, the browser cannot open a secure connection. When the site does not answer, look at `./webtrees logs`.

To try the setup without using up the limits of Let's Encrypt, write `ACME_DIRECTORY=https://acme-staging-v02.api.letsencrypt.org/directory` into `.env`. Then run `docker compose down`, which removes the containers and keeps the data, `docker volume rm <name of the installation>_acme`, which removes the present certificate, and `./webtrees start`. The volume has to go because the web server asks for no new certificate while it holds one. No browser trusts the certificates of this staging authority. Afterwards remove the line and run the same commands again.

To switch an installation in the home network to a domain, write `DOMAIN=tree.example.org` into `.env`, change `compose.selfsigned.yaml` to `compose.https.yaml` in the line `COMPOSE_FILE`, remove a line `WEBTREES_BASE_URL` with the former address and run `./webtrees start`.

## Traefik

A Traefik that runs already can do the encryption and take care of the certificate. See [webtrees behind Traefik](proxy-traefik.md).

## Your own proxy in front

A proxy such as nginx, Caddy, HAProxy or a cloud load balancer does the encryption and passes the requests on. For that the installation publishes a plain HTTP port, which only the proxy may reach. The port is `28080`, set another one with `APP_PORT`.

On an installation that exists already, write `compose.publish.yaml` in place of the file for the access into the line `COMPOSE_FILE`. Such an installation has a line `APP_PORT=28443`, so remove it. Remove a line `DOMAIN` as well, which the installer refuses with this file.

Before the first start, prepare the whole line in `.env`:

```dotenv
COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.publish.yaml:compose.override.yaml
```

With a folder for pictures add `compose.media.yaml` before the last name. With SQLite or your own database server, use `compose.sqlite.yaml` or `compose.external-db.yaml` in place of `compose.mariadb.yaml`.

### Set the address and the proxy

Write the public address into `.env`, in place of a line `WEBTREES_BASE_URL` that is there already, and run `./webtrees start`, which also removes containers that the files of the installation name no more. webtrees then uses the address for all links, also for those in mails. `ENFORCE_HTTPS=TRUE` sends visitors from `http` to `https`.

```dotenv
WEBTREES_BASE_URL=https://webtrees.example.org
ENFORCE_HTTPS=TRUE
```

Then configure your proxy. Example for nginx on the same computer:

```nginx
server {
    listen 443 ssl http2;
    server_name webtrees.example.org;

    ssl_certificate     /etc/letsencrypt/live/webtrees.example.org/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/webtrees.example.org/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:28080;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Real-IP $remote_addr;
    }
}
```

Caddy gets a certificate from Let's Encrypt by itself:

```caddyfile
webtrees.example.org {
    reverse_proxy 127.0.0.1:28080 {
        header_up X-Forwarded-Proto https
    }
}
```

Renewing the certificate is the job of your proxy, and webtrees needs no restart for it.

A proxy on the same computer usually needs nothing else. If your proxy runs on another computer or in another Docker network and the browser reports too many redirects, see the next section.

### Too many redirects behind your own proxy

Your proxy does the encryption and tells webtrees so with the header `X-Forwarded-Proto: https`. webtrees believes this header only from the computer itself and from networks that Docker usually uses (`172.16.0.0/12` and `fc00::/7`). If your proxy sits in another network, the browser reports too many redirects. Write the network of the proxy into `.env` and run `./webtrees start`:

```dotenv
NGINX_TRUSTED_PROXIES=10.42.0.0/16
```

Separate several networks with commas. Never enter a network that contains devices you do not trust. `docker network inspect <name>` shows the addresses of a Docker network. With this line webtrees also sees the address of the visitor and not that of the proxy, which it needs to let the robots of search engines in.

Other programs in the same Docker network can send this header too. Put only programs there that you trust. With Docker Desktop, and with Docker settings that hide the address of the visitor (`userland-proxy`), webtrees cannot tell your proxy apart from other senders.

## Sending visitors from http to https

`ENFORCE_HTTPS=TRUE` in `.env` sends visitors from `http` to `https`, which matters behind a proxy. It is on with `compose.https.yaml` and `compose.traefik.yaml` and off otherwise. Only `TRUE` turns it on, in capital or small letters.

## Failure modes that are not certificate problems

| Symptom | Likely cause | Fix |
|---|---|---|
| `ERR_TOO_MANY_REDIRECTS` | webtrees does not believe the header of your proxy | Set `NGINX_TRUSTED_PROXIES`, see [above](#too-many-redirects-behind-your-own-proxy) |
| Browser stays on `http://` behind your own proxy | `ENFORCE_HTTPS` is not set to `TRUE` | Set `ENFORCE_HTTPS=TRUE` and run `./webtrees start` |
| `Bad Gateway` | webtrees is not ready yet | Wait, and look at `./webtrees logs` |
| Mixed-content warnings | Your proxy does not send `X-Forwarded-Proto` | Add `proxy_set_header X-Forwarded-Proto https;` (nginx) or `header_up X-Forwarded-Proto https` (Caddy) |
| Links or pictures lead to a former address | webtrees has stored that address | Write the present one into `.env` as `WEBTREES_BASE_URL` and run `./webtrees start` |
