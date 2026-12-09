# Users and traffic quotas

A node always has one **primary user**: its original UUID and subscription
token. Installing, re-running and the health check work on the primary user
exactly as before, and the links the installer prints are the primary user's.

You can add **extra users** when sharing the node. Each one gets their own
UUID, their own subscription link, a traffic counter and an optional quota.
That lets you cut off one person without touching anyone else. All management
happens on the server over SSH:

```bash
sudo raylink user list                    # everyone, status, used / quota
sudo raylink user add alice               # new user, prints alice's links
sudo raylink user add bob --quota 100G    # with a 100 GiB traffic quota
sudo raylink user show bob                # bob's links and traffic
sudo raylink user quota bob 200G          # change the quota (0 = unlimited)
sudo raylink user reset bob               # zero bob's counters (or --all)
sudo raylink user disable bob             # turn bob off; enable bob to undo
sudo raylink user del bob                 # delete bob; his link stops working
sudo raylink user primary alice           # make alice the primary user
sudo raylink user rotate bob              # new UUID + link for bob; the old ones stop working
sudo raylink user reset-day 1             # reset all counters on the 1st of each month
```

`raylink user` picks the installed node automatically; with an exit and a
relay on one host, choose with `RAYLINK_ROLE=relay`.

## How it works

- **Links.** Each extra user's subscription is served under their own token,
  e.g. `https://IP:8080/sub/<their token>`, with the same auto-negotiation
  (Clash YAML or VLESS list) as the primary link. Their files are rebuilt
  from the primary user's on every install and health check, so IP or
  Reality changes reach everyone automatically.
- **Traffic.** Xray counts each user's traffic. A timer
  (`raylink-exit-traffic.timer`, every 5 minutes) adds the counts to the user
  store. Subscription responses carry a `subscription-userinfo` header, so
  clients such as Clash Verge, FlClash and Hiddify show used / total traffic.
  Xray zeroes its counters when it restarts, so up to 5 minutes of traffic
  can go uncounted at that moment.
- **Quotas.** When a user reaches their quota they are disabled
  (`disabled(quota)`) and Xray is restarted, which also ends the connections
  they already have open, so the cutoff is immediate. Everyone else
  reconnects on their own within a moment. Raising the quota, resetting the
  counters, or the monthly reset day re-enables them without a restart. Users
  you disable by hand stay disabled until `raylink user enable`.
- **Applying changes.** Adding, deleting, enabling or disabling a user (and
  switching the primary user) updates the Xray config file and applies the
  change to the running Xray through its API (`xray api adu` / `rmu`), so
  **nobody else is disconnected**. A deleted or disabled user cannot open new
  connections; connections they already have stay up until they close. If
  the API is unavailable (e.g. `ENABLE_TRAFFIC_STATS=false`) or refuses, RayLink
  falls back to restarting Xray.
- **Primary user.** The primary user is the owner: it has no quota and cannot
  be disabled or deleted. `raylink user primary NAME` swaps roles. NAME's
  UUID and token become the node's main identity (installer output,
  `server-info.txt`, `raylink info`). The previous primary becomes a regular
  user and keeps working with its own link.
- **Resets.** `RESET_REALITY_CREDENTIALS=true` / `RESET_SUB_TOKEN=true` on a
  re-install change only the primary user's UUID / token; extra users keep
  theirs.

## If a link leaks

A subscription link is read-only: whoever holds it cannot change anything on
the server. But it contains the user's UUID, which is what lets a client use
the node, so a leaked link means someone else can use (and re-share) that
user's access. Because everyone has their own link, you only need to act on
that one user:

```bash
sudo raylink user rotate bob               # new UUID + new link for bob only
sudo raylink user rotate bob --disconnect  # ...and end connections already open now
sudo raylink user rotate main              # works for the primary user too
```

`rotate` gives the user a new UUID and subscription token. The old link and
the old UUID stop working; traffic history, quota and status are kept, and
nobody else is affected. Send the user the new link it prints.

- Without `--disconnect` the change is applied live through the Xray API:
  nobody is disconnected, but connections already opened with the old UUID
  stay up until they close on their own. `--disconnect` restarts Xray so
  those end immediately (everyone else reconnects within a moment).
- Rotating the primary user also updates `server-info.txt`, `raylink info`
  and the extra users' files, which are derived from the primary's.
- The REALITY public key and short ID in the link are shared by all users
  and are not a credential on their own, so they are left unchanged. Only
  `RESET_REALITY_CREDENTIALS=true` (which invalidates every user's link)
  changes them.

A sudden jump in one user's traffic in `raylink user list` is the usual sign
that their link has spread. A quota caps the damage until you rotate.

## Settings

| Variable | Default | Purpose |
|---|---|---|
| `ENABLE_TRAFFIC_STATS` | `true` | Per-user traffic counting (Xray stats API) and the traffic timer; quotas need it |
| `XRAY_API_LISTEN` | `127.0.0.1:10085` (relay `10086`) | Xray stats API address, localhost only |
| `PRIMARY_USER_NAME` | `main` | Name given to the primary user when the user store is first created |
| `USERS_DB` | `${INSTALL_DIR}/users.db` | User store (tab-separated, root-only) |

Sizes use binary units: `500M`, `100G`, `1.5T`.
