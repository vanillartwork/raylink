# Users and traffic quotas

Everyone who can connect to a node is a **user** with their own UUID,
subscription link, traffic counter and optional quota. Installing creates the
first user, `main`, and prints its links, so a node you never share behaves
exactly like a single-user node. A node installed before users existed keeps
its UUID and link: they become `main`.

One user is the **primary user** (`main` by default). That only decides whose
links the installer, `server-info.txt` and `raylink info` show; it is the
owner, so it has no quota and cannot be disabled or deleted.

When sharing the node, add a user per person, so you can cut off one person
without touching anyone else. All management happens on the server over SSH:

```bash
sudo raylink user list                    # everyone: status, used / quota, expiry, note
sudo raylink user add alice               # new user, prints alice's links
sudo raylink user add bob --quota 100G --expire 30d --note "Bob's phone"
sudo raylink user show bob                # bob's links and details
sudo raylink user quota bob 200G          # change the quota (0 = unlimited)
sudo raylink user expire bob +30d         # extend by 30 days (or 2027-01-31, or never)
sudo raylink user note bob "Bob's laptop" # change the note (no text clears it)
sudo raylink user reset bob               # zero bob's counters (or --all)
sudo raylink user disable bob             # turn bob off; enable bob to undo
sudo raylink user del bob                 # delete bob; his link stops working
sudo raylink user del bob --disconnect    # ...and end his open connections now
sudo raylink user primary alice           # make alice the primary user
sudo raylink user rotate bob              # new UUID + link for bob; the old ones stop working
sudo raylink user reset-day 1             # reset all counters on the 1st of each month
```

`raylink user` picks the installed node automatically; with an exit and a
relay on one host, choose with `RAYLINK_ROLE=relay`.

## How it works

- **Links.** Each user's subscription is served under their own token,
  e.g. `https://IP:8080/sub/<their token>`, with the same auto-negotiation
  (Clash YAML or VLESS list). Every user's files are rendered the same way
  from the node settings plus their UUID, on every install, health check and
  user change, so IP or Reality changes reach everyone automatically. Files
  of deleted or rotated tokens are removed.
- **Traffic.** Xray counts each user's traffic. A timer
  (`raylink-exit-traffic.timer`, every 5 minutes) adds the counts to the user
  usage file; when no counter, status or setting changed, it stops there. Subscription responses carry a `subscription-userinfo` header,
  so clients such as Clash Verge, FlClash and Hiddify show used traffic (and
  the total, for users with a quota).
  Xray zeroes its counters when it restarts, so up to 5 minutes of traffic
  can go uncounted at that moment.
- **Status.** A user is `active`, `disabled` (turned off by hand), `expired`
  or `over quota`. The status is worked out from the expiry, the quota and
  the counters, not stored, so extending the expiry, raising the quota,
  resetting the counters or the monthly reset day makes a user active again
  with nothing else to undo. Users you disable by hand stay disabled until
  `raylink user enable`.
- **Expiry.** `--expire` / `expire` take `7d`, `12h` or `2w` from now, `+30d`
  to extend the current expiry (counted from now if it has already passed),
  a date such as `2027-01-31` (valid through that day, server time), or
  `never`. Times are shown with the server's time zone (cloud servers often
  run in UTC). The traffic timer checks every 5 minutes, so a user stops working
  within 5 minutes of their expiry. Subscription responses carry `expire=`
  in `subscription-userinfo`, so clients such as Clash Verge, Shadowrocket
  and Hiddify show the date.
- **Notes.** A note is one line (up to 64 characters) shown only in
  `raylink user list` / `show`, to remember who has which link. It is never
  sent to clients.
- **Applying changes.** Every command only changes the user store, then one
  reconcile step brings everything in line: it compares the Xray config it
  would generate with the running one and applies the difference through
  Xray's API (`xray api adu` / `rmu`), so **nobody else is disconnected**; it
  renders every user's subscription files, removes stale ones and updates the
  nginx traffic map. A removed or disabled user cannot open new connections;
  connections they already have stay up until they close (add `--disconnect`
  to `del`, `disable` or `rotate` to end them at once).
- **When Xray restarts.** When a user reaches their quota or expires (the
  restart also ends connections they already have open, so the cutoff is
  immediate), with
  `rotate --disconnect`, when something other than the user list changed, or
  when the API is unavailable (e.g. `ENABLE_TRAFFIC_STATS=false`) or refuses.
  Everyone else reconnects on their own within a moment.
- **Primary user.** `raylink user primary NAME` makes NAME's links the ones
  the installer output, `server-info.txt` and `raylink info` show, and lifts
  any quota or expiry on NAME. Nobody's link changes: the previous primary becomes a
  regular user and keeps working.
- **Re-install inputs.** `UUID=...`, `SUB_TOKEN=...` and `RESET_SUB_TOKEN=true`
  apply to the primary user. `RESET_REALITY_CREDENTIALS=true` regenerates the
  node's REALITY keys, which changes every user's link (the keys are part of
  it); UUIDs and tokens are kept. To change one person's UUID, use `rotate`.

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
- Rotating the primary user also updates `server-info.txt` and
  `raylink info`.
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
| `USERS_FILE` | `${INSTALL_DIR}/users.json` | Users: UUID, token, enabled, quota, expiry, note; primary user; monthly reset day (root-only) |
| `USAGE_FILE` | `${INSTALL_DIR}/usage.json` | Traffic counters, updated by the traffic timer (root-only) |
| `RUNTIME_ENV_FILE` | `${INSTALL_DIR}/runtime.env` | Public host, listen address and DNS profile from the last install / health check, used to render links without re-detecting |

Back up `users.json` together with `reality.env` to keep everyone's links when
moving the node: restore both into the install directory and run the
installer once.

Sizes use binary units: `500M`, `100G`, `1.5T`.
