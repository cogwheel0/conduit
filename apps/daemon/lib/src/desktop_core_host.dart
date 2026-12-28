import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/proxy_sign_in_needed.dart'
    show proxySignInShownInPlaceProvider;
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart'
    show openWebUiLeftQuestionsProvider, openWebUiTextQuestionLimitProvider;
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/ffi_tailscale_runtime.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/share_staging_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart'
    show AppSettingsHostDefaults;
import 'package:conduit_services/conduit_services.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;

import 'bootstrap.dart';
import 'daemon_kept_files.dart';
import 'daemon_paths.dart';
import 'ports/connectivity.dart';
import 'ports/database_opener.dart';
import 'ports/key_value_store.dart';
import 'ports/secure_store.dart';

/// What the desktop decides about the core.
const CoreHostPolicy desktopCorePolicy = CoreHostPolicy(
  // A Mac always has a hardware keyboard: Enter sends until the user turns
  // Send with Enter off (mobile's default stays off). A Mac app asks for
  // notification permission the first time one would show, so
  // notifications start on (the phone asks when they are turned on, so its
  // default stays off).
  settingsDefaults: AppSettingsHostDefaults(
    sendOnEnter: true,
    notificationsEnabled: true,
  ),
  // The Mac's voices read aloud live, reporting each word, and the reading
  // moves from sentence to sentence (the phone renders clips).
  readAloudLiveDeviceSpeech: true,
);

/// The desktop's stores, under the user data directory the app chose: a
/// secure store keyed by the bootstrap's master key, `preferences.json`,
/// Hive, the account databases, and connectivity that polls the network
/// interfaces and takes the window's reports.
///
/// The lifecycle and the schedulers keep the core's defaults: a headless
/// sidecar has no lifecycle of its own, and `resumed` is the truth since it
/// only runs while the desktop app does; there is no frame to align work
/// with, so microtasks are the correct degenerate case.
Future<CoreHostBindings> openDesktopCoreHost({
  required BootstrapConfig config,
  required DaemonDirectories directories,
}) async {
  Hive.init(p.join(directories.paths.userData, 'hive'));
  final secureStoreFuture = _captureStartupOutcome(
    DaemonSecureStore.open(
      file: File(p.join(directories.paths.userData, 'secure_store.bin')),
      masterKey: base64.decode(config.masterKey),
    ),
  );
  final preferencesFuture = _captureStartupOutcome(
    DaemonKeyValueStore.open(
      File(p.join(directories.paths.userData, 'preferences.json')),
    ),
  );
  final boxesFuture = _captureStartupOutcome(_openHiveBoxes());

  final secureResult = await secureStoreFuture;
  final preferencesResult = await preferencesFuture;
  final boxesResult = await boxesFuture;

  // Preserve original error precedence so SecureStoreCorruptException always
  // surfaces (exit 77) even if another concurrent store open fails first.
  final firstError =
      secureResult.error ?? preferencesResult.error ?? boxesResult.error;
  if (firstError != null) {
    final openedBoxes = boxesResult.value;
    if (openedBoxes != null) {
      for (final box in openedBoxes.all) {
        try {
          if (box.isOpen) await box.close();
        } catch (_) {}
      }
    }
    final stackTrace = secureResult.error != null
        ? secureResult.stackTrace!
        : preferencesResult.error != null
        ? preferencesResult.stackTrace!
        : boxesResult.stackTrace!;
    Error.throwWithStackTrace(firstError, stackTrace);
  }
  final secureStore = secureResult.value!;
  final preferences = preferencesResult.value!;
  final boxes = boxesResult.value!;

  PreferencesStore.installLoader(() async => preferences);
  await PreferencesStore.ensureInitialized();

  ShareStagingPort.hostDefault = DaemonKeptFiles(directories);
  final connectivity = DaemonConnectivity();
  connectivity.start();
  final tailscaleRuntime = FfiTailscaleRuntime();
  return CoreHostBindings(
    secureStore: secureStore,
    hiveBoxes: boxes.value,
    databaseOpener: DaemonDatabaseOpener(directories),
    worker: const DaemonWorkerPort(),
    connectivity: connectivity,
    reportNetwork: connectivity.report,
    overrides: [
      // The Mac holds no push subscription: its Hermes turns are watched for
      // the devices subscribed on their profile, and a voice call's unwatched.
      ...hermesSessionWatchWithoutPush(),
      openWebUiLeftQuestionsProvider.overrideWithValue(false),
      openWebUiTextQuestionLimitProvider.overrideWithValue(
        UiRequestsService.promptLimit,
      ),
      // The window says it over the chats (`AuthSnapshot.proxyAsks`).
      proxySignInShownInPlaceProvider.overrideWithValue(true),
      // The folder the notes service records into.
      noteAudioUploadStoreProvider.overrideWithValue(
        NoteAudioUploadStore.withPaths(directories),
      ),
      tailscaleRuntimePortProvider.overrideWithValue(tailscaleRuntime),
      tailscaleCacheDirProvider.overrideWithValue(
        () async => directories.paths.cache,
      ),
    ],
    close: () async {
      tailscaleRuntime.dispose();
      await connectivity.dispose();
      for (final box in boxes.all) {
        await box.close();
      }
    },
  );
}

Future<({T? value, Object? error, StackTrace? stackTrace})>
_captureStartupOutcome<T>(Future<T> future) async {
  try {
    return (value: await future, error: null, stackTrace: null);
  } catch (error, stackTrace) {
    return (value: null, error: error, stackTrace: stackTrace);
  }
}

Future<({HiveBoxes value, List<Box<dynamic>> all})> _openHiveBoxes() async {
  final opened = await Future.wait<Box<dynamic>>(<Future<Box<dynamic>>>[
    Hive.openBox<dynamic>(HiveBoxNames.preferences),
    Hive.openBox<dynamic>(HiveBoxNames.caches),
    Hive.openBox<dynamic>(HiveBoxNames.attachmentQueue),
    Hive.openBox<dynamic>(HiveBoxNames.metadata),
  ]);
  return (
    value: HiveBoxes(
      preferences: opened[0],
      caches: opened[1],
      attachmentQueue: opened[2],
      metadata: opened[3],
    ),
    all: opened,
  );
}
