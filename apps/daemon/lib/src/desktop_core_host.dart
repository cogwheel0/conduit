import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/services/settings_service.dart'
    show AppSettingsHostDefaults;
import 'package:conduit_services/conduit_services.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;

import 'bootstrap.dart';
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
  // The chat's prompt card draws an MCP server's form.
  answersElicitation: true,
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
  final results = await Future.wait<Object?>(<Future<Object?>>[
    DaemonSecureStore.open(
      file: File(p.join(directories.paths.userData, 'secure_store.bin')),
      masterKey: base64.decode(config.masterKey),
    ),
    DaemonKeyValueStore.open(
      File(p.join(directories.paths.userData, 'preferences.json')),
    ),
    _openHiveBoxes(),
  ]);
  final secureStore = results[0]! as DaemonSecureStore;
  final preferences = results[1]! as DaemonKeyValueStore;
  final boxes = results[2]! as ({HiveBoxes value, List<Box<dynamic>> all});

  PreferencesStore.installLoader(() async => preferences);
  await PreferencesStore.ensureInitialized();

  final connectivity = DaemonConnectivity();
  connectivity.start();
  return CoreHostBindings(
    secureStore: secureStore,
    hiveBoxes: boxes.value,
    databaseOpener: DaemonDatabaseOpener(directories),
    worker: const DaemonWorkerPort(),
    connectivity: connectivity,
    reportNetwork: connectivity.report,
    close: () async {
      await connectivity.dispose();
      for (final box in boxes.all) {
        await box.close();
      }
    },
  );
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
