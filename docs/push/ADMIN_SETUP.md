# Conduit Push for Open WebUI: admin setup

Conduit Push is an open-source Open WebUI **Event function** that lets Conduit
users get push notifications on their phones while the app is closed. One admin
installs it once per server; after that, each user turns push on in Conduit.

The source is in this repository:
[`server-plugins/openwebui/conduit_push.py`](../../server-plugins/openwebui/conduit_push.py)
is the single file you install. It is generated from
[`conduit_push.template.py`](../../server-plugins/openwebui/conduit_push.template.py)
and the shared Web Push library in
[`server-plugins/common/conduit_webpush/`](../../server-plugins/common/conduit_webpush).
The wire format is described in [PROTOCOL.md](PROTOCOL.md).

## What it does

It sends a notification when:

| Event | Who gets it |
|---|---|
| A reply finishes | The user who sent the message. By default only for replies requested from Conduit (the request's `User-Agent` is `Conduit` or starts with `Conduit/`). Each device can switch to "All my chats". |
| A reply fails | The same user, under the same rule. The preview is empty. |
| Someone posts a top-level message in a channel | Every other channel member: in standard channels, members who still have read access; in group channels and DMs, the members. Model replies don't notify. Messages posted through a channel webhook notify every member. |
| Someone replies in a channel thread | As in Open WebUI's own notifications: the author of the message the reply quotes, or else of the message the thread is under, and anyone it mentions. Only members, and in standard channels only those who still have read access. Model replies don't notify. Version 1.1.0 or newer of the function. |
| A scheduled task finishes | The task's owner, on devices where they turned on that account's scheduled tasks (off until they do), whoever ran it. Version 1.2.0 or newer of the function. |
| A scheduled task fails | The same people, under the same switch. The notification names the task and says it failed; the error stays on the server. Version 1.4.0 or newer of the function. |
| A calendar event's alert comes due | The event's owner, as Open WebUI's own alert, on devices where Calendar Reminders are on for that account. Only the title and start are sent. If the push endpoint fails for a moment, it is tried again for about 8 minutes (at most 14, if each try uses up its minute), but not after the event has begun, except for up to a minute (version 1.5.3). Version 1.5.0 or newer of the function. |

With title generation off, Open WebUI names a chat after its first message. The
title of a notification then says the names of the models and skills picked in
that message, not their markup, from version 1.5.4 of the function on.

An account archived on Open WebUI 0.14.1 gets none of them from then on, read
again as each notification leaves (one already sent is not recalled): version
1.5.1 or newer of the function.

The server always sends. The device decides whether to show a notification: it
stays quiet while Conduit is open on that chat, and it never shows the same
reply twice. That is why the function doesn't try to tell whether the user is
away.

## Privacy

- **End-to-end encrypted.** Each device creates its own key pair and keeps the
  private key in the iOS Keychain or the Android Keystore. This function
  encrypts every notification on your server, to that device's public key
  (Web Push, [RFC 8291](https://www.rfc-editor.org/rfc/rfc8291)), before it
  leaves your server.
- **What leaves your server.** One HTTPS `POST` per device per notification, to
  the endpoint that device registered. That is either the Conduit relay, which
  forwards the ciphertext to Apple or Google, or the user's own UnifiedPush
  distributor. The body is padded to one of three sizes. Neither the relay nor
  Apple or Google can read the title, preview, chat or account.
- **What your server stores.** Each user's subscriptions are kept in this
  function's *user valves*, inside that user's settings: per device, the push
  endpoint, the device's public key and auth secret, a random device id, a label
  such as "iPhone", the platform, which kinds of notification it wants, and when
  it last checked in. There is also a small per-device delivery status. Open
  WebUI encrypts user valves at rest only when you set
  `ENABLE_VALVE_ENCRYPTION=true`. Someone who can read your database could use
  a stored endpoint to send a device junk, but could not read any notification.
- **What it logs.** Only error categories and counts. It never logs endpoints,
  keys, titles, previews or message text.
- **No new dependencies.** It uses what Open WebUI already ships (`aiohttp`,
  `cryptography`, `pydantic`, `sqlalchemy`) and has no `requirements:` line, so
  installing it never runs `pip`.

## Requirements

- Open WebUI **0.11.0 or newer**. Its reply events, `chat.finished` and
  `chat.failed`, first appear in 0.11.0, and Open WebUI's editor refuses to
  save the function on older versions.
- On Open WebUI **0.14.0 or newer**, version **1.0.1** or newer of the
  function. 0.14.0 renamed the reply events to `chat.response_completed` and
  `chat.response_failed`, and an older function sends no reply notifications
  there. Channel notifications are not affected.
- **Plugins enabled.** That is the default; `ENABLE_PLUGINS=false` turns them
  off. Conduit reads `features.enable_plugins` from `/api/config`.
- Outbound HTTPS from the Open WebUI server to the push endpoints your users
  register. If your server needs a proxy, set `HTTPS_PROXY` for Open WebUI; the
  function honors it.

## Install

### From Conduit (one tap)

Sign in to Conduit as an admin of the server and turn on push notifications.
Conduit shows what it is about to install and links to the source. It then
creates the function with the id `conduit_push` and switches it on.

When a newer version ships with the app, Conduit updates the function by itself
during an admin's next push check: the same update the **Update** button makes,
sent to this server only. Subscriptions and valves are kept. Conduit updates
only a function that is still there and switched on, and only when both
versions are plain numbers (such as `1.4.0`) and the server's is older: a
deleted, switched-off, newer or differently numbered function is left alone.
Each admin can turn this off in Conduit's push settings (**Update Server
Plugins Automatically**, shown before push is turned on too); Conduit then
offers the update instead.

The same switch covers the `conduit` plugin of a Hermes you reach through its
dashboard, on the default profile. Conduit has Hermes reinstall the plugin from
GitHub at the version this app pins, keeping its subscriptions, and **never
restarts Hermes**. A plugin you disabled is left alone. The part that sends notifications reloads during the install;
the dashboard keeps the version it had loaded until you restart Hermes yourself.
Until then push keeps working, and the connection's push page says that the
installed version takes full effect the next time Hermes restarts. The install
uses Hermes's force option, which accepts a "caution" result of its security
scan; a "dangerous" result is never installed.

A Hermes reached through its gateway API is never updated by the app. When its
plugin is older than the one the app comes with, the connection's push page
shows the command to run on the computer that runs Hermes. If Hermes then says
it needs a restart, run `hermes -p default gateway restart`: that gateway serves
every profile. For a profile that has a gateway of its own, put its name in
place of `default`.

### By hand

1. In Open WebUI, go to **Admin Panel → Functions**.
2. Add the function, either way:
   - **Import From Link**, with
     `https://raw.githubusercontent.com/cogwheel0/conduit/main/server-plugins/openwebui/conduit_push.py`.
   - **New Function**, then paste the contents of `conduit_push.py`.
3. Make sure the **Function ID is `conduit_push`**. Conduit looks for this id.
   Pasting fills it in from the title; Import From Link leaves it empty, so type
   it. Fill in the description if it is empty.
4. Save. New functions start switched off, so **switch it on** in the
   Functions list.

To update by hand, open the function, replace its code with the new file, and
save. Subscriptions are kept.

## Settings (valves)

Open the function's gear icon in **Admin Panel → Functions**.

| Valve | Default | Meaning |
|---|---|---|
| `allow_private_endpoints` | off | Send to endpoints on private, local or loopback addresses. Leave off unless a user runs a UnifiedPush distributor on your network. |
| `extra_allowed_hosts` | empty | Comma-separated host names that skip the private-address check, such as `ntfy.home.arpa`. Safer than allowing every private address. |
| `max_subscriptions_per_user` | 10 | How many devices each user can register. The most recently seen ones are kept. |
| `timeout_s` | 5 | Seconds to wait for each push endpoint. |
| `max_channel_recipients` | 500 | The most people one channel message notifies. 0 turns channel notifications off. |

There is also a fixed limit, so that a burst can't exhaust your server: at most
1000 notifications wait at once in each Open WebUI process. (One channel
message, or one reply to several devices, counts as one.) It works like this
from version 1.5.2 of the function; before, everything shared it alike. At the
limit the next
reply, channel message or calendar alert is dropped, and the function logs
`conduit push: too many notifications in flight, dropped one`. Scheduled tasks
may take only half of it, and go to each person one run at a time; a task whose
owner has no device subscribed to it takes nothing. A calendar alert that is
tried again keeps its place until it is done, but at most 500 are at that at
once (version 1.5.3). A device's test may go past
the limit, up to 2000, and doesn't wait behind other notifications.

Endpoints must be `https`. Unless allowed above, each endpoint must pass Open
WebUI's own URL check (the one it uses for web fetches, which applies
`WEB_FETCH_FILTER_LIST`), and every address its host resolves to must be
public. The function enforces that second rule itself, so it holds even when
`ENABLE_LOCAL_WEB_FETCH` is on. It checks again on the addresses each
connection actually uses, so a DNS change can't point an endpoint at an
internal address. Through a proxy (`HTTPS_PROXY`), that second check covers
only the connection to your proxy, which may be on a private address; the
proxy resolves the endpoint itself. A host your server can't resolve at all,
for example because only the proxy can, shows as `blocked`; list it in
`extra_allowed_hosts`.

## Turning it on for users

Nothing else is needed on the server. Each user opens Conduit's notification
settings and turns on push notifications. Conduit then, for that user and
device:

1. registers the device's encrypted endpoint in this function's user valves,
2. sends a test notification through your server, and
3. shows "On" when the test arrives, or the delivery error if it doesn't.

A user who isn't an admin sees "Needs admin setup" until the function is
installed and switched on, with a link they can send to you.

The user valves also appear under **Controls → Valves → Functions** in Open
WebUI's chat view. They are managed by Conduit; users shouldn't edit them there.

## Troubleshooting

Conduit shows the status this function recorded for each device. The function
records it, and removes subscriptions that are dead, under a short lock on the
user's database row. If your Open WebUI doesn't allow that lock, the function
logs one warning, `conduit push: delivery status is not being saved: this Open
WebUI did not allow the locked write of user valves (<error type>)`, and
records nothing. It never writes without the lock, so Conduit shows no reason
for a failed test, and a subscription answered with 404 or 410 isn't removed:
the function keeps sending to it until 30 days after that device last checked
in. A test push may also be sent a second time within its hour. Update Open
WebUI, or report the warning with the error type it names. A warning that `a
delivery status write failed` is a database error, such as a busy timeout. It
is logged once for each kind of error, and again if it comes back after writes
recover. The values are:

| Status | Meaning |
|---|---|
| `blocked` | The endpoint is on a private address, its host doesn't resolve, or Open WebUI's URL check rejected it. See `allow_private_endpoints` and `extra_allowed_hosts`. |
| `invalid` | The stored subscription is malformed. The function removes it, when it can take its lock (see above); Conduit registers the device again. |
| `gone` | The endpoint answered 404 or 410: the app was uninstalled or its push token changed. The function removes it, when it can take its lock (see above). |
| `timeout`, `network` | The endpoint couldn't be reached in `timeout_s` seconds, or for a test in 10 at most (15 in version 1.5.2). Check outbound HTTPS and proxies. A calendar alert is tried again (see below). |
| `rate_limited` | The endpoint answered 429, and kept doing so for a minute (10 seconds for a test, 15 in version 1.5.2) or asked for a longer wait than that. |
| `server_error`, `too_large`, `rejected` | The endpoint answered 5xx, 413 or another 4xx. Notifications are best effort and these aren't retried, except a calendar alert after 5xx (see below). |

The minute of trying again needs version 1.5.2 or newer; older ones drop a push
answered 429 at once. From the same version on, a device's status stays the one
its test ended with for an hour after that test. Of other notifications, only
`gone` is recorded over it.

From version 1.5.3 on, a calendar alert that ends in `server_error`, `timeout`,
`network` or `blocked` (which also stands for a host that doesn't resolve) is
tried again after 10 and 30 seconds, then 1, 2 and 4 minutes. It stops once one
gets through, or when the event begins, but not before a minute has passed since
the first try: an alert set for the start itself always leaves just after it. The status is recorded at the end. Open WebUI
announces each alert only once, so without this a short failure would lose it.
Waiting alerts are kept in memory only: a server restart loses them. Nothing
else is tried again this way.

If nothing arrives at all, check that the function is switched on and that its
id is `conduit_push`.

## Removing it

Delete the function in **Admin Panel → Functions**. Notifications stop
immediately. The subscriptions stay in user settings but are no longer used, and
Conduit shows "Needs admin setup" again.
