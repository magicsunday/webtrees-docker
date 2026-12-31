# HTTPS and certificates

webtrees is served over HTTPS only. Which way fits depends on where the site is reachable:

| Where | What does the encryption | Line in `COMPOSE_FILE` |
|---|---|---|
| Home network | webtrees, with a certificate that it makes itself | `compose.selfsigned.yaml` |
| Own domain on the internet | webtrees, with a public certificate from Let's Encrypt | `compose.https.yaml` |
| A Traefik that runs already | Traefik | `compose.traefik.yaml` |
| Another proxy of your own | that proxy | `compose.publish.yaml` |

The installer picks the first two by itself, and the third with a line `TRAEFIK_CERTRESOLVER` or `TRAEFIK_NETWORK` in `.env`.

## Home network

nginx of webtrees listens on port `28443` with a certificate for the address in `SELF_SIGNED_HOST`. It is made at the first start and lies in a volume. It lasts 825 days, and a start in the last 30 days before it ends makes a new one. A running nginx keeps the old one, so restart it then, for example with `docker compose restart nginx`. A browser warns at the first visit, because no authority signed the certificate. Confirm the exception, then the browser remembers it.

When the computer gets another address, write it into `SELF_SIGNED_HOST` in `.env`, also into a line `WEBTREES_BASE_URL` if there is one, and run `docker compose up -d --wait`. webtrees makes a new certificate, and the browser asks once more.

## Own domain

Install with `--domain tree.example.org` or answer the first question of the installer with `2`. Before that:

- The DNS entry of the domain points at the server.
- Ports 80 and 443 are free and reachable from outside. Port 80 is used for the check of the authority and only sends visitors to `https`.

nginx of webtrees gets the certificate from Let's Encrypt and renews it, and with that you accept the terms of service of Let's Encrypt. The certificate, its key and the account lie in a volume, not in the folder. Until the first certificate has arrived, which takes a moment after the first start, the browser cannot open a secure connection. When the site does not answer, look at `docker compose logs nginx`.

To try the setup without using up the limits of Let's Encrypt, write `ACME_DIRECTORY=https://acme-staging-v02.api.letsencrypt.org/directory` into `.env`, run `docker compose down` and `docker volume rm <name of the installation>_acme`, then `docker compose up -d --wait`. The volume has to go because nginx asks for no new certificate while it holds one. No browser trusts the certificates of this staging authority. Afterwards remove the line and run the same commands again.

To switch an installation in the home network to a domain, write `DOMAIN=tree.example.org` into `.env`, change `compose.selfsigned.yaml` to `compose.https.yaml` in the line `COMPOSE_FILE`, remove a line `WEBTREES_BASE_URL` with the former address and run `docker compose up -d --wait`.

## Traefik

With a line `DOMAIN` and one of the lines `TRAEFIK_CERTRESOLVER` or `TRAEFIK_NETWORK` in `.env` the installation joins the network of your Traefik and gets a router for that domain on the entry point `websecure`, see [`proxy-traefik.md`](proxy-traefik.md). The certificate is the job of Traefik. With `TRAEFIK_CERTRESOLVER` Traefik gets the certificate and renews it, and backups of webtrees do not need to include it. Without that line Traefik takes a certificate from its files, which you renew and back up yourself.

### Prerequisites

| Requirement | Why |
|---|---|
| Public DNS for the configured hostname pointing at the Traefik host | ACME's HTTP-01 / TLS-ALPN challenge needs the issuer to reach Traefik on :80 / :443. |
| Traefik's `entryPoints.websecure` published on :443 with TLS enabled | The labels of the installation use this entrypoint name. |
| A `certificatesResolvers` entry in Traefik's static config | Its name goes into `TRAEFIK_CERTRESOLVER`. |
| Outbound :443 from the Traefik host to the ACME issuer's directory | Cert registration + challenge responses. |

For a name that no public authority can check, such as `webtrees.lan`, supply the certificate through the file provider of Traefik:

```yaml
tls:
    certificates:
        - certFile: /etc/traefik/certs/webtrees.crt
          keyFile: /etc/traefik/certs/webtrees.key
```

## An own proxy in front

A host-level nginx, Caddy, HAProxy or cloud load balancer terminates TLS and passes the requests on. For that the installation publishes a plain HTTP port, which only the proxy may reach. Write `compose.publish.yaml` in place of the access variant into the line `COMPOSE_FILE`, or prepare the whole line in `.env` before the installation. The port is `28080`, set another one with `APP_PORT`. An installation that exists already has a line `APP_PORT=28443`, so remove it. Remove a line `DOMAIN` as well, which the installer refuses with this access file. Then run `docker compose up -d --wait --remove-orphans`. The second option also removes containers that the files of the installation name no more.

### Install

Write the public address into `.env`, in place of a line `WEBTREES_BASE_URL` that is there already, and run `docker compose up -d --wait`. webtrees then uses it for all links, also for those in mails:

```dotenv
WEBTREES_BASE_URL=https://webtrees.example.org
```

Then configure your host proxy. Example for nginx on the host
terminating TLS:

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

The `X-Forwarded-Proto: https` header tells the in-container nginx to
skip its enforce-https 301 redirect — but only when the source IP
falls inside the trust gate's accepted CIDR set. A host proxy
reaching webtrees via `127.0.0.1:<APP_PORT>` is in the set when the
Docker network of webtrees lies in `172.16.0.0/12`, whichever
`userland-proxy` mode is active: with `userland-proxy=true`
(the dockerd binary default), the userspace `docker-proxy` SNATs
the source to the bridge gateway (e.g. `172.17.0.1`); with
`userland-proxy=false`, iptables DNAT preserves the source as the
host loopback (`127.0.0.1`). Both `172.16.0.0/12` and `127.0.0.0/8`
are in the default trusted set.

The case that does need manual intervention is when the proxy lives
on a custom compose network with a subnet outside `172.16.0.0/12`,
on a Docker Swarm overlay, on a Kubernetes pod network, or reaches
the container via a non-loopback host IP — in those setups add the
proxy's CIDR via `NGINX_TRUSTED_PROXIES`. See
[`customizing.md` → HTTPS trust gate](customizing.md#https-trust-gate)
for the authoritative CIDR list and the security trade-off attached
to `userland-proxy=true` (any sibling container can spoof the header
because the trust gate cannot distinguish a legitimate forward from
a SNATed external request).

Caddy v2 equivalent (auto-provisions Let's Encrypt and renews
internally):

```caddyfile
webtrees.example.org {
    reverse_proxy 127.0.0.1:28080 {
        header_up X-Forwarded-Proto https
    }
}
```

### Renewal

- **Host nginx + certbot**: operator-owned. After certbot's hook
  rewrites `fullchain.pem`, run `nginx -s reload` on the host (not
  inside the container). Webtrees' in-container nginx never sees the
  cert, so no container restart is needed.
- **Caddy**: handles renewal internally; no operator action.

## Smoke verification

A plain HEAD request only proves the outer TLS listener answers — it
does not exercise the trust gate. Follow redirects so the typical
trust-gate failure surfaces as a visible loop instead of a deceptive
`HTTP/2 302`:

```bash
curl -fsSIL -o /dev/null -w '%{http_code}\n' https://webtrees.example.org/
```

Expected: a single `200` or `302` printed, curl exits 0.

Failure: curl exits with `curl: (47) Maximum (50) redirects
followed`. The in-container nginx never accepts the proxy's
`X-Forwarded-Proto: https` as trusted, so every request gets a 301
back to the same `https://` URL, the proxy forwards it on, and the
loop repeats until curl gives up. Fix `NGINX_TRUSTED_PROXIES` or the
proxy's header propagation before investigating the cert chain
itself.

For self-signed setups, add `--cacert /path/to/ca.pem` to validate
against your CA, or `--insecure` to confirm only that the listener
answers.

> Note: `--insecure` and the other TLS-verify-bypass flags
> (`--no-check-certificate`, `verify=False`, `secure-http false`, …)
> are blocked in executable repo files by the `ci-tls-verify-lockstep`
> check (issue #128). The deny-list is scope-restricted to executable
> code — this docs file may reference the flag as part of operator
> debugging without tripping the lockstep.

## Failure modes that are NOT cert problems

A surprising number of "HTTPS is broken" reports trace back to other
layers. Quick triage:

| Symptom | Likely cause | Fix |
|---|---|---|
| `ERR_TOO_MANY_REDIRECTS` | Trust gate refuses your proxy's `X-Forwarded-Proto: https` | Set `NGINX_TRUSTED_PROXIES=<proxy-cidr>` |
| Browser stays on `http://` behind an own proxy | `ENFORCE_HTTPS=FALSE` in `.env` | Set `ENFORCE_HTTPS=TRUE` and run `docker compose up -d --wait` |
| `Bad Gateway` | Webtrees container not healthy yet | `docker compose logs phpfpm`, wait for the entrypoint banner |
| Mixed-content warnings | Reverse proxy not setting `X-Forwarded-Proto` | Add `proxy_set_header X-Forwarded-Proto https;` (nginx) or `header_up X-Forwarded-Proto https` (Caddy) |
| Links or pictures lead to a former address | webtrees has stored that address | Write the present one into `.env` as `WEBTREES_BASE_URL` and run `docker compose up -d --wait` |
