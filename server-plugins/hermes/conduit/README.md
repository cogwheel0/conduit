# Conduit push for Hermes Agent

A Hermes platform plugin that gives [Conduit](https://github.com/cogwheel0/conduit)
end-to-end encrypted push notifications. Hermes notifies every Conduit device
subscribed to this Hermes profile when:

- **a reply finishes**, or fails, in a chat started from Conduit;
- **such a chat waits for your answer** (an approval, a question, a password)
  and is still waiting ten seconds later, for devices that ask for it;
- **a cron job delivers** with `deliver: conduit`;
- **Conduit asks for a test push**, to check that delivery works.

Replies to chats started anywhere else (Telegram, Open WebUI, the CLI, other API
clients) never trigger a push, and cron runs only reach your phone through
`deliver: conduit`.

A chat counts as started from Conduit while Conduit watches its session: each
turn Conduit starts, on the phone or on the Mac, through the gateway's API
server or a dashboard, tells the plugin the session's id (a `watch`, at most six
hours). The Mac app subscribes to nothing itself: its watch makes a reply it
started notify the phones subscribed to this profile. Each turn of a voice call
ends the chat's watch instead (`unwatch`, below), so a call is quiet in a chat
watched by an earlier typed turn, and the next typed turn watches again. With a
plugin older than 1.2.0, which can't end a watch, such a call notifies like that
turn's replies. A reply that was already running as the watch ended, another
device's say, still notifies (1.2.3 and newer). A chat Conduit created over a dashboard without a session
authority (`hermes serve` on its own) is a `mobile` session and notifies even
without a watch, so a call there still notifies. Hermes Desktop's and the web
app's own chats, which Conduit doesn't watch, never notify. A desktop-mode chat
on a dashboard that runs inside `hermes gateway run` runs as a `local` session,
like Hermes Desktop's own, and only the watch tells it apart: it notifies with
version 1.1.1 or newer of this plugin and a Conduit app that watches
desktop-mode chats.

This repository is a read-only mirror of `server-plugins/hermes/conduit/` in the
Conduit repository. Changes and issues belong there.

## Privacy and security

- Each notification is a short JSON message (a title, a preview of at most 200
  characters, and ids). It is encrypted **on your Hermes server** to a key that
  only exists on your device, using Web Push message encryption (RFC 8291,
  `aes128gcm`), and padded to one of three fixed sizes. A notification that a
  chat is waiting for you carries only the chat's title: the prompt itself
  never leaves your server.
- The Conduit relay, Apple and Google only ever handle ciphertext. On Android
  with UnifiedPush, the relay is skipped altogether.
- Your Hermes server stores, per profile, in `conduit_push/` inside the Hermes
  home: each device's push endpoint, its public key and auth secret, a device
  label, and which notification kinds it wants (`subscriptions.json`), plus the
  sessions Conduit is currently waiting on (`watches.json`: session ids your
  server already has, each with an expiry). Both files are
  readable only by your user. A device that has not checked in for 30 days is
  dropped, and so is any device whose endpoint reports it is gone.
- Logs record only counts and error categories, never endpoints, keys or text.
- The plugin uses only `httpx` and `cryptography`, which already ship with
  Hermes. It runs no commands and adds no tools for the agent.
- **The agent can put text on your phone.** Registering `conduit` as a
  platform makes it a target for the agent's own `send_message` tool, and for
  cron jobs the agent creates. Whatever the agent writes there is pushed to
  every subscribed device. So anyone who can prompt this Hermes profile, on
  any platform it listens on (Telegram, Discord, a shared API key, ...), may
  be able to make text of their choosing appear on your lock screen. Such a
  message is titled "Hermes" instead of a job name. That label is a hint, not
  a guarantee: the agent can also write text that looks like a cron delivery,
  or create a real job. Treat these notifications like any other message from
  the agent, and enable this plugin only on profiles that just trusted people
  can prompt.

The protocol is documented in `docs/push/PROTOCOL.md` in the Conduit repository.

## Install

Hermes 0.21.2 or newer. Notifications that a chat is waiting for you need
Hermes 0.21.6 or newer; an older Hermes logs that it doesn't know those two
hooks and sends everything else as before.

### From Conduit (desktop mode)

When Conduit is connected to the Hermes desktop app or `hermes serve`, turning
on push notifications in Conduit offers to install this plugin in one tap. It
installs a pinned commit, enables it, and asks you to restart Hermes once:
plugin routes and hooks load when Hermes starts.

### From the command line

```sh
hermes plugins install cogwheel0/conduit-hermes-push --ref <40-character commit SHA> --enable
hermes gateway restart
```

- `--ref` pins one exact commit. Leave it out to install the latest version.
- For a named profile, put `-p <profile>` before the subcommand, for example
  `hermes -p work plugins install ...` and `hermes -p work gateway restart`.
  Each profile needs the plugin installed and enabled on its own.
- Hermes scans plugins before installing them. This one is expected to scan clean.
- If you use the desktop app or `hermes serve` instead of the gateway, restart
  that instead.

To remove it: `hermes plugins remove conduit`, then restart Hermes.

## Cron jobs

The plugin registers a delivery platform named `conduit` whose home channel is
`devices`, meaning every subscribed device. Set a job's delivery target to
`conduit` (in Conduit, the job editor's "Notify Me" switch does this), or list
it with others, for example `deliver: telegram,conduit`. No other setup is
needed.

The notification shows the job's name as its title and the start of its output
as the preview. Failure notices for a job go wherever its delivery (or
`failure_deliver`) target points, so they reach your devices too. A job set to
`deliver: all` also includes `conduit`. If the agent itself uses its message
tool to reach `conduit`, that arrives as a notification titled "Hermes" (see
[Privacy and security](#privacy-and-security)).

Cron delivery works with the gateway running, and without it: the desktop app
and `hermes serve` run cron themselves.

## How Conduit talks to the plugin

Conduit manages its subscription with small JSON requests
(`hello`, `subscribe`, `unsubscribe`, `list`, `watch`, `unwatch`, `test`):

- **Through the gateway API server:** `POST /api/platforms/conduit/events`
  (or `/p/<profile>/api/platforms/conduit/events` on a multi-profile gateway),
  authorized with the same bearer key as the rest of the API server. Keys shorter
  than 16 characters are refused.
- **Through the dashboard (desktop mode):** `POST /api/plugins/conduit/v1/events`
  and `GET /api/plugins/conduit/v1/hello`, behind the dashboard's own sign-in.

A reply, or a prompt waiting for an answer, in any session but a `mobile` one
is pushed only while Conduit holds a `watch` on that session (at most six
hours), or on one Hermes compressed it from (the plugin reads the session's
lineage from `state.db`, read-only), so other apps using the same server stay
quiet. Such a push names the watched session, the chat Conduit knows.

`{"op": "unwatch", "session_id": "…"}` (plugin 1.2.0 and newer) ends that watch,
and the watches on the sessions it was compressed from, which a reply in it
would otherwise still match. It answers `{"ok": true, "ended": <how many>}`, and
a session nobody watches is fine. When `state.db` can't be read to the end of
that lineage it ends nothing and answers `{"ok": false, "error":
"lineage_unavailable"}`. A reply is decided against the watches as its turn
ends, and a waiting prompt's first push against those as it comes due; from
version 1.2.3 on, the watches as that turn began count as well for both. So a
`watch` or an `unwatch` landing while that push waits to be sent doesn't change
it. A reply whose watch comes only after its turn ended is not pushed. From
version 1.2.1, a prompt still open that no watch covers as it comes due is
checked again for up to five seconds, and so is a watched reply while `state.db`
can't be read. A `mobile` session needs no watch, so an `unwatch` doesn't quiet
it. Older versions of the plugin answer `{"ok": false, "error": "unknown_op"}`.

From version 1.2.2, a waiting prompt whose push fails in passing (no answer, a
408, a 429 or a server error) is sent again to that device until it is accepted,
the prompt is answered or over, or 15 minutes have gone by since it opened. Each
new try asks again which devices still want this kind and, before each of them,
whether the session is still watched, so an `unwatch` ends these tries, unless
the watches can't be read or the reply that asks was already running as the watch
ended (1.2.3 and newer). What is left to send is kept in memory only. Replies
and cron deliveries are sent once.

The watch is what makes a session notify, not proof that Conduit started it.
Whoever holds this profile's API server key can watch any of this profile's
sessions of the kinds Conduit uses: an API server client's, Conduit's own, and
Hermes Desktop's, which Hermes stores like Conduit's desktop-mode chats. From
version 1.2.1, a `watch` on a messaging, CLI or cron session answers
`{"ok": false, "error": "invalid_session_id"}`, and such a session never
notifies. (While `state.db` can't be read, the `watch` is accepted, and the
session is checked again before anything is pushed.) Before 1.2.1, any session can be watched. A watched session's replies
(with their preview) and waiting prompts (title only) then reach the devices
subscribed to this profile. The same key
already reads every session of the profile in full over the API server. Each
profile keeps its own watches and subscriptions, and its turns read only its
own. In Hermes as of commit `48e11bb` (December 2026), a multi-profile gateway
checks each `/p/<profile>/` route against that profile's own `API_SERVER_KEY`
(from its `.env`) and the unprefixed routes against the default profile's, so a
key opens every profile whose `.env` holds that value. Give each profile its
own key to keep them apart. Hermes's API server docs say that before July 2026
the default profile's key also opened every `/p/<profile>/` route.

A dashboard sign-in reaches every profile. Hermes has one owner per install,
and everyone who signs in to its dashboard acts as that owner, so the
dashboard route takes `?profile=<name>` and runs any request (`list`,
`subscribe`, `unsubscribe`, `watch`, `unwatch`, `test`) on that profile, as
Hermes's own dashboard manages any profile's config and skills. Conduit uses
this to reach a named profile in desktop mode. Hermes Desktop's local sign-in
is the exception: in Hermes as of commit `48e11bb`, it is a one-use ticket
issued for one profile. Hermes answers `403` to a request carrying it whose
`profile` names another profile, before the plugin runs, and a request with no
`profile` runs in the ticket's own profile. People who must not reach each
other's devices need separate Hermes installs, not just separate profiles.
