# KasSigner Notifications

New standalone backend for the `native-notifications` branch. It does not import,
modify, restart, or migrate the older `wallet-watchers` service or its database.
Python 3.10+ and systemd are required on the Pi. No Python packages are required.

## Setup

In KasSigner, open **Settings → Notifications → Backend** and
view the setup command and choose **Copy Command**. Paste it into a terminal connected to your Pi or Linux
server and run it there. The command is self-contained: it carries this app build's
bundled `server.py` and `manage.sh`, writes them into a private temporary directory,
and invokes the installer. It needs no published release, download URL, Mac project
path, or embedded SSH username. The public setup command supports Universal Clipboard;
normal private address-copy behavior is unchanged.

Setup checks for `qrencode` and installs it only if missing, using apt-get
(Raspberry Pi OS/Debian/Ubuntu), dnf, pacman, or zypper. Administrator authentication
may be requested in the terminal. If no supported package manager/admin access is
available, or installation fails, setup continues and prints the pasteable code.
After setup, scan the printed QR or paste the JSON setup code in that same page,
then tap **Connect Backend**. Plain macOS terminals
are rejected before installation; connect to the Pi first.

Alternatively, copy this directory to the Pi and run:

```sh
bash notification-backend/manage.sh install
```

The installer creates a user service named `kassigner-notifications.service`.
It enables lingering for that user when the Pi permits it, allowing the service
to run after logout and before login. If that step is denied, the installer
prints a notice: a Pi administrator must enable lingering before reboot testing.
No existing watcher is disabled automatically.

Open **Settings → Preferences → Notifications → Backend** in KasSigner. Paste the
printed JSON setup code and tap **Connect Backend**, or choose **Scan Setup Code**
to fill the same field from the terminal QR. Both carry the identical service,
server URL, and pairing token. `manage.sh pair` also renders a QR when available.
QR rendering errors always retain the pasteable fallback.

Setup tries port 8765 and selects another available port if it is occupied. The
selected port is saved in `backend-port` beside the database and included in the
pairing URL (`http://hostname.local:<selected-port>`). Updates stop only the new
`kassigner-notifications` user service before checking its port; unrelated services
are never stopped. Setup authenticates `/v1/status` and verifies the backend identity
before printing a QR, so a failed start cannot produce a misleading pairing screen.
Setup also validates every status field required by the app before printing a
pairing code. Authentication, wrong-endpoint, malformed-JSON, schema, and startup
failures report their specific cause and recovery action. App pairing reports
whether the setup code or backend response failed, including the schema field;
it never displays decoder payloads or the token. A failed pairing preserves the
previous connection. Updating the app is required to display these new errors.
This initial setup is for a trusted LAN; HTTP pairing/configuration traffic is not
encrypted. Do not expose this listener directly to the internet.
For remote management, use your own VPN or an HTTPS reverse proxy. Generate a
setup code for an HTTPS endpoint with:

```sh
bash ~/.local/lib/kassigner-notifications/manage.sh pair --url https://your-backend.example
```

KasSigner permits HTTPS endpoints and HTTP `.local` names. iOS may request Local
Network access. There is no global App Transport Security exception. Normal TLS
verification remains enabled, and authenticated requests do not follow redirects.
The backend token is stored in iOS Keychain; public configuration uses the app's
protected storage. No seeds, private keys, or extended public keys are sent.

In **Backend**, set the ntfy server and topic and tap **Save** before connecting.
Pairing requires a valid locally saved topic. Once paired, use **Send Test Notification**.
An existing backend topic must match before pairing; conflicting settings never
replace a working connection silently.
**Message Format** is at the bottom of **Tracked Addresses**.
**Disconnect Backend** removes the local pairing and backend URL, clears the topic,
and restores the default ntfy server. Tracked addresses and notification preferences
are retained. The Pi continues monitoring its last synchronized configuration.
Subscribe to that same server/topic in the ntfy app. One topic can receive alerts
for any number of tracked addresses. This first version uses public-topic delivery;
ntfy access-token configuration and per-group topics are not implemented yet.
iPhone banner delivery through ntfy still depends on Apple's push infrastructure.

On a receive/change QR screen, enable **Track Address Activity** below the address
card. Only that displayed address is selected. Receive opens to the earliest unused
address automatically; there is no fresh-address preference toggle. **Tracked Addresses** lists these explicit selections grouped by wallet,
with labels, network, Copy Address, a live Track Address switch, and Remove Address.
The Addresses menu also provides **Add External Address** (paste a Kaspa address and
name) and **Wallet Names**. External addresses have no wallet association. Duplicate
addresses are rejected, including an external address already selected from a wallet.
Wallet names never enroll addresses.
Turning an individual tracking switch off removes that entry entirely and turns
off its QR screen switch. Pause All is the only pause action; bulk tracking actions
apply only to the selected network. There is no account picker or automatic derivation
tracking. Previously populated experimental account lists are cleared once while
preserving backend/delivery/monitoring preferences.

Repeated automatic sync requests skip settings already acknowledged in the current
app session. Identical backend configurations preserve the polling schedule and
revision, including during an active scan. **Activity → Synchronize Settings**
explicitly resends settings for recovery. Delivery/status errors do not trigger
repeated configuration uploads. Re-running the updated setup command updates only
the notification service and preserves its configuration and checkpoints.

App-side changes made offline show as pending; they retry while the app is active,
on reopening, or using **Activity → Synchronize Settings**. The Pi checks only
enabled selections from the last acknowledged list while the phone is offline.
Pausing/removing an address cancels its queued notifications in the same database
transaction as the settings save. Re-enabling tracking never revives canceled
rows. Legacy combined messages containing paused addresses are canceled as a whole.
Tracking/settings changes preserve retry backoff for unrelated queued alerts;
a message already being transmitted cannot be recalled. Catch-up scanning still
uses the saved checkpoints; genuinely unseen transactions can be discovered on resume.

In **Monitoring**, choose events and interval, then turn monitoring on. Monitoring
is off by default. Verify **Activity** reports synchronization and a successful
check before funding a newly watched address. Registration establishes a baseline;
transactions already present at the first successful check do not generate alerts.
Addresses show **Preparing** until that baseline is committed, then **Tracking**;
the individual address page shows **Readiness: Ready**. Readiness survives service
restarts. Paused, pending-sync, monitoring-off, and unpaired states remain distinct.
Visible address screens refresh readiness while a first check is pending; they
stop after readiness is established. An older backend reports readiness unavailable
until its setup command is rerun.

## Delivery conflict protection

The setup command contains no fixed delivery topic. Delivery remains editable in
KasSigner. Updated backends return their saved server/topic in status and reject
HTTP configuration uploads with 409 if they change an existing destination without
an `expectedDelivery` acknowledgment matching the current `{server, topic}`.
This also blocks older paired apps from silently restoring an obsolete topic.
Matching-route uploads and initial setup remain compatible with older clients.
Other configuration fields are not protected from multi-device overwrites.

Delivery → Save explicitly reads the current destination and submits that
acknowledgment with the chosen settings. A concurrent destination change rejects
the save; it is never automatically rebased. Retry Save deliberately after a
conflict. The updated backend is required for explicit destination edits. Test
notifications synchronize first and include their expected destination, so a route
change between synchronization and testing fails instead of testing another topic.
Backend updates preserve settings/checkpoints and do not correct a previously
wrong topic automatically. Pending alerts retain their originally queued route.

## Manual pairing-token rotation

After recording a demo, run this once on the backend host, before posting:

```sh
bash ~/.local/lib/kassigner-notifications/manage.sh rotate-token
```

This stops only `kassigner-notifications.service`, atomically replaces its token,
starts the service, verifies readiness, then prints the new QR and complete setup
code. Scan or paste that new code in KasSigner and connect again. Every previously
paired device must reconnect; the old code no longer authenticates. Settings,
tracked addresses, checkpoints, pending alerts, history, and the saved port remain
intact. The older wallet watcher is untouched. Normal installs/updates and `pair`
continue reusing the token; nothing rotates automatically.

For an HTTPS pairing URL, append `--url https://your-backend.example`. If startup
or readiness fails, no pairing QR is printed; check service status and run `pair`
after resolving the issue. Install the updated backend using the app's setup
command before using `rotate-token` on an older installation.

## Operation

- Polls accepted transaction history, including catch-up pages; it does not infer
  transactions solely from balance changes. Each distinct watched address is
  queried once per pass. Requests are sequential, rate-spaced, and timeout-bounded.
- Mainnet and Testnet 10 are independent. Address checksums and script versions
  (P2PK, ECDSA, and P2SH) are validated before saving configuration.
- Polls distinct selected addresses and deduplicates transaction discovery within
  their account. Alerts are now per affected tracked address, with that address's
  name and balance. A transaction affecting two explicitly tracked addresses can
  produce two address-specific alerts; it is not replayed on later polls.
- Amounts are net changes to the named address, not the recipient payment amount
  or whole-wallet movement. Change received at another explicitly tracked address
  can produce its own incoming address alert. Known account self-transfers retain
  their separate monitoring preference. No additional addresses are enrolled.
- SQLite checkpoints, queued messages, settings, and recent logs survive restart.
  A separate delivery worker retries queued alerts even during failed or slow
  indexer scans, with a 60-second backoff after delivery failures. Successful
  delivery does not clear monitoring errors. Disabled monitoring pauses both
  workers; paused/removed addresses still suppress their queued alerts.
  Failed messages retry. Delivery is at-least-once: a crash after ntfy accepts a
  message but before SQLite records it can produce a duplicate.
- A missing indexer checkpoint stops that scan and surfaces an error; it never
  silently skips the gap. Catch-up is capped at 200 pages per address.
- Status includes last/next check, queued messages, and actionable errors. The
  service persists bounded recent logs. Removing an account suppresses its pending
  alerts at the next delivery pass. Disabling monitoring pauses delivery too.
- Polling cost scales with address count and provider latency. A configured
  interval is a delay after a pass completes, not a guaranteed maximum alert
  latency. Test actual account sizes and provider limits before broad deployment.

## Message format

**Delivery → Message Format** controls the notification title, maximum decimal
places (0 or 1), and whether Total Balance is shown. A live app preview uses the
same tested format as the backend. **Addresses → Tracked Address → Notification
Name** sets a name such as Entity X independently of the address label; leaving
it empty uses the label.

Notification layout (title followed by two body lines):

```text
Your Chosen Title
Entity X +25.5 KAS
Total Balance: 1,000 KAS
```

Naming order is individual Notification Name, then the associated wallet’s shared
Notification Name, then the address label. Set the shared name once in **Addresses
→ Wallet Names**; existing and future explicitly selected addresses inherit it.
An external address uses its own name/label. Shared names persist even when the
last tracked address is removed, so selecting another address does not require
renaming the wallet again.

Amounts use comma grouping, half-up rounding, and no trailing `.0`. Nonzero
amounts below the display threshold show `<0.1` (or `<1` at zero decimals) instead
of zero. Testnet uses TKAS. Hiding balance produces one body line. Name and signed
amount share the first body line; iOS banner width and text size may still cause
visual wraps.
Test notifications are marked `(Test)` and use illustrative amounts, not real
transactions.

Balance is only the named address's current indexed balance at the scan, not a
whole-wallet total or a reconstructed historical transaction balance. Multiple
catch-up alerts in one scan can share that scan's balance. Balance queries happen
once per address with new alertable activity; quiet polls do not query balances.
Failed balance lookups leave transaction checkpoints unchanged for retry.

Formatting settings and names persist on the app/Pi and synchronize through the
existing configuration endpoint. Updating formatting does not reinstall anything.
Install the new backend once using the updated in-app command to enable this
feature; older backends are detected instead of silently acknowledging unsupported
formatting settings. Pending structured alerts use the latest format/name when
delivered. Already queued legacy messages retain their original body during
migration, and database migration preserves their queue and checkpoints.

## Manage

```sh
bash notification-backend/manage.sh update
bash ~/.local/lib/kassigner-notifications/manage.sh status
bash ~/.local/lib/kassigner-notifications/manage.sh stop
bash ~/.local/lib/kassigner-notifications/manage.sh start
bash ~/.local/lib/kassigner-notifications/manage.sh pair
bash ~/.local/lib/kassigner-notifications/manage.sh uninstall
```

`uninstall` disables the service and preserves all files, pairing, and history.
Reinstall reuses them. It does not change user-wide lingering, which other services
may also need. Runtime data: `~/.local/share/kassigner-notifications/`.

## Verify

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s notification-backend -v
bash -n notification-backend/manage.sh
```

Automated tests use synthetic transaction responses and fixture addresses; they
never send notifications or transactions to external services. Before replacing
the old watcher, test pairing, ntfy delivery, receive/send/change, new address sync,
phone closure, Pi reboot, offline recovery, and realistic address counts on the Pi.

Initial validation recorded December 16, 2026: 15 backend tests passed; installer
shell syntax passed; unsigned Debug build for generic iOS device succeeded. No simulator
was used. Installer execution, real-Pi startup/reboot, physical-iPhone UI, and live
ntfy delivery have not been tested yet.

Individual-address validation: 18 backend tests passed, including authenticated
watchlist updates, excluding paused addresses from polling, and suppressing their
queued alerts while another address remains enabled. macOS host checks using the
production Swift tracking model and protected storage passed selection, pause/resume,
network separation, removal, persistence, and clearing legacy automatic selections.
The generic iOS Debug device build passed; no simulator or Pi deployment was used.

Backend setup validation: command generated by the production Swift model passed
shell/Python parsing, exact source-file payload verification, and extraction/installer
invocation checks with installation mocked. The iOS device build includes the backend
resource folder and succeeded. No install, publication, commit, or push was performed.

Automatic QR setup validation: 27 Python tests passed, including mocked package
installation/skip/failure paths and authenticating backend status/watchlist requests
with the generated pairing payload. A generated payload passed a Core Image QR →
native Vision scanner → production app parser round trip on the Mac. The copied
command still bundles the exact current installer and server source. The generic
iOS device build passed. No packages were installed on this Mac or the Pi during
these checks; physical terminal rendering/scanning remains a user test.

Port-conflict validation: 31 backend/setup tests passed, including leaving an
occupied listener running, persisting the selected port into pairing data, starting
the actual backend process on its saved port, authenticating readiness, and rejecting
a different HTTP service. The iOS device build passed and contains the exact updated
installer/server files. No Pi service was changed by these local checks.

Message-format validation: 38 Python backend/setup tests passed. Twelve shared
formatting fixtures passed both Python delivery formatting and the production
Swift preview formatter. Protected settings round trips and legacy optional-field
decoding passed. Tests cover per-address balances, small movements, Unicode titles,
queued formatting changes, and failed balance lookup recovery. No Pi deployment
or live ntfy notification was performed by the agent.

External-address/shared-name validation: 43 backend/setup tests passed, along with
Swift tracking/naming persistence checks and 12 shared Swift/Python formatting cases.
Tests cover name inheritance/overrides, external address messages, duplicates, and
ensuring wallet naming alone enrolls no addresses. No Pi deployment was performed.
