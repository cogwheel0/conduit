# Push notifications: what each party can see

Push notifications are optional and off until you turn them on. Each one is
encrypted on your own server, to a key that never leaves your device. This page
lists what every party in the path learns, and what it cannot learn.

```
your server ──▶ Conduit relay ──▶ Apple (APNs) / Google (FCM) ──▶ your device
your server ──▶ UnifiedPush distributor (Android, optional) ──▶ your device
```

## Your device

Your device holds the private key and auth secret for each account. They are in
the iOS Keychain (shared only with Conduit's notification extension) or in
Android storage encrypted with a Keystore key, and are never backed up or synced.
The device decrypts each push, decides whether to show it, and shows it.

## Your server (Open WebUI or Hermes)

Your server already has your chats. For push it also stores, per device, the
subscription:

- the relay endpoint
- the device's public key and auth secret
- a random device id, a label such as "iPhone", and when the device last checked in

Open WebUI keeps these in the Conduit Push function's user settings, which it
encrypts at rest only when the admin sets `ENABLE_VALVE_ENCRYPTION=true`.
Hermes keeps them in a file only its user can read. For Hermes, the app also
tells the plugin, each time it starts a turn, which session that turn is in (a
`watch`: a session id your server already has, kept for at most six hours), and
the plugin notifies for a session while it is watched, until Conduit ends the
watch early (`unwatch`). The Mac app sends the
same watch for the turns it starts, to the same server with the same key, though
it subscribes to nothing itself: the plugin notifies the phones subscribed to
that profile. Each turn of a voice call ends the chat's watch instead, so a
spoken reply doesn't also notify, while a reply already running as a watch ends
still does (from plugin 1.2.3, which keeps in memory, until each turn ends, which
sessions were watched as it began); with a plugin older than 1.2.0, which can't
end one, it still notifies while an earlier turn's watch lasts (at most six
hours). A chat that notifies without a watch (a desktop-mode chat on a
dashboard without a session authority) notifies during a call too. The watch is
what makes a session notify, not proof that Conduit started it: whoever holds a
Hermes profile's API server key can watch that profile's sessions (from plugin
1.2.1, not its messaging, CLI or cron ones), and
its replies then reach the devices subscribed to that profile. That key already
reads every one of those sessions in full. Hermes (as of commit `48e11bb`,
December 2026) checks each profile's routes against that profile's own key, so
a key opens every profile configured with that value: give each profile its own.
A sign-in to the Hermes dashboard is the install's owner: it can list,
subscribe, unsubscribe and test devices, and watch or unwatch sessions, on any
profile of that install, as Hermes's own dashboard can for their config and
skills. At that commit, Hermes answers `403` when Hermes Desktop's local sign-in,
a ticket issued for one profile, names another profile. People who must not
reach each other's devices need separate Hermes installs. The server encrypts each
notification, so it chooses what goes in it: a title and a preview of at most
200 characters. A notification that a chat is waiting for you carries only the
chat's title; the prompt itself never leaves your server. One that a scheduled
task failed carries only the task's name; the error stays on your server. A
calendar alert carries only the event's title and start; its description and
place stay on your server.

## The Conduit relay

The relay turns standard Web Push into APNs or FCM messages. It is open
source (`relay/`), it can be self-hosted, and it is stateless: no database, no
access logs, nothing written to disk.

| The relay sees | The relay never sees |
|---|---|
| The APNs or FCM token, sealed inside the endpoint URL and opened in memory for each push | Titles, previews, or any other content |
| Your server's IP address, and when it sends | Which account, chat or user a push is about |
| The size class of a push: 598, 1110 or 2134 bytes | The exact length of a message |
| Delivery hints: time-to-live and urgency | Your server's URL or name |
| A random 16-byte subscription id, and a 22-character topic hash keyed with the device's secret | Which chat or event a topic hash stands for |

Every subscription on one device, one per account or connection, carries the
same device token, and every push from one server comes from the same IP
address. So while it handles them, the relay could tell that two subscriptions
share a device or a server. It records neither link: a token is only opened in
memory for the push that carries it, and an IP address is kept only in its
rate-limit counter, below. When the app registers a subscription, the relay
also sees the device's IP address, under the same rule.

Rate-limit counters stay in memory until their limits have refilled, and are
dropped within a minute after that. For the IP addresses that send pushes or
register devices, that takes minutes. For an endpoint, whose counter is keyed
by a hash of it, the daily limit can keep the counter for up to a day after a
busy day of pushes.

Metrics are aggregate counts by provider and result, with no other labels. The
hosting provider in front of the relay sees the same connection metadata as any
web host.

An endpoint works like a password: anyone who has it can send pushes to that
device. They still cannot make Conduit show text they choose, because a push
that fails to decrypt is not displayed (or, until Apple grants filtering, shown
only as a silent generic notification). The relay also limits every endpoint
to 60 pushes a minute and 2,000 a day.

## Apple and Google

Apple (APNs) and Google (FCM) see the device token, timing, the encrypted
payload, and the generic fallback text "New notification". They cannot decrypt
the payload. On Android, FCM is only used by the Play build, and only once you
turn push on. The FOSS build has no Google code.

## UnifiedPush (Android)

If you choose a UnifiedPush distributor such as ntfy, your server posts the
encrypted payload straight to the distributor, and the Conduit relay is not
involved. The distributor sees the same things the relay would.

## Turning push off

Turning push off, signing out, or removing an account or Hermes connection
removes that device's subscription from the server and deletes its keys from
the device. If the server can't be reached at that moment, the keys are still
deleted, so nothing sent later can be read. The server stops sending to
subscriptions that haven't checked in for 30 days, and removes one as soon as a
push to it is refused as gone. On an Open WebUI where the push function can't
take its lock on the user's row, it removes nothing: a refused subscription is
sent to until 30 days after it last checked in.
