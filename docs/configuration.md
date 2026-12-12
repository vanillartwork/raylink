# Configuration reference

All configuration is passed as environment variables. Defaults live in
`src/defaults/exit.env` and `src/defaults/legacy.env` and use
`${VAR:=default}` assignment, so any value you export takes priority and is
preserved across re-runs.

```bash
curl -fsSL .../install.sh | sudo env KEY=value KEY2=value2 bash -s -- exit
# or, once installed:
sudo env KEY=value raylink exit
```

## Node basics

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `443` | Xray VLESS Reality listen port |
| `NODE_NAME` | `Exit-Reality` | Node display name in clients |
| `INSTALL_DIR` | `/opt/cloud-xray-exit` | Generated-files directory |
| `LISTEN_ADDRESS` | `0.0.0.0` | Xray inbound bind address |
| `ENABLE_TFO` | `true` | TCP Fast Open in Xray + client config; set `false` to disable |

## Xray service identity

| Variable | Default |
|---|---|
| `XRAY_BIN` | `/usr/local/bin/xray` |
| `XRAY_CONFIG_DIR` | `/usr/local/etc/xray` |
| `XRAY_CONFIG` | `${XRAY_CONFIG_DIR}/config.json` |
| `XRAY_SERVICE` | `xray.service` |
| `XRAY_SERVICE_USER` / `XRAY_SERVICE_GROUP` | `xray` / `xray` |

## Reality target, credentials, self-test

| Variable | Default | Purpose |
|---|---|---|
| `REALITY_DEST` | _(auto)_ `www.cloudflare.com:443` | Reality target `host:port` |
| `REALITY_SERVER_NAME` | _(derived from dest)_ | SNI / serverName |
| `CLIENT_FINGERPRINT` | _(random from pool)_ | uTLS fingerprint |
| `CLIENT_FINGERPRINT_POOL` | `chrome` | Pool to pick from when unset |
| `FLOW` | `xtls-rprx-vision` | VLESS flow |
| `RESET_REALITY_CREDENTIALS` | `false` | Regenerate the REALITY keys / short ID (changes every user's link; UUIDs are kept) |
| `UUID` / `PRIVATE_KEY` / `PUBLIC_KEY` / `SHORT_ID` | _(generated)_ | Supply to pin values (`UUID` sets the primary user's, see [users](users.md)) |
| `CHECK_REALITY_TARGET` | `true` | TLS 1.3 probe of the target |
| `REALITY_CHECK_STRICT` | `false` | Abort if the probe fails |
| `REALITY_SELF_TEST` | `true` | End-to-end local Reality test |
| `REALITY_SELF_TEST_URL` | `http://example.com` | Self-test fetch URL |
| `REALITY_SELF_TEST_TIMEOUT` | `10` | Self-test timeout (s) |
| `REALITY_SELF_TEST_SOCKS_PORT` | `10808` | Preferred local SOCKS port |
| `REALITY_AUTO_FALLBACK` | `true` | Try candidates on self-test failure |
| `REALITY_TARGET_CANDIDATES` | _(5 defaults)_ | `dest|serverName|fingerprint` list |

## DNS profile (Clash YAML)

| Variable | Default | Values |
|---|---|---|
| `DNS_PROFILE` | `mixed` | `mixed`, `foreign`, `domestic`, `minimal`, `auto` |
| `SERVER_COUNTRY` | _(detected)_ | Override country for `auto` |
| `AUTO_DNS_DOMESTIC_COUNTRIES` | `CN` | Countries treated as domestic for `auto` |

Aliases: `global`/`world`/`overseas` → `foreign`; `return`/`home`/`backhome`
→ `domestic`; `cn`/`china` → `mixed`.

## HTTP subscription

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_SUBSCRIPTION` | `true` | Host subscription files via nginx |
| `SUB_PORT` | `8080` | Subscription HTTP port (must differ from `PORT`) |
| `SUB_TOKEN` | _(random 24-byte hex)_ | The primary user's subscription path token |
| `RESET_SUB_TOKEN` | `false` | Regenerate the primary user's token (others: `raylink user rotate`) |
| `SUB_RATE_LIMIT` | `30r/m` | nginx `limit_req` rate |
| `SUB_RATE_BURST` | `10` | nginx `limit_req` burst |

The Universal URL (`/sub/TOKEN`) picks its format from the client's
User-Agent: Clash-family clients (Clash Verge, Mihomo Party, FlClash, Stash,
Clash Meta for Android) receive the Clash YAML; every other client, including
Hiddify and `curl`, receives the base64 `vless://` list. The fixed endpoints
`/sub/TOKEN/clash.yaml` and `/sub/TOKEN/vless` always return one format.
Responses carry `profile-update-interval: 24` so clients refresh daily.

Opened in a web browser (a `Mozilla/` User-Agent that asks for `text/html`,
which proxy clients do not), the same link shows an **import page** instead
of downloading the raw list: a QR code of the link to scan with a phone, the
link with a copy button, one-tap import buttons (Clash Verge / FlClash /
Mihomo Party, Shadowrocket, Hiddify, v2rayNG, Stash), and the user's status,
traffic and expiry. Text follows the browser language (Chinese or English).
The page is one static file per user with no external resources, served
with a strict Content-Security-Policy; like the subscription, only someone
with the link can open it.

| Variable | Default | Purpose |
|---|---|---|
| `SUB_IMPORT_PAGE` | `true` | Serve the import page to browsers; `false` = browsers get the plain-text list |

The QR code uses `qrencode`, installed with nginx; without it the page simply
has no QR code.

## HTTPS subscription without a domain

The subscription returns your full node credentials, so by default RayLink
serves it over **HTTPS with a publicly trusted Let's Encrypt certificate for
the server's IP address**: no domain, no self-signed warnings, nothing to set.
Just open **TCP 80** (in addition to `443` and `8080`) before installing:

```bash
curl -fsSL https://raw.githubusercontent.com/vanillartwork/raylink/main/install.sh | sudo bash -s -- exit
# -> https://203.0.113.10:8080/sub/TOKEN
```

If the certificate cannot be obtained (TCP 80 closed, GitHub unreachable for
the acme.sh download, ...), the install does **not** fail: it prints a warning
and serves the subscription over plain HTTP as before.

| Variable | Default | Purpose |
|---|---|---|
| `SUB_TLS` | `auto` | `auto` = try HTTPS, fall back to HTTP; `acme` = HTTPS required (install stops if issuance fails); `off` = plain HTTP |
| `ACME_EMAIL` | _(empty)_ | Optional ACME account email |
| `SUB_TLS_RENEW_DAYS` | `3` | Days after issuance before an IP certificate is renewed |
| `ACME_SH_REF` | `master` | acme.sh branch/tag to download |
| `ACME_SH_DOWNLOAD_URL` | _(empty)_ | Direct acme.sh tarball URL (skips GitHub; `GITHUB_URL_PREFIX` also applies) |
| `ACME_HOME` / `SUB_TLS_DIR` | under `INSTALL_DIR` | acme.sh home, installed cert/key |
| `ACME_WEBROOT` | `/var/lib/raylink/acme-webroot` | Challenge webroot, shared by exit and relay on one host |

How it works:

- Let's Encrypt IP certificates are short-lived (about 6 days) and can only be
  validated over port 80 (http-01) or 443 (tls-alpn-01). Port 443 belongs to
  REALITY, so RayLink adds a tiny nginx server on **TCP 80** that serves only
  `/.well-known/acme-challenge/`. **Keep TCP 80 open to the whole internet**:
  validation comes from several Let's Encrypt locations and recurs every few
  days.
- While the first certificate is being requested, nginx uses a throwaway
  self-signed one.
- Renewal is automatic. `raylink-exit-cert-renew.timer`
  (`raylink-relay-cert-renew.timer` on a relay) runs twice a day. It lets acme.sh
  renew every `SUB_TLS_RENEW_DAYS` days and forces a renewal if the installed
  certificate ever has under 2 days left. nginx reloads after each renewal. The
  health check also re-issues the certificate when the public IP changes.
- With `PUBLIC_HOST` set, the same flow gets a normal certificate for that
  domain instead of the IP.
- The outcome is remembered (saved as `acme` or `off`), so a later plain
  `sudo raylink exit` keeps the same links, and the periodic health check never
  switches between HTTP and HTTPS on its own.
- Fell back to HTTP and want HTTPS now? Open TCP 80, then
  `sudo env SUB_TLS=acme raylink exit`. Back to HTTP: `SUB_TLS=off`.
  Either switch changes the link scheme, so re-share the new URL.
- Check status with `sudo raylink doctor`; force a renewal with
  `sudo raylink exit --renew-cert`.

## Outbound safety

The exit's Xray config sends traffic aimed at private, loopback, link-local,
CGNAT and multicast addresses (IPv4 and IPv6, including the cloud metadata
address `169.254.169.254`) to a blackhole. Anyone holding a shared link
therefore cannot reach services that listen only on the server itself, its
private network, or the provider's metadata endpoint. Domains are resolved
first (`IPIfNonMatch`), so a hostname that resolves to such an address is
blocked too.

## Health check timer

| Variable | Default |
|---|---|
| `ENABLE_HEALTHCHECK_TIMER` | `true` |
| `RAYLINK_CLI` | `/usr/local/bin/raylink` |
| `HEALTHCHECK_ENV_FILE` | `/etc/raylink-exit-healthcheck.env` |
| `HEALTHCHECK_ON_BOOT_SEC` | `10min` |
| `HEALTHCHECK_ON_UNIT_ACTIVE_SEC` | `24h` |

## Relay node (`raylink relay`)

The relay reuses every exit variable above for its **client-facing inbound**
(defaults differ: `NODE_NAME=Relay-Reality`, `INSTALL_DIR=/opt/cloud-xray-relay`,
`XRAY_SERVICE=raylink-relay.service`, `XRAY_CONFIG_DIR=/usr/local/etc/raylink/relay-xray`,
nginx site/zone and health check units are relay-specific). See
[relay.md](relay.md) for the model.

Optional `RELAY_*` aliases pin the inbound Reality endpoint (mapped onto the
standard names): `RELAY_PORT`, `RELAY_NODE_NAME`, `RELAY_UUID`,
`RELAY_PRIVATE_KEY`, `RELAY_PUBLIC_KEY`, `RELAY_SHORT_ID`, `RELAY_REALITY_DEST`,
`RELAY_REALITY_SERVER_NAME`, `RELAY_CLIENT_FINGERPRINT`, `RELAY_FLOW`.

### Upstream exit (relay → exit)

Provide one of: `UPSTREAM_SUBSCRIPTION_URL`, `UPSTREAM_VLESS_URI`, or the
individual fields. Saved to `${INSTALL_DIR}/upstream.env`, never published.

| Variable | Default | Purpose |
|---|---|---|
| `UPSTREAM_SUBSCRIPTION_URL` | _(empty)_ | Exit Universal URI-list URL `http://IP:8080/sub/TOKEN` (returns the base64 `vless://` list; not the `/clash.yaml` endpoint); health check can re-fetch it |
| `UPSTREAM_VLESS_URI` | _(empty)_ | An exit `vless://…` link to parse |
| `UPSTREAM_ADDRESS` | _(required)_ | Exit IP or domain |
| `UPSTREAM_PORT` | `443` | Exit port |
| `UPSTREAM_UUID` | _(required)_ | Exit client UUID |
| `UPSTREAM_PUBLIC_KEY` | _(required)_ | Exit Reality public key |
| `UPSTREAM_SERVER_NAME` | _(= address)_ | Exit SNI |
| `UPSTREAM_SHORT_ID` | _(empty)_ | Exit shortId |
| `UPSTREAM_FINGERPRINT` | `chrome` | uTLS fingerprint for the upstream link |
| `UPSTREAM_FLOW` | `xtls-rprx-vision` | Upstream VLESS flow |
| `UPSTREAM_ENV_FILE` | `${INSTALL_DIR}/upstream.env` | Where upstream params are saved |

## Public IP family / IPv6-only servers

| Variable | Default | Purpose |
|---|---|---|
| `PUBLIC_IP_VERSION` | `auto` | `auto` tries IPv4 then falls back to IPv6; force with `4` or `6` |
| `PUBLIC_IP` | _(detected)_ | Override the detected address (IPv4 or IPv6) |
| `PUBLIC_HOST` | _(empty)_ | Client-facing hostname (DDNS / static domain) — see below |

### Using a domain (`PUBLIC_HOST`)

Set `PUBLIC_HOST` to a hostname to make clients connect by name instead of by
raw IP. This is the clean fix for the "server IP changed → clients break"
problem: point a DDNS or static domain at the server and the generated VLESS
link, subscription URLs, and Clash `server` all use the domain.

```bash
sudo env PUBLIC_HOST=vpn.example.com raylink exit
```

The server still detects its real public IP to choose the listen family (`0.0.0.0`
vs `::`); only the client-facing address becomes the domain. Priority is
`PUBLIC_HOST` > `PUBLIC_IP` > auto-detect. `PUBLIC_IP` stays IP-only — passing a
domain there is rejected with a hint to use `PUBLIC_HOST`.

On an IPv6-only server the node auto-detects an IPv6 address and adjusts: Xray
listens on `::`, nginx uses `listen [::]:PORT;`, and the VLESS link and
subscription URLs bracket the address — `vless://uuid@[2001:db8::1]:443` and
`http://[2001:db8::1]:8080/sub/TOKEN`. The Clash `server` field keeps the bare
(quoted) IPv6 literal, and the generated Clash YAML turns on `ipv6: true` (core
and DNS) so the client can dial it. The IPv4 path is unchanged. A relay can
point at an IPv6 exit: `vless://…@[2001:db8::1]:443` links and
`http://[2001:db8::1]:8080/sub/TOKEN` subscription URLs are both accepted.

Caveats: clients need working IPv6 connectivity, and an IPv6-only server without
NAT64 / IPv4 egress cannot reach IPv4-only sites — pick a dual-stack Reality
target (the self-test/fallback still decides reachability). `XRAY_DNS_QUERY_STRATEGY`
(`UseSystem` / `UseIPv4` / `UseIPv6`) is reserved for a future IPv6
relay-by-hostname and is not rendered into the config yet.

Note on `auto`: each run (including each health check) re-detects the public IP
and prefers IPv4. If IPv4 detection transiently fails but IPv6 succeeds, a run
could regenerate IPv6 subscription URLs. This is expected. **To pin the address
family, set `PUBLIC_IP_VERSION=4` or `6`** (or pin `PUBLIC_IP` to a static
address). Detection results are never persisted across health checks — only your
explicit `PUBLIC_IP_VERSION` / `PUBLIC_IP` / `LISTEN_ADDRESS` choices are.

## Local metrics (debug)

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_XRAY_METRICS` | `false` | Expose Xray's metrics endpoint (`/debug/pprof/`, `/debug/vars` with stats + observatory) |
| `METRICS_LISTEN` | `127.0.0.1:11111` | Bind address — keep it localhost-only |

For your own debugging only; never bind a public address. Inspect with e.g.
`curl http://127.0.0.1:11111/debug/vars`. Example:

```bash
sudo env ENABLE_XRAY_METRICS=true raylink exit
```

## Installer (bootstrap) variables

These affect `install.sh`, not the node itself:

| Variable | Default | Purpose |
|---|---|---|
| `RAYLINK_REPO` | `vanillartwork/raylink` | GitHub `owner/repo` |
| `RAYLINK_REF` | `main` | Branch/tag to download |
| `RAYLINK_TARBALL_URL` | _(empty)_ | Explicit release tarball URL (skips the GitHub branch tarball) |
| `RAYLINK_LIB_DIR` | `/usr/local/lib/raylink` | Install location |
| `RAYLINK_BIN_LINK` | `/usr/local/bin/raylink` | CLI symlink |

## Download / network resilience

All downloads (the RayLink tarball and Xray-core) go through a retrying,
timeout-bounded curl wrapper. Tune it when GitHub is slow, blocked, or
rate-limiting.

| Variable | Default | Purpose |
|---|---|---|
| `GITHUB_URL_PREFIX` | _(empty)_ | Prefix prepended to GitHub URLs (a proxy/mirror), e.g. `https://my-proxy/`. Never hardcoded |
| `DOWNLOAD_RETRY` | `3` | curl `--retry` attempts |
| `DOWNLOAD_RETRY_DELAY` | `2` | seconds between retries |
| `CONNECT_TIMEOUT` | `15` | curl `--connect-timeout` (s) |
| `MAX_TIME` | `180` | curl `--max-time` per download (s) |
| `SPEED_TIME` / `SPEED_LIMIT` | `30` / `1` | abort if slower than `SPEED_LIMIT` B/s for `SPEED_TIME` s (stall detection) |

Xray-core specific escape hatches:

| Variable | Default | Purpose |
|---|---|---|
| `XRAY_DOWNLOAD_URL` | _(empty)_ | Direct `Xray-linux-<arch>.zip` URL; **skips the GitHub API entirely** |
| `XRAY_REPO` | `XTLS/Xray-core` | GitHub `owner/repo` for Xray |
| `XRAY_VERSION` | _(latest)_ | Release tag to install / update to, e.g. `v26.1.18` |
| `XRAY_API_URL` | `https://api.github.com/repos/${XRAY_REPO}/releases/latest` (or `/tags/${XRAY_VERSION}`) | Release metadata URL |
| `XRAY_URL_PREFIX` | `${GITHUB_URL_PREFIX}` | Proxy prefix for the Xray API and asset URLs |
| `XRAY_FORCE_UPDATE` | `false` | `update-xray`: reinstall even if the version is unchanged |

Examples (GitHub slow/blocked):

```bash
curl -fsSL .../install.sh | sudo env GITHUB_URL_PREFIX='https://your-proxy/' bash -s -- exit
curl -fsSL .../install.sh | sudo env XRAY_DOWNLOAD_URL='https://example.com/Xray-linux-64.zip' bash -s -- exit
```

TLS verification is always on — RayLink never uses `curl -k`.

## Updating Xray-core

Installing or re-running a node never replaces an existing Xray binary. Update
it explicitly:

```bash
sudo raylink update-xray                          # latest release
sudo env XRAY_VERSION=v26.1.18 raylink update-xray  # a specific release (also for downgrades)
```

The command downloads the release (the escape hatches above apply), checks
every installed RayLink config with the **new** binary (`xray run -test`), and
only then swaps the binary and restarts the running exit/relay services. If a
service fails to come back up, the previous binary is restored and the
services are restarted on it automatically. The previous binary is also kept
at `/usr/local/bin/xray.previous`. `sudo raylink doctor` shows the installed
version.
