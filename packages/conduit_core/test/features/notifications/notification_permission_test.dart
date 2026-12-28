import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/notifications/providers/notification_permission.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/chat_app.dart';

final class _Phone implements NotificationPermissionPort {
  NotificationPermission? answer = NotificationPermission.notAsked;

  /// What the person says once they are asked.
  NotificationPermission says = NotificationPermission.allowed;

  /// While set, something covers the page.
  Completer<bool>? covered;
  var asked = 0;
  final keyboardsDown = <bool>[];

  @override
  Future<NotificationPermission?> current() async => answer;

  @override
  Future<void> request() async {
    asked++;
    answer = says;
  }

  @override
  Future<bool> calm({required bool keyboardDown}) async {
    keyboardsDown.add(keyboardDown);
    return await covered?.future ?? true;
  }
}

/// Notifications as the web app turned them on for the account.
void main() {
  late _Phone phone;
  late FakeAppLifecycle lifecycle;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    phone = _Phone();
    lifecycle = FakeAppLifecycle();
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await lifecycle.dispose();
  });

  ProviderContainer start({bool on = true}) {
    final container = ProviderContainer(
      overrides: [
        notificationPermissionPortProvider.overrideWithValue(phone),
        appLifecycleProvider.overrideWithValue(lifecycle),
      ],
    );
    addTearDown(container.dispose);
    container.listen(notificationPermissionProvider, (_, _) {});
    final settings = container.read(appSettingsProvider.notifier);
    if (on) unawaited(settings.setNotificationsEnabled(true));
    return container;
  }

  NotificationPermissionAsker asker(ProviderContainer container) =>
      container.read(notificationPermissionProvider.notifier);
  NotificationPermission? known(ProviderContainer container) =>
      container.read(notificationPermissionProvider);

  for (final (what, keyboardDown, go) in [
    (
      'a message is sent',
      false,
      (NotificationPermissionAsker a) => a.messageSent(),
    ),
    (
      'a reminder is planned',
      true,
      (NotificationPermissionAsker a) => a.reminderPlanned(),
    ),
  ]) {
    test('the phone is asked once, as $what, and not before', () async {
      final container = start();
      await pumpEventQueue();
      check(phone.asked).equals(0);

      phone.says = NotificationPermission.refused;
      go(asker(container));
      go(asker(container));
      await pumpEventQueue();
      check(phone.asked).equals(1);
      check(phone.keyboardsDown).deepEquals([keyboardDown]);
      check(known(container)).equals(NotificationPermission.refused);

      go(asker(container));
      await pumpEventQueue();
      check(phone.asked).equals(1);
      // The account's switch is not the phone's.
      check(container.read(appSettingsProvider).notificationsEnabled).isTrue();
    });
  }

  test('nobody is asked for what would not be shown', () async {
    final off = start(on: false);
    asker(off).messageSent();
    await asker(off).pageOpened();
    final container = start();
    final settings = container.read(appSettingsProvider.notifier);
    await settings.setNotificationChatEnabled(false);
    asker(container).messageSent();
    await pumpEventQueue();
    await settings.setNotificationSystem(false);
    asker(container).reminderPlanned();
    await pumpEventQueue();
    check(phone.asked).equals(0);
  });

  test('a covered page is waited for; turned off or answered meanwhile, '
      'nothing is asked, and left covered, the next message asks', () async {
    final container = start();
    final settings = container.read(appSettingsProvider.notifier);
    phone.covered = Completer();
    asker(container).messageSent();
    await pumpEventQueue();
    check(phone.asked).equals(0);
    await settings.setNotificationsEnabled(false);
    phone.covered!.complete(true);
    await pumpEventQueue();
    check(phone.asked).equals(0);

    await settings.setNotificationsEnabled(true);
    phone.covered = Completer();
    asker(container).messageSent();
    await pumpEventQueue();
    phone.covered!.complete(false);
    await pumpEventQueue();
    check(phone.asked).equals(0);

    phone.covered = Completer();
    asker(container).messageSent();
    await pumpEventQueue();
    await asker(container).pageOpened();
    phone.covered!.complete(true);
    await pumpEventQueue();
    check(phone.asked).equals(1);
  });

  test('an app that closes meanwhile asks nothing', () async {
    final container = start();
    asker(container).messageSent();
    container.dispose();
    await pumpEventQueue();
    check(phone.asked).equals(0);
  });

  test('a phone that fails as it is asked changes nothing for who asked, and '
      'is asked again', () async {
    final container = start();
    phone.covered = Completer();
    asker(container).messageSent();
    await pumpEventQueue();
    phone.covered!.completeError(StateError('Synthetic'));
    await pumpEventQueue();
    check(phone.asked).equals(0);
    phone.covered = null;
    asker(container).messageSent();
    await pumpEventQueue();
    check(phone.asked).equals(1);
  });

  test('their page asks where nothing did before', () async {
    final container = start();
    await asker(container).pageOpened();
    check(phone.asked).equals(1);
    check(known(container)).equals(NotificationPermission.allowed);
    await asker(container).pageOpened();
    check(phone.asked).equals(1);
  });

  test('what is changed in the system\'s settings is known as the app is back '
      'in front', () async {
    phone.answer = NotificationPermission.allowed;
    final container = start();
    await asker(container).pageOpened();
    for (final answer in [
      NotificationPermission.refused,
      NotificationPermission.allowed,
    ]) {
      phone.answer = answer;
      lifecycle.emit(AppLifecyclePhase.paused);
      lifecycle.emit(AppLifecyclePhase.resumed);
      await pumpEventQueue();
      check(known(container)).equals(answer);
    }
    check(phone.asked).equals(0);
  });

  group('a message the person sends', () {
    late ChatApp app;
    late AppDatabase db;
    setUp(() async {
      final warns = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      db = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      app = ChatApp(
        db,
        device,
        ChatSyncClient(FakeOpenWebUiServer(nowEpochSeconds: () => 7000)),
        online: false,
        also: [notificationPermissionPortProvider.overrideWithValue(phone)],
      );
      addTearDown(() async {
        app.container.dispose();
        await db.close();
        await device.close();
        driftRuntimeOptions.dontWarnAboutMultipleDatabases = warns;
      });
      await app.container
          .read(appSettingsProvider.notifier)
          .setNotificationsEnabled(true);
    });

    test('asks', () async {
      await durableSend(app.container, 'Is the kettle on?', null);
      await pumpEventQueue();
      check(phone.asked).equals(1);
    });

    test('is sent, though its chat closes while it is being stored', () async {
      await durableSend(app.container, 'Is the kettle on?', null);
      final chatId = app.container.read(activeConversationProvider)!.id;
      final storing = Completer<void>();
      final held = app.container
          .read(chatLocksProvider)
          .runExclusive(chatId, () => storing.future);
      var committed = 0;
      final sending = durableSend(
        app.container,
        'And the lid?',
        null,
        onCommitted: () => committed++,
      );
      await pumpEventQueue();
      app.container.dispose();
      storing.complete();
      await held;
      await sending;
      check(committed).equals(1);
      final rows = await db.messagesDao.getForChat(chatId);
      check([
        for (final row in rows)
          if (row.role == 'user') row.content,
      ]).unorderedEquals(['Is the kettle on?', 'And the lid?']);
    });
  });
}
