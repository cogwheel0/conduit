import 'package:conduit_core/conduit_core.dart';
import 'package:riverpod/misc.dart' show ProviderOrFamily;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart' show ChatRefusal;
import 'package:conduit_core/sync/refused_folder_changes.dart'
    show FolderRefusal;

/// Where `lib/core` declares the seams its host must fill.
///
/// A provider here is value-less whenever the core genuinely cannot guess —
/// there is no sensible default for "where do database files live". Where a
/// no-op *is* meaningful, the default is a named type
/// (`StaticAppLifecycle`) rather than a null, so the meaning is written down
/// once instead of re-derived at each call site. `lib/core` is being
/// extracted into `packages/conduit_core`, and anything it can reach for
/// directly — `path_provider`, `WidgetsBinding`, a keychain plugin — is
/// something the `conduitd` sidecar could not provide. Throwing at read time
/// makes a missing binding a loud startup failure instead of a subtly
/// different runtime.
///
/// `main.dart` binds the Flutter implementations from `lib/platform/`; the
/// daemon binds its own.

/// Opens per-server database files.
final databaseOpenerProvider = Provider<DatabaseOpenerPort>(
  (ref) => throw UnimplementedError(
    'databaseOpenerProvider must be overridden with a host implementation '
    '(FlutterDatabaseOpener in main.dart).',
  ),
);

/// Reports foreground/background transitions.
///
/// Unlike [databaseOpenerProvider] this one has a default, because "no
/// lifecycle" is a coherent answer: a headless daemon and a unit test are
/// both permanently foreground and never transition. Throwing instead would
/// force every test that happens to construct a socket or a sync engine to
/// bind a port it does not care about.
///
/// `main.dart` still overrides it with `FlutterAppLifecycle`; without that
/// the app would simply never pause background work.
final appLifecycleProvider = Provider<AppLifecyclePort>(
  (ref) => const StaticAppLifecycle(),
);

/// Runs CPU-bound work off the calling isolate.
///
/// Defaults to inline. Spawning an isolate is a host capability — Flutter's
/// `compute` needs the engine's entry point, the daemon uses `Isolate.run` —
/// and running inline is the correct behaviour where neither exists.
final workerPortProvider = Provider<WorkerPort>(
  (ref) => const InlineWorkerPort(),
);

/// Reads and writes the system clipboard.
///
/// Defaults to an always-empty clipboard: a prompt variable that cannot be
/// filled should render blank, not fail the send.
final clipboardPortProvider = Provider<ClipboardPort>(
  (ref) => const NullClipboardPort(),
);

/// Opens links in the platform browser.
///
/// Defaults to refusing every URL, which is the safe answer for a host with
/// no browser — model output contains links, and silently doing nothing beats
/// guessing at a handler.
final openExternalUrlProvider = Provider<OpenExternalUrlPort>(
  (ref) => const NullOpenExternalUrlPort(),
);

/// Cookies captured from an external sign-in surface.
///
/// Defaults to "no browser surface", which also gates the SSO and proxy
/// entry points off in the UI.
final cookieJarProvider = Provider<CookieJarPort>(
  (ref) => const NullCookieJarPort(),
);

/// Runs a sign-in page in the system browser, where passkeys work.
///
/// Defaults to "no system browser", which hides the browser sign-in entry
/// points. `main.dart` binds the Pigeon bridge on iOS and Android.
final browserAuthPortProvider = Provider<BrowserAuthPort>(
  (ref) => const NullBrowserAuthPort(),
);

/// Reports whether the device has any network interface.
///
/// Defaults to assuming one exists: without an OS signal the core falls back
/// on its own health probes and on request failures, which is how it behaved
/// before the port existed.
final connectivityPortProvider = Provider<ConnectivityPort>(
  (ref) => const AlwaysOnlineConnectivityPort(),
);

/// The device's own question before an app may show notifications. Defaults to
/// a device that can't tell, and is never asked.
final notificationPermissionPortProvider = Provider<NotificationPermissionPort>(
  (ref) => const NullNotificationPermissionPort(),
);

/// Schedules coalesced streaming flushes.
///
/// Unlike the ports above, this one does not default to a fixed value: it
/// reads whatever the host installed as [FlushScheduler.hostDefault]. Flush
/// timing is observable — a frame-scheduled flush lands inside the pump that
/// requested it, a microtask one lands before any pump at all — so a default
/// baked in here would quietly change streaming behaviour for every caller
/// that did not think to override it. `main.dart` and
/// `test/flutter_test_config.dart` both install the frame-callback version;
/// the daemon installs its own.
final flushSchedulerProvider = Provider<FlushScheduler>(
  (ref) => FlushScheduler.hostDefault,
);

/// Defers work out of the current build or frame.
///
/// Same shape as [flushSchedulerProvider] and for the same reason: whether
/// the callback lands after a frame or after a microtask is observable, so
/// the value comes from whatever the host installed rather than a default
/// baked in here.
final postFrameSchedulerProvider = Provider<PostFrameScheduler>(
  (ref) => PostFrameScheduler.hostDefault,
);

/// Extra providers a full sign-out must invalidate.
///
/// The core resets its own state directly, but it cannot name the app's
/// theme and locale providers: those resolve to `ThemeData` and `Locale`,
/// which is exactly why they live in the app rather than here. Naming them
/// anyway is what dragged the whole theme and localisation tree into the
/// core's dependency closure.
///
/// The host registers them instead. A host that registers nothing simply has
/// nothing extra to reset, which is true of the daemon.
final signOutResetTargetsProvider = Provider<List<ProviderOrFamily>>(
  (ref) => const <ProviderOrFamily>[],
);

/// Answers server-initiated questions and notices raised mid-stream.
///
/// Defaults to declining everything, which is what a surface with nobody in
/// front of it must do (see [NullUiRequestPort]). `main.dart` binds the
/// Flutter dialogs.
final uiRequestPortProvider = Provider<UiRequestPort>(
  (ref) => const NullUiRequestPort(),
);

/// Reads and replaces the location the app is showing.
///
/// Defaults to "no router", which leaves remapped routes alone. `main.dart`
/// binds the app's `GoRouter`.
final routeNavigatorProvider = Provider<RouteNavigatorPort>(
  (ref) => const NullRouteNavigator(),
);

/// Embedded userspace Tailscale (`tsnet`) runtime port.
///
/// Defaults to [UnavailableTailscaleRuntime] so unit tests and builds without
/// the native Go library degrade cleanly. `main.dart` and `conduitd` bind
/// `FfiTailscaleRuntime`.
final tailscaleRuntimePortProvider = Provider<TailscaleRuntimePort>(
  (ref) => const UnavailableTailscaleRuntime(),
);

/// The BCP-47 tag of the language the user picked in the app, or null when
/// the app follows the system language.
///
/// The chat pipeline sends it to Open WebUI as `{{USER_LANGUAGE}}`. The app
/// holds the selection as a Flutter `Locale`, which the core cannot name, so
/// the default reads the stored preference once. A host that lets the user
/// change language at runtime binds this to its own locale state, as
/// `main.dart` does.
final appLanguageTagProvider = Provider<String?>((ref) {
  final code = PreferencesStore.getString(PreferenceKeys.localeCode);
  if (code == null || code.isEmpty) return null;
  return code.replaceAll('_', '-');
});

/// Called once every notification of one scope is gone with its account: a
/// LibreChat account signed out of and removed (`librechat:<accountId>`).
/// The host drops those posted and any still being routed, as it does for
/// an Open WebUI account (`hostSignedOutProvider`).
final hostNotificationScopeEndedProvider = Provider<void Function(String)>(
  (ref) => (_) {},
);

/// Called with the title of a note the server refused to delete. The host says
/// so in its own words; the default says nothing.
final hostNoteDeleteRefusedProvider = Provider<void Function(String title)>(
  (ref) => (_) {},
);

/// Called with what a server refused of a folder. The host says so in its own
/// words, and offers the refused ones again; the default says nothing.
final hostFolderChangeRefusedProvider =
    Provider<void Function(FolderRefusal refusal)>((ref) => (_) {});

/// Called with what a server refused of a chat, the id its own database has for
/// the chat, and its title. The host says so in its own words; the default says
/// nothing.
final hostChatChangeRefusedProvider =
    Provider<void Function(ChatRefusal refusal, String chatId, String title)>(
      (ref) => (_, _, _) {},
    );
