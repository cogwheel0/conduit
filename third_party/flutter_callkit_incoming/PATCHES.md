# flutter_callkit_incoming 3.1.6, patched

A copy of
[`flutter_callkit_incoming` 3.1.6](https://pub.dev/packages/flutter_callkit_incoming/versions/3.1.6)
(hiennguyen92/flutter_callkit_incoming, MIT, see `LICENSE`), taken from its
pub.dev archive (sha256
`2d47db2e8d32d333e0352d37b0a4e643f606a54f8a541db17af7c42f18c58318`, the hash
`pubspec.lock` recorded for 3.1.6), with three changes.

## iOS: generic handles only

`ios/flutter_callkit_incoming/Classes/SwiftFlutterCallkitIncomingPlugin.swift`,
in `createConfiguration`:

```diff
-        configuration.supportedHandleTypes = [
-            CXHandle.HandleType.generic,
-            CXHandle.HandleType.emailAddress,
-            CXHandle.HandleType.phoneNumber
-        ]
+        configuration.supportedHandleTypes = [CXHandle.HandleType.generic]
```

iOS offers a CallKit provider that supports phone-number or email handles in
the call menu of every contact card. Conduit calls a model, with a generic
handle (`IOSParams.handleType: 'generic'`), so picking Conduit there only
opened the app (cogwheel0/conduit#590). Upstream registers all three types,
whatever `handleType` says.

Android's side of that is not patched. The plugin's self-managed `PhoneAccount`
(`InAppCallManager.registerPhoneAccount`) names no URI scheme, so
`PhoneAccount.Builder` gives it `tel`. The system dialer does not offer
self-managed accounts, though, so that is not clearly why Conduit showed up in
an Android call menu, and that report is unconfirmed.

## Android: a call Telecom ends reaches the app

`android/src/main/kotlin/com/hiennv/flutter_callkit_incoming/CallkitConnection.kt`:
`onDisconnect` and `onAbort` also call the new `broadcastEnded`, which sends the
`ACTION_CALL_ENDED` broadcast the notification's hang-up button sends. It does
not for a call off the list of active calls (below), which was ended already.
Whoever ends a call, `endCall` or Telecom, takes it off that list before the
broadcast, so that only one of them is told.

Upstream only closes the connection there, so the app went on with a call the
system had ended. Telecom does that when a phone call is answered while ours
still dials, since a dialing call cannot be held (cogwheel0/conduit#2127), and
when the user hangs up from a headset, a car or a watch.

`TelecomCallBridgeFlowTest` in `android/app` covers it.

## Android: a call that ended while it was starting

In `android/src/main/kotlin/com/hiennv/flutter_callkit_incoming/`, a call off
the plugin's list of active calls is over, also for what is still on its way:

- `startCall` puts the call on the list before its broadcast, and
  `CallkitIncomingBroadcastReceiver` does not start one that is off it by then.
  Upstream lists it last, and not at all when Android refuses the service its
  notification needs, after which the plugin cannot end it.
- `CallkitIncomingBroadcastReceiver` does not mark one connected that is off it.
  Upstream posts the ongoing notification then, which nothing takes down.
- `CallkitConnectionService.onCreateOutgoingConnection` refuses it. Upstream
  creates the connection, however late, and nothing ends it then.
- `CallkitNotificationService.stopService` does nothing while a start is on its
  way, and `onStartCommand` stops the service once it is in the foreground.
  Upstream stops it at once, for which Android ends the app.

`isCallActive` in `SharedPreferencesUtils.kt` asks that list
(cogwheel0/conduit#2131). `TelecomCallBridgeFlowTest` in `android/app` covers
it.

## Android: the list of calls stays out of the log

`removeCall` in `SharedPreferencesUtils.kt` no longer writes the list of calls
under way, with their names and handles, to the system log each time one ends.

## What was left out

`README.md`, `PUSHKIT.md`, `images/`, `example/` and `test/`. Everything
Conduit builds from is here unchanged apart from the changes above: `lib/`
(including the generated `*.g.dart` files the package ships, which the root
`.gitignore` lets through), `android/`, `ios/` and `pubspec.yaml`.

## Updating

If upstream stops registering phone-number and email handles for an app that
asks for generic ones, reports calls Telecom ends, and takes care of calls that
end while they start, delete this directory and depend on the published package
again. Otherwise copy the new version from its pub.dev archive and apply the
changes above.
