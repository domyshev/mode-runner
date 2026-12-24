# Local HTTPS and URL aliases on macOS

This optional walkthrough serves Cosmic Archive, the first project in
`Examples/config.example.yaml`, at **https://cosmic-archive.test** without a port
or certificate warnings. Vite continues to serve HTTP on port **4010**, and its
mock API stays on **4015**. Caddy runs in Docker through Colima.

Mode Runner's `url_aliases` setting changes displayed links only. It does not
create DNS records, start a reverse proxy, issue certificates, or install trust.
Set up and verify HTTPS before enabling the alias.

## Why `.test`?

`.test` and its subdomains are [reserved for testing by IANA](https://www.iana.org/assignments/special-use-domain-names/).
They cannot conflict with a publicly registered website. Avoid inventing an
unregistered suffix: it may become a real top-level domain later. `.local` has
special multicast DNS behavior and is unsuitable here.

.test supports fully trusted HTTPS with a locally installed CA.

## 1. Install and start Docker through Colima

Requires macOS, Homebrew, Node.js 22.12+, and Yarn Classic. Run these commands in
an ordinary macOS Terminal. Homebrew installs software; the trust and hosts
commands later require an administrator password.

```bash
brew install colima docker docker-compose
colima start --cpu 2 --memory 2 --disk 20 --vm-type vz
docker --context colima info
docker-compose version
```

The standalone `docker-compose` command avoids needing Docker CLI plugin
configuration. This guide explicitly selects the `colima` Docker context.

## 2. Start Cosmic Archive

Clone or open your Mode Runner checkout, then install the demo dependencies:

```bash
cd /path/to/mode-runner/DemoApplications/cosmic-archive
yarn install --frozen-lockfile
```

Start Cosmic Archive's **Mock** mode using the repository's
`Examples/config.example.yaml`, or use two terminals in that demo directory:

```bash
yarn mock
```

```bash
yarn dev:mock
```

Verify http://127.0.0.1:4010 works. The demo already binds Vite to `127.0.0.1`;
this lets Caddy reach it through Colima's `host.docker.internal`. For other
projects that listen only on IPv6 `::1`, explicitly configure their development
server to bind IPv4 loopback too. Do not change their listening address to
`0.0.0.0` just for this setup.

## 3. Configure the local proxy

First check whether another service uses ports 80 or 443:

```bash
lsof -nP -iTCP:80 -iTCP:443 -sTCP:LISTEN
```

If you already run a local Caddy proxy, add the site block below to its existing
Caddyfile and reload that proxy. Reuse its persisted CA and existing trust;
do not launch another container on the same ports or replace existing sites.
The remaining commands assume a new, dedicated proxy.

Create a directory outside the Git checkout:

```bash
mkdir -p ~/.mode-runner/cosmic-https
cd ~/.mode-runner/cosmic-https
```

Save this as `compose.yaml`:

```yaml
name: cosmic-archive-https
services:
  caddy:
    image: caddy:2-alpine
    restart: unless-stopped
    ports:
      - "127.0.0.1:80:80"
      - "127.0.0.1:443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy_data:/data
      - caddy_config:/config
volumes:
  caddy_data:
  caddy_config:
```

Save this as `Caddyfile` in the same directory:

```caddyfile
cosmic-archive.test {
    tls internal
    reverse_proxy host.docker.internal:4010 {
        header_up Host localhost:4010
    }
}
```

The Host override lets Vite accept the upstream request as local traffic.
Caddy also proxies WebSocket connections used for Vite's hot reload. The mock
application fetches `/api` on the same HTTPS origin; Vite forwards those requests
to its mock API on port 4015. No HTTP API URLs need to be exposed to the browser.
Live mode continues to call its public HTTPS APIs directly.

Start and validate the proxy:

```bash
export DOCKER_CONTEXT=colima
docker-compose up -d --wait
docker-compose exec -T caddy caddy validate --config /etc/caddy/Caddyfile
```

The named volumes preserve Caddy's CA and certificates across container restarts
and recreation. Do not remove the data volume unless you intend to replace the
CA and repeat the trust installation. Only ports 80 and 443 are published, bound
to IPv4 loopback; Caddy's admin API is not published.

## 4. Map the domain to your Mac

Inspect `/etc/hosts` first. If `cosmic-archive.test` already has a mapping, resolve
that conflict rather than adding another entry. Otherwise:

```bash
printf '\n127.0.0.1 cosmic-archive.test # Cosmic Archive local HTTPS\n' | sudo tee -a /etc/hosts
sudo dscacheutil -flushcache
sudo killall -HUP mDNSResponder
```

This mapping applies only to your Mac and requires no purchased domain or public
DNS changes.

## 5. Trust Caddy's local CA

A CA inside a container cannot automatically establish trust on the host.
Extract its **public root certificate**, then install it into the macOS System
keychain from an ordinary interactive Terminal:

```bash
cd ~/.mode-runner/cosmic-https
export DOCKER_CONTEXT=colima
docker-compose cp caddy:/data/caddy/pki/authorities/local/root.crt ./root.crt
sudo security add-trusted-cert -d -r trustRoot \
  -k /Library/Keychains/System.keychain ./root.crt
```

Approve the macOS authorization prompts yourself. Background or agent-run
commands can fail with `The authorization was denied since no user interaction
was possible`, even after a separate administrator password prompt succeeds.
In that case run the `sudo security` command directly in Terminal.

Installing this CA means trusting certificates issued by this local Caddy
instance. Keep its private CA key in its Docker volume; never commit or share
it. The exported `root.crt` contains no private key. Another computer or phone
needs its own trust installation to access this CA's sites.

Fully quit Chrome with **Command-Q**, then reopen it after installing trust.
Other browsers may require their own certificate import or trust settings;
verify the browser you actually use.

## 6. Verify HTTPS before adding an alias

```bash
security verify-cert -c ~/.mode-runner/cosmic-https/root.crt
/usr/bin/curl -I https://cosmic-archive.test/
/usr/bin/curl https://cosmic-archive.test/api/records
```

The certificate verification must succeed, and both HTTPS requests should return
200. Open https://cosmic-archive.test in Chrome and check that it loads without a
certificate warning. Edit a demo source file to confirm hot reload still works.
Do not use `curl -k`, browser warning bypasses, or disabled certificate checks.

If you see:

- **502 Bad Gateway:** start Vite on 4010 and check its IPv4 binding. From the
  proxy directory, inspect `DOCKER_CONTEXT=colima docker-compose logs --tail 30`.
- **Domain not found:** check the hosts entry and flush the DNS cache again.
- **Certificate authority invalid:** confirm the exported root belongs to the
  current proxy, install its trust in Terminal, and fully restart the browser.
- **Mock API errors:** start `yarn mock` on 4015 and verify the HTTP demo first.
- **Port already occupied:** extend the existing proxy instead of stopping an
  unrelated service.

## 7. Enable the alias in Mode Runner

In both Cosmic Archive frontend scripts in your configuration, uncomment the
`url_aliases` example or add:

```yaml
url_aliases:
  - from: http://localhost:4010
    to: https://cosmic-archive.test
```

Choose **Reload configuration**. Aliases apply to matching scripts, including
already running configured processes; no restart is necessary just to change an
alias. A matching app URL takes priority over unrelated documentation URLs in
the shortcut above the log. An adopted process can use its configured port
when its captured output is unavailable.

The shortcut shows:

```text
https://cosmic-archive.test/
```

The log shows two separately clickable URLs:

```text
Local: http://127.0.0.1:4010/ (https://cosmic-archive.test/)
```

Mappings match an origin: protocol, hostname, and effective port. `localhost`,
`127.0.0.1`, and `[::1]` are equivalent loopback names for this matching only.
Paths, percent encoding, query parameters, and fragments are preserved. Other
ports and protocols do not match. Both `from` and `to` must be HTTP(S) origins,
with at most a trailing `/` and no credentials, query, or fragment. Duplicate
source origins, including equivalent loopback origins, are rejected. Each
mapping is applied once; aliases are not chained.

Without this setting, links behave as before. Original process output remains
unchanged in the buffer; parentheses are a display annotation only. The setting
does not imply that the destination is reachable or trusted.

## Optional: control the proxy from Mode Runner

Keep the proxy in a separate project tab so switching Cosmic Archive modes does
not stop it. Add this tab to your own configuration:

```yaml
  - id: cosmic-https
    title: Cosmic HTTPS
    buttons:
      - id: proxy
        title: Caddy
        on_deactivate: {sigint: true, sigkill: true, timeout: 10s}
        scripts:
          - id: caddy
            title: HTTPS proxy · :443
            command: docker-compose up --no-recreate
            cwd: ~/.mode-runner/cosmic-https
            environment:
              DOCKER_CONTEXT: colima
```

Colima must be running first (`colima start`). This foreground Compose command
attaches to an existing container or starts it, and lets Stop terminate it.
Alternatively, leave the container detached with `docker-compose up -d`; its
restart policy applies while Colima is running. Optional login startup for
Colima is available with `brew services start colima`.

## Remove this setup

Remove `url_aliases` from the frontend scripts and the optional proxy tab, then
reload Mode Runner. In the proxy directory run:

```bash
DOCKER_CONTEXT=colima docker-compose down
```

This preserves the data volumes and CA. Remove only the Cosmic Archive entry
from `/etc/hosts` using `sudoedit /etc/hosts`, then flush the DNS cache as above.
If no sites still use this CA, find the exact root certificate by its SHA-256
fingerprint in Keychain Access's **System** keychain and remove it along with its
trust. If you reused an existing shared proxy, remove only this site's block
and reload it; keep the shared CA and other sites intact.

## References

- [Caddy in Docker and local trust](https://caddyserver.com/docs/running#docker-compose)
- [Caddy's internal TLS issuer](https://caddyserver.com/docs/caddyfile/directives/tls)
- [Colima configuration and networking](https://colima.run/docs/faq/)
