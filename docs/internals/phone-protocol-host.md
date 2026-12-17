# The phone's protocol host

[`InProcessProtocolHost`](../../packages/conduit_services/lib/src/in_process_host.dart)
runs the protocol's services inside the Flutter app, so a native screen in the
same process can use them over messages. It shares the app's root container
rather than starting a second core: two cores over the same databases and
Keychain would each sync, drain the outbox and own a socket, and race.

## What the app keeps, and what the host does not do

The host builds the services in shared mode
(`ProtocolHostPorts.sharesAppContainer`). The app's own listeners already run
over that container, so the host must not run them a second time:

- **Read-aloud, calls, Apple models and location** stay the app's. Their
  window bridges are not built, and their namespaces answer
  `rpc.unsupported` (`Capabilities.notOffered`).
- **Channel upkeep**: the app counts unread, applies mutes and reloads the
  list after a reconnect.
- **Alerts**: the app's notification router alerts for channel messages,
  answers from elsewhere and Open WebUI chats waiting on the user, with the
  push ledger it shares with the notification extension. The services
  announce none of `channels.posted`, `notifications.answered` and
  `notifications.waiting`, so a client cannot alert a second time.
- **The account-change reset**: the app's root listener resets the departing
  account's state, in its own order, however the switch started.

A new service that listens to the container must ask the same question: does
the app already do this?

## Stopping

`dispose()` stops in the order `conduitd` does: no new sessions or streams,
the sessions closed, `closeTransports()`, the byte streams ended, then the
services. It never disposes the container, and it does not call
`CoreRuntime.beginShutdown`: the app's core keeps running. The services close
the event bus last, so work still in flight after that tells no client.

## Backpressure

A platform channel has none, so each session counts the messages its client
has not yet acknowledged. Past the limit, an answer's `turn.delta` and
`turn.blocks` frames are held back, each replaced by the next for the same
answer (chat and `messageId`: a comparison streams several in one chat). Every
frame carries the whole state so far. Nothing else is ever held or dropped.

A held frame is refused before the bus numbers it (`EventBus.attach`'s
`EventGate`), so the client sees no gap in `seq`. A gap means "refetch" to a
client (the Mac's stores do), so dropping an already numbered frame would
trade a few stale frames for a refetch storm.

The rule that keeps this safe: a held frame is never sent after a newer state
for the same answer, by any path. Whatever else reaches the client for a chat
goes after what is held for it, whether published or sent straight to the
session (`sendTo`, as a catch-up does), which is why the gate is told of
direct sends as well as asked about published ones. A chat the client stops
watching is owed nothing held, and frames held under a chat's old id move to
its new one on `route.remap`. Catching up on acknowledgements, held frames go
only while the client has room; a chat's next event still takes everything
held for it first.

The count has to be exact for that. The JSON-RPC peer hands a message to the
transport a step after the bus delivers it, so an event is counted from the
moment the gate lets it through, and told from a reply where it is handed
over by how a notification begins.

A send the transport fails ends the session at once: the client would
otherwise read the next event or reply as if nothing were missing.
`InProcessSession.closed` tells the binding, the client reconnects, and the
new session catches up.

## Byte routes

The byte routes travel as frames (`ByteFrame`): a 12-byte header (stream,
kind, flags, reserved, length) and up to 64 KiB of payload. A chunk over
64 KiB is refused either way. Tunnels need a socket both ways and are refused
by path, without asking services the app keeps.

The calling contract, which a binding must follow, is on `receiveBytes` and
`sendBytes`:
- `receiveBytes` never waits on a route or on a send, so frames may be taken
  one at a time, each awaited before the next. Body chunks are taken as they
  come: every route reads its whole body, so holding the client back gains
  nothing.
- `sendBytes` may complete late, after frames the client sends meanwhile. The
  host waits on it only inside one stream's serving task, and sends that
  stream's next chunk once the client has taken the last.
- Every stream the host serves ends with exactly one `end` or `error` from the
  host. That frame is decided before it is handed to the transport, and from
  then the stream is finished: its number is free once the client has the
  frame, even while the client's answer to it is pending.
- A client's cancel takes effect at once: nothing more of the stream is sent,
  and its `error` comes when the serving task has let go. A route cannot be
  stopped once it is answering; it runs on and its answer is dropped, so a
  route that never finishes keeps its number busy (a client uses a fresh one).
- A frame the client fails to take ends that stream alone.
- A frame the host cannot take for a stream it can name (unreadable, a chunk
  after `end`, a second `open` on a live number) ends that stream with an
  `error` and no answer: a body that lost data never reaches a route as
  whole. A chunk for a stream already answered or failed is dropped, since the
  host told the client so.

**A stream's states.** A stream is *receiving* its body until the client's
`end`, then *answering* while the route runs and its answer is sent, and
*finished* once its last frame is decided. What reaches the host in each:

| | Receiving | Answering | Finished |
| --- | --- | --- | --- |
| chunk | taken | dropped if the host already said "stop sending"; after the client's `end`, ends it with `error` | not its: dropped, or the new stream's on that number |
| `end` | body complete | (already had it) | not its |
| cancel | ends it with `error`; the route reading its body fails | nothing more is sent; `error` once the serving task lets go | not its |
| unreadable frame naming it | ends it with `error` | ends it with `error` | not its |
| `open` on its number | ends it with `error`; no new stream | ends it with `error`; no new stream | a new stream |
| a send of it fails | — | ends it, with no last frame | touches nothing else |

Covered in `in_process_host_test`: the upload tests and the download test
(normal flow); "a chunk after the body ended", "an oversize chunk", "a second
open" and "an upload … cancelled" (receiving); "a download the client
abandons", "a cancel is taken at once" and "a byte frame the client cannot
take" (answering); and the "once its last frame is decided" group (finished:
a late cancel, an `open` on the number, a failed last frame, and the number
freed once).

**Chunk ownership.** A chunk a host hands a route is the route's: the host
never writes to its bytes again, so a route may keep it without copying. This
is the contract on `ByteRequest.read`, and `ProtocolByteRoutes._collect`
depends on it. The in-process host copies each frame's payload, because the
client may reuse its buffer. `conduitd` passes `dart:io`'s views of each socket
read, which it never rewrites.

## The Flutter binding

[`ProtocolChannelHost`](../../lib/platform/protocol_channel_host.dart) puts
the host on three platform channels, and only in a build with native screens
(below), on iOS. The call in `main.dart` is behind the const
`kNativeScreensBuilt`, so a build without them does not reach the host and
leaves it out.

- **Control** (standard codec): the client's `hello`, `open` and `close`; the
  host's `ready` (with the protocol version) and `closed`. Dart sends `ready`
  when it starts, again after a restart of the Dart side (a hot restart keeps
  Swift's handlers), and a client registers its handlers before it sends
  anything. A `hello` sent before Dart listens waits in the engine's buffer
  and is answered too, so a client may hear `ready` twice: its `start` names
  the binding, and a client opens once per start.
  An `open` is answered once the host has started, which may take a while
  the first time. Until then the session takes no messages, a `close` cancels
  the open (it is answered `closed`), and a second `open` of it is refused.
  A start that fails is answered `unavailable` (on a byte stream, as the
  `error` frame of the stream its `open` starts) and is not kept: the next
  `open` or byte stream tries again.
- **RPC** (strings): `<session>\n<message>` both ways, on one channel rather
  than one per session, so a message for a session that is gone is still
  answered (`closed`) instead of finding no handler. A session's name ends
  at the first newline, so `open` refuses a name with one.
- **Bytes** (binary): frames, each answered once taken.

Every send is answered: the reply is the acknowledgement the hold counts. A
reply that never comes from a handler arrives as `null`, which the binding
treats as a failed send, so the session ends and the client is told. A
client answers a message once it has handled it, not when it arrives: one
that answers at once and queues the work never looks behind, so nothing is
held and its queue grows instead. The Swift client,
[`HostConnection`](../../ios/ConduitProtocol/Sources/ConduitProtocol/HostConnection.swift),
answers after the message's events have been handed on on the main actor.
Its byte routes ([`ByteRouteClient`](../../ios/ConduitProtocol/Sources/ConduitProtocol/ByteRoutes.swift))
take `GET` only, keep each answer in memory up to the caller's limit (50 MiB
by default, the files route's own cap) and cancel past it, and use a stream
number once: one it cancelled stays taken until the host's last frame for it,
so a late frame never reaches a newer request. The frame format's cases are
`packages/conduit_services/test/fixtures/byte_frames.json`, run on both
sides.

**Which builds carry native screens.** One name, `CONDUIT_NATIVE_SCREENS`,
for both sides. The Dart side is `--dart-define=CONDUIT_NATIVE_SCREENS=true`
(the core's `kNativeScreensBuilt`). The Xcode side is the build setting of
that name: always `YES` in `ios/Flutter/Debug.xcconfig`, and in a release or
profile build only when `ios/Flutter/NativeScreens.xcconfig` is passed as
`XCODE_XCCONFIG_FILE`, as a TestFlight build is (`docs/BUILDING.md`). An App
Store build has neither, and must stay as it was before native screens: no
package code, the same size, the same start.

Xcode links a package product the Runner depends on in every configuration,
and hands the linker each package as one object, so even an unreferenced
package lands whole in the binary (4.9 MB of a release build for the
protocol alone). `ios/Flutter/Release.xcconfig`, which the Runner's Release
and Profile configurations use, therefore turns the setting into two: without
it each package's object is left out of the link
(`EXCLUDED_SOURCE_FILE_NAMES`), and with it the Swift condition
`CONDUIT_NATIVE_SCREENS` is on, which every Swift user of the packages in
`ios/Runner` is behind. The debug placeholder, and the measuring transcript
it opens, are behind `DEBUG` or `CONDUIT_PROFILE` (which `Release.xcconfig`
sets for the Profile configuration only) as well, so a TestFlight build
answers it `unavailable`, and the signposts and the wire meter record only
under them. Excluding an object does not stop
Xcode copying a package's resource bundle into the app, so the packages have
no resources: the strings are generated as Swift tables, not `.lproj` files.
What an App Store build does hold is the native-screen Pigeon call, which
answers `unavailable` there.

Xcode cannot read a Dart define, so the two sides are given separately, and
the Runner's first build phase
([`check_native_screens_build.sh`](../../tool/check_native_screens_build.sh))
refuses a release or profile build that has one without the other. The trap
it closes: an Xcode archive uses the defines the last `flutter build` left in
`Generated.xcconfig`, so archiving after a TestFlight build would carry the
Dart side without the Swift one. A debug build has the Swift side whether or
not the define is passed, so a plain `flutter run` passes. Before an upload
for review,
[`check_ios_build_has_no_native_screens.dart`](../../tool/check_ios_build_has_no_native_screens.dart)
refuses a build that holds native-screen code; the release workflow runs it
on its build.

**Where a screen is chosen.** Each native screen stands for a Flutter one,
which stays the default. The core decides
([`native_screen_choice.dart`](../../packages/conduit_core/lib/features/native_screens/native_screen_choice.dart)):
native screens are offered on an iPhone in a build with them, not on an
iPad, not to the iPhone app on a Mac, and not on Android; there a screen is
native once the person chose it, kept device-wide in
`PreferenceKeys.nativeScreens` by id (`nativeScreenEntries`, ids never
renamed). A build without them keeps that list and does not follow it. The
person chooses in Labs, a Settings page listed only where native screens are
offered. A call site asks `openSwitchableScreen`
([`native_screen_launch.dart`](../../lib/platform/native_screen_launch.dart)),
which opens the Flutter screen whenever the native one is not chosen or
cannot show, so a tap never ends in nothing; a widget that draws differently
for a native screen watches `nativeScreenChosenProvider`. The device's idiom
is asked of iOS the first time it matters, when Settings opens in a build
with native screens or for a screen the person chose, never at a launch
where nothing is chosen.

The first screen, Archived chats
([`ios/ConduitScreens`](../../ios/ConduitScreens)), stands for no Flutter
screen of its own: the archived chats are a section of the sidebar's Chats
list. With the native screen chosen, the section's row leads to it, and the
list leaves the archived chats out; where it cannot show, the row expands
them as before. Search keeps its own Archived group. The screens' models are
in that package, which a fake host tests on a Mac; the Runner only makes
them.

## Native screens over Flutter

Flutter opens a native screen with `NativeScreenHostApi.present`
([`native_screens.dart`](../../lib/platform/native_screens.dart)), naming the
screen and nothing else; the screen fetches what it shows over the host.
[`NativeScreenBridge`](../../ios/Runner/NativeScreenBridge.swift) pushes the
screen onto a navigation stack (`PushedScreenStack` in `ios/ConduitScreens`)
that the window's root lays over Flutter's live view. The stack's first page
is clear and has no bar, so the system's push, back button and interruptible
back swipe slide the screen over Flutter's page, and going back reveals that
page as it is. Flutter's view never leaves the window. UIKit fades or slides
the clear first page by its own rules, and Flutter's view takes the same
values in the same animation, so Flutter's page moves as a page under a push
does. Once back at its first page the stack is removed, and only then does
`present` complete, so Flutter acts on a screen already gone. A request is
refused (`unavailable`) while the chat page or the drawer is up, or anything is
presented over the window, since the stack would lie under it. While a screen
is pushed the drawer is refused and the chat page waits for it to go.

**The window's root.** In a build with native screens the window's root is
`WindowRootViewController`
([`ConduitSceneDelegate.swift`](../../ios/Runner/ConduitSceneDelegate.swift)),
a Swift view controller whose child is Flutter's, always attached, its view
filling the root's content view. The native screens are children too, never
presentations: the chat page lies over Flutter's view inside the content view,
a pushed screen's stack over the content view, and the drawer over everything,
moving the content view (Flutter's view and the page together). The bridges
reach the root through `NativeScreenRoot`, which `ios/ConduitScreens`
declares. A build without them keeps Flutter's controller as the root.
Nothing a person does should tell the two apart, and UIKit does not make that
free:

- UIKit presents from the root whichever controller is asked, a child
  included, and every child reports the root's presented controller as its
  own. So the app's sheets and the native screens' own pickers and alerts
  cover the whole window. A child that goes leaves what it presented up, so
  the chat page and the drawer close what they opened as they go (each
  presenting controller records it); the app's sheets stay. The bridges still
  get Flutter's own controller, and work in Flutter's own view
  (`ConduitBridgeHost.presentingViewController`).
- A key press or a touch a native screen leaves goes from it to the window,
  never to Flutter's page under it. What falls out of a full-screen
  presentation goes to its presenter, the root, which hands it to Flutter
  only while no native screen is up; Flutter's own responder chain passes
  the root by on its way out, so Flutter hears each once.
- The engine answers `SystemNavigator.pop` by dismissing from Flutter's
  controller unless that is the key window's root. As the root it did
  nothing on iOS; under the Swift root it can take away only what is
  presented over the window (an app sheet, or a picker the chat page opened,
  without telling its delegate), never a native screen. The framework sends
  one when VoiceOver's escape finds no route to pop.
- A plugin that replaces the window's root and later puts Flutter's
  controller back would leave Flutter outside the Swift root.
  `cupertino_native_better`'s tab bar as root does; the app does not use it.

A screen hands work back to Flutter as the answer to `present`, not through
a second router: "open this chat" or "share this chat" goes back, and
Flutter opens the chat as the sidebar's Chats list does, or shows its share
sheet for it. That list is `chats.list`'s: the account's chats (Open WebUI or
LibreChat) and the device's Direct and Apple ones, which it opens alike.
Hermes sessions are not in it. The core's `resolveHandedBackChat` decides.
While Hermes is the only backend there is no Chats list, so nothing opens (a
native screen shows that from `Capabilities.hermesOnly`). A chat in the list
Flutter has loaded opens at once. Any other, such as one past the loaded
page, a folder's, or another user's in a shared folder, is named as the
sidebar would hold it: from the row stored here, else as its account's chat.
Nothing is read in full until the open, which reads it once as it reads any
chat (this device's copy, else the account's server), so a shared folder's
chat is fetched once, as from the sidebar. A chat that is neither stored
here nor on the account's server any more (deleted, or left with another
account, while the screen was up) fails to open and says so, as any failed
open does; so does one not stored here while offline. One deleted only on
the server still opens from the copy stored here, as it does from the
sidebar, until a sync removes that copy. An on-device chat
not stored here does not open. Sharing reads nothing after, so a chat not
stored here is read in full before its sheet shows. If another chat is picked
or the router moves while a lookup waits, it is dropped without a word
(`present`'s `whereShown`).

Archived chats are listed only while the shared list includes them
(`chats.setArchivedVisible`), which is the sidebar's own choice too: the
screen includes them and leaves them in, so the chat it hands back is found
without a read, and the sidebar's call site puts its own choice back only
after `present` has returned, the chat opened or shared.

**Going somewhere underneath.** A notification tap, a share into the app, a
link or an intent may move Flutter's router while a screen covers it. The
screen would then hide where Flutter went, so `NativeScreens` follows the
router in a build with native screens and calls `NativeScreenHostApi.dismiss`
for every `go`, push or replace, a `go` to the page already shown included
(a notification opening another chat on the chat page), and for a location
the platform reports; not for a `restore`, which is the router redrawing its
pages (`routeChangeClosesNativeScreen`). The stack goes at once, without
the slide, since Flutter is moving to its new page under it, and `present`
answers `closed`; a chat already handed back still goes to Flutter. The screen itself moves no
route: what it hands back runs once it has gone. What reaches Flutter without
moving the router, such as a sheet over the page shown, does not take the
screen away.

Flutter's view stays in the window under a pushed screen, so its lifecycle
is the app's (`appLifecycleProvider`), going to the background and back
included. The chat page under a pushed screen does not count its chat as
shown (`NativeScreens.pushed`), so a message for it stays unread and alerts.

Under a pushed screen Flutter draws a frame only when its own page changes.
Once the host has sent a shown screen nothing for a second
(`NativeScreens.hostSent`), one frame is forced. The engine tells Dart it is
idle only after a frame, and that is when Dart collects before it must;
without it, the garbage of the screen's requests could stay until the screen
goes. The forced frame is drawn under the screen.

A build without native screens, a screen the build leaves out, and Android
answer `unavailable`.

**The drawer.** The native chat list is not a cover but a drawer
(`NativeDrawerHostApi`, [`native_drawer.dart`](../../lib/platform/native_drawer.dart),
`NativeDrawerController` in `ios/ConduitScreens`): a child of the window's
root, so Flutter's view stays in the window, drawing and in front, and no
forced frame is needed. Flutter keeps recognising the opening drag, from anywhere
on the page, as its own drawer does (`ResponsiveDrawerLayout` with an
`ExternalDrawer`): only Flutter knows which of its views own a sideways drag
(a code block, a table), and a touch Flutter owns cannot be handed to UIKit.
It streams each move (one `dragMoved`, an offset and the touch's time, which
iOS turns into a signpost of the lag) and the drawer settles on release; its
own pan, a tap on the page beside it and the escape gesture close it.
It moves as the sliding sidebar does, in either of Flutter's layouts: the page
is pushed aside, rounded, veiled and edged on Flutter's spring and thresholds,
with the settle tap. UIKit moves both the panel and the page (the root's
content view, which holds Flutter's view and the chat page, by its layer,
with the veil and edge drawn over it in the drawer) in one animation, so the two cannot drift apart as they would with Flutter's layout
pushing the page and UIKit following it a channel hop later; Flutter's
layout leaves its page where it is while the drawer is external, and sends
the corner radius and colours it would have used.
What it hands off is a call Flutter answers, not the answer to a `present`:
the drawer goes when the work is done or failed (Flutter's message is drawn
under it), and stays otherwise. Settings and Share are the exceptions, opened
once the drawer has gone, so their sheets rise over a page at rest. A router
move takes the drawer away by the pushed screen's rule.
The drawer's Archived panel pages archived chats into the shared list as the
Archived screen does, but Flutter keeps drawing under a drawer, and its sidebar's
Chats list, still built there, would set its own choice back on its next
frame, and the panel would set it again on the change: the drawer says while
the panel shows (`NativeDrawerFlutterApi.archivedShown`, false again once the
drawer has gone), and the sidebar leaves the list alone meanwhile and puts
its choice back after.
The drawer cannot see what Flutter shows, so Flutter tells it, as it opens
and again on each change while it is up (`NativeDrawerHostApi.update`): the
open chat, which it tints and never marks unread, the folder or destination
page shown, and the destinations the core's tab rule offers. Those open the
sliding sidebar's full pages in either layout, and leave the tab of
Flutter's sidebar, still built under the drawer, as it was: selecting it
would set a second list of that destination to work.
Hermes is not one of those rows but the switcher's other history, as in the
sliding sidebar. Which history shows is Flutter's
(`sidebarHistoryTabProvider`, kept in memory), so turning the native list
off leaves the sidebar on the same one: Flutter tells it with the rest, and
the switcher tells Flutter (`NativeDrawerFlutterApi.historySelected`),
keeping its own choice until Flutter reports it back, since a report sent
meanwhile would flip it for a moment. The Hermes list is read only once its
history shows: in this shared container `hermes.sessions` asks the gateway
again each time, as a pull to refresh does. What the services follow per
session, such as the Group Chats list (`hermes.rooms.list` re-reads it every
15 s), they follow until the session ends, and the phone's one session lasts
as long as the app: a screen that shows such a list says when it no longer
does (`hermes.rooms.unlist`).

**The chat page.** The native chat page is a third native screen
(`NativeChatPageHostApi`, [`native_chat_page.dart`](../../lib/platform/native_chat_page.dart),
`NativeChatPageController` in `ios/ConduitScreens`): a page that owns the
screen, a child of the window's root like the drawer, and showing the app's
own open chat. It is up while it is chosen, Flutter's chat page is the
router's top-most page (read from the router's delegate, which also hears
pops, where the route information does not) with its tickers on, and the
person has not stepped aside since the last chat opened. A navigation to the
chat page by the pushed screen's rule (`routeChangeOpensChatPage`) is how every way
into a chat ends, so it updates the page instead of closing it, and ends a
step aside; anything else moves the top-most page and the page goes. A
sheet, a dialog or a page Flutter shows over its chat page without the router
(one a native sheet's row hands off) does not move it, so the page watches
the root navigator and the chat's branch for those, goes while one is up and
comes back after.
Under it Flutter's chat page keeps its state, listeners and composer but
draws a plain page: inside `ChatPage`'s build the transcript is not built and
the rest is offstage, unfocusable and muted. It must be inside: muting the
page from outside would mute its own tickers, and the chat it shows would
stop counting as shown, so it would turn unread under the page that shows it.
What Flutter draws over its page (a snack bar, a dialog, the composer's
prompts and tray) is hidden under the native page, so a More item runs only
once the page has stepped aside, and a prompt or files in Flutter's composer
step it aside by themselves.
Read aloud on the page is the app's own speech, asked over Pigeon with the
answer's ids (the phone's host offers no `speech` namespace): Flutter reads
the text from its own transcript as its footer does, and tells the page which
answer reads, so a reading started on either page shows on both.
The page reads its transcript through the app's one client, and a session
holds one event subscription (the host keeps the last `events.subscribe`), so
the page's transcript owns it while the page is up: another screen that
subscribes then takes the page's live answers away.
The drawer pushes the page aside with Flutter's view. The page's own drag,
which UIKit gives a scroller inside the page first while that scroller can
still scroll that way, asks Flutter for the drawer (`NativeDrawer.dragStarted`,
so Flutter builds the request as for its own drag) and feeds the drawer its
moves once it arrives. Nothing presented over the window holds the page:
asked for under a sheet it lands under it, and asked to go it goes at once,
closing what it opened (its pickers, alerts and sheets), while the app's
sheets stay up over Flutter's page and still answer.
Gone is said by the bridge, not inferred: a full-screen presentation over the
window (the camera) takes the page out of the window for a while, and a
child is never dismissed. It is said once however the page ends, the scene
ending included, and so is the drawer's `closed()`.
While the native page or the drawer covers Flutter's page, a reply in another
chat takes the system notification, since Flutter's in-app banner would be
drawn under it; one in the chat the page shows stays quiet.

**No state restoration.** The app restores none of its own screens: after
iOS ends it in the background, a launch starts at the splash route. A native
screen saves nothing either, so it does not come back; the person returns to
wherever Flutter starts.

**One engine.** The window scene and CarPlay share the app's one engine, and
CarPlay may start it with no window. Nothing is built until a client opens a
session or a byte stream, and the app's one client
([`ProtocolProbeBridge`](../../ios/Runner/ProtocolProbeBridge.swift)) starts
only when the first native screen opens, which needs a window. So neither a
CarPlay-only launch nor a launch whose screens all stay Flutter's builds the
host.
