import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/platform/flutter_app_lifecycle.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/conduit_core.dart'
    show AppLifecyclePhase, AppLifecyclePort;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show appLifecycleProvider;
import 'package:conduit_core/testing.dart' show FakeAppLifecycle;
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/knowledge_base.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit/core/providers/app_startup_providers.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart' show ApiAuthSnapshot;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/auth/auth_state.dart' show AuthStatus;
import 'package:conduit_core/features/calendar/calendar_reminder_scheduler.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart'
    show calendarAccessProvider;
import 'package:conduit/features/notifications/providers/notification_socket_listener.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/knowledge_cache_provider.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider;
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:drift/native.dart' show NativeDatabase;
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../support/fake_time.dart';

/// An answer that arrives later, for a value worked out from it.
final _arrivedProvider = NotifierProvider<_Arrived, bool>(_Arrived.new);

final class _Arrived extends Notifier<bool> {
  @override
  bool build() => false;

  void arrive() => state = true;
}

class _RemindersOn extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings(notificationSystem: true);
}

class _AccountInUse extends SettledActiveAccountId {
  @override
  String? build() => 'account-1';
}

class _CountingNotifications extends Fake implements LocalNotificationService {
  int looked = 0;

  @override
  Stream<NotificationTap> get taps => const Stream.empty();

  @override
  Future<void> initialize() async {}

  @override
  Future<NotificationTap?> launchTap() async => null;

  @override
  Future<List<ScheduledCalendarReminder>> scheduledCalendarReminders() async {
    looked++;
    return const [];
  }
}

Future<void> _flushMicrotasks([int count = 1]) async {
  for (var i = 0; i < count; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _waitForFileDeletion(File file) async {
  final deadline = DateTime.now().add(const Duration(seconds: 1));
  while (await file.exists() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

const _testServer = ServerConfig(
  id: 'test-server',
  name: 'Test Server',
  url: 'https://example.com',
);

typedef _AuthOwnerSignal = ({String? token, AuthNavigationState navigation});

final _authOwnerSignalProvider =
    NotifierProvider<_AuthOwnerSignalNotifier, _AuthOwnerSignal>(
      _AuthOwnerSignalNotifier.new,
    );

final class _AuthOwnerSignalNotifier extends Notifier<_AuthOwnerSignal> {
  @override
  _AuthOwnerSignal build() =>
      (token: 'test-token', navigation: AuthNavigationState.authenticated);

  void signOut() {
    state = (token: null, navigation: AuthNavigationState.needsLogin);
  }

  void signIn({String token = 'replacement-token'}) {
    state = (token: token, navigation: AuthNavigationState.authenticated);
  }

  void beginSameSessionRevalidation() {
    state = (token: state.token, navigation: AuthNavigationState.loading);
  }
}

class _Client extends Notifier<ApiService> {
  @override
  ApiService build() => _KnowledgeCleanupApi();

  void replace() => state = _KnowledgeCleanupApi();
}

class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

class _CertifiedDatabaseServer
    extends OpenWebUiCertifiedDatabaseServerNotifier {
  @override
  String? build() => _testServer.id;
}

Future<ProviderContainer> _createAuthenticatedWarmupContainer({
  Override? authNavigationOverride,
  Override? apiOverride,
  Override? conversationsOverride,
  Override? foldersOverride,
  AppLifecyclePort? lifecycle,
  List<Override> extraOverrides = const <Override>[],
}) async {
  final container = ProviderContainer(
    overrides: [
      if (lifecycle != null) appLifecycleProvider.overrideWithValue(lifecycle),
      authNavigationOverride ??
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
      isOnlineProvider.overrideWithValue(true),
      authTokenProvider3.overrideWithValue('test-token'),
      openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
      openWebUiCertifiedDatabaseServerProvider.overrideWith(
        _CertifiedDatabaseServer.new,
      ),
      activeServerProvider.overrideWith((ref) async => _testServer),
      // No active server DB in these warmup-focused tests: keep the sync
      // engine / remap-route consumer inert so building AppStartupFlow does
      // not reach the (unimplemented) hiveBoxesProvider via appDatabase.
      appDatabaseProvider.overrideWithValue(null),
      apiOverride ?? apiServiceProvider.overrideWithValue(_StubApiService()),
      connectivityServiceProvider.overrideWithValue(_FakeConnectivityService()),
      conversationsOverride ??
          conversationsProvider.overrideWith(_RecordingWarmupConversations.new),
      foldersOverride ??
          foldersProvider.overrideWith(_RecordingWarmupFolders.new),
      ...extraOverrides,
    ],
  );
  addTearDown(container.dispose);
  await container.read(activeServerProvider.future);
  await container.read(conversationsProvider.future);
  return container;
}

typedef _WarmupNotifiers = ({
  _RecordingWarmupConversations conversations,
  _TrackingWarmupFolders folders,
});

_WarmupNotifiers _readWarmupNotifiers(ProviderContainer container) {
  return (
    conversations: container.read(
      conversationsProvider.notifier,
    ) as _RecordingWarmupConversations,
    folders: container.read(foldersProvider.notifier) as _TrackingWarmupFolders,
  );
}

void _expectForcedWarmup(
  _RecordingWarmupConversations conversations,
  _TrackingWarmupFolders folders, {
  required int warmIfNeededCalls,
}) {
  expect(conversations.refreshCalls, 1);
  expect(conversations.lastForceFresh, isTrue);
  expect(conversations.lastIncludeFolders, isFalse);
  expect(folders.warmIfNeededCalls, warmIfNeededCalls);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('startup queue requests a frame for ready delayed work', () async {
    void Function(Duration)? postFrameCallback;
    var ensureVisualUpdateCalls = 0;
    var runCalls = 0;

    debugScheduleReadyStartupQueueTaskForTesting(
      onEnsureVisualUpdate: () {
        ensureVisualUpdateCalls += 1;
      },
      onAddPostFrameCallback: (callback) {
        postFrameCallback = callback;
      },
      run: () {
        runCalls += 1;
      },
    );

    expect(ensureVisualUpdateCalls, 1);
    expect(postFrameCallback, isNotNull);
    expect(runCalls, 0);

    postFrameCallback!(Duration.zero);
    await _flushMicrotasks(2);

    expect(runCalls, 1);
  });

  testWidgets('the start takes the link the system opened the app with, and '
      'those that come later', (tester) async {
    const channel = MethodChannel('conduit/links');
    final messenger = tester.binding.defaultBinaryMessenger;
    var taken = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'takeLink') taken++;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final container = await _createAuthenticatedWarmupContainer(
      authNavigationOverride: authNavigationStateProvider.overrideWithValue(
        AuthNavigationState.needsLogin,
      ),
    );
    container.read(appStartupFlowProvider.notifier).activateForTesting();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    check(taken).equals(1);

    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('linkWaiting')),
      (_) {},
    );
    check(taken).equals(2);
    container.dispose();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('the start clears what is unsent for Hermes connections that are '
      'gone', (tester) async {
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore(<String, Object?>{
        PreferenceKeys.hermesConnections: HermesConnectionsDocument(
          connections: const [],
        ).encode(),
      }),
    );
    addTearDown(PreferencesStore.debugReset);
    const gone = 'new:hermes:0f0f:';
    final (device, container) = (await tester.runAsync(() async {
      final device = AppDatabase(NativeDatabase.memory());
      await device.composerDraftsDao.saveDraft(
        scope: gone,
        chatId: '',
        content: 'Half a thought',
        updatedAt: 1,
      );
      final container = await _createAuthenticatedWarmupContainer(
        authNavigationOverride: authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.needsLogin,
        ),
        extraOverrides: [directLocalDatabaseProvider.overrideWithValue(device)],
      );
      return (device, container);
    }))!;

    await tester.runAsync(() async {
      container.read(appStartupFlowProvider.notifier).activateForTesting();
      await pumpEventQueue();
      // It looks there first, and then takes its turn.
      await device.composerDraftsDao.hermesIdentities();
      await pumpEventQueue();
      // In turn with the changes of connections, so this one is after it.
      await container.read(hermesConfigProvider.notifier).setEnabled(false);
      check(await device.composerDraftsDao.readDraft(gone, '')).isNull();
      container.dispose();
      await device.close();
    });
    await tester.pump(const Duration(seconds: 1));
  });

  test('auth owner loss clears attachments through owned cleanup', () async {
    final stagingDirectory = Directory(
      '${Directory.systemTemp.path}/conduit-native-paste',
    );
    await stagingDirectory.create();
    final image = File(
      '${stagingDirectory.path}/'
      '123e4567-e89b-12d3-a456-426614174110-paste.png',
    );
    await image.writeAsBytes([1]);
    addTearDown(() async {
      if (await image.exists()) await image.delete();
    });

    final container = ProviderContainer(
      overrides: [
        authTokenProvider3.overrideWith(
          (ref) => ref.watch(_authOwnerSignalProvider).token,
        ),
        authNavigationStateProvider.overrideWith(
          (ref) => ref.watch(_authOwnerSignalProvider).navigation,
        ),
        isAuthLoadingProvider2.overrideWithValue(false),
        openWebUiAccountStorageIsolationProvider.overrideWith(
          _NoopAccountStorageIsolation.new,
        ),
        selectedModelProvider.overrideWith(_NullSelectedModel.new),
        apiServiceProvider.overrideWithValue(null),
        appDatabaseProvider.overrideWithValue(null),
        mediaUploadControllerProvider.overrideWith(_FollowedUploads.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: image, displayName: 'paste.png'),
    ]);
    container
        .read(contextAttachmentsProvider.notifier)
        .addWeb(
          displayName: 'Departing account context',
          content: 'private',
          url: 'https://example.com/private',
        );
    // Both wait with the new chat while another one is open.
    final open = Conversation(
      id: 'direct-local:open',
      title: 'Open',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    container.read(draftBoxesProvider).opening(open);
    container.read(activeConversationProvider.notifier).set(open);
    check(container.read(contextAttachmentsProvider)).isEmpty();
    container.read(userScopedProviderCleanupProvider);

    container.read(_authOwnerSignalProvider.notifier).signOut();
    await _flushMicrotasks(2);
    check(container.read(authTokenProvider3)).isNull();
    check(container.read(authNavigationStateProvider))
        .equals(AuthNavigationState.needsLogin);

    final uploads =
        container.read(mediaUploadControllerProvider) as _FollowedUploads;
    await uploads.retired.future;

    check(container.read(attachedFilesProvider)).isEmpty();
    check(container.read(attachedFilesProvider.notifier).everywhere).isEmpty();
    check(container.read(contextAttachmentsProvider)).isEmpty();
    check(container.read(contextAttachmentsProvider.notifier).everywhere)
        .isEmpty();
    check(await image.exists()).isFalse();
    check(uploads.debugTrackedPathGenerationCount).equals(0);
  });

  test('auth owner loss clears every knowledge cache scope', () async {
    KnowledgeCacheManager().clear();
    addTearDown(() => KnowledgeCacheManager().clear());
    final api = _KnowledgeCleanupApi();
    final container = ProviderContainer(
      overrides: [
        authTokenProvider3.overrideWith(
          (ref) => ref.watch(_authOwnerSignalProvider).token,
        ),
        authNavigationStateProvider.overrideWith(
          (ref) => ref.watch(_authOwnerSignalProvider).navigation,
        ),
        isAuthLoadingProvider2.overrideWithValue(false),
        openWebUiAccountStorageIsolationProvider.overrideWith(
          _NoopAccountStorageIsolation.new,
        ),
        selectedModelProvider.overrideWith(_NullSelectedModel.new),
        apiServiceProvider.overrideWithValue(api),
        appDatabaseProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    container.read(userScopedProviderCleanupProvider);
    await container.read(knowledgeCacheProvider.notifier).ensureBases();
    check(KnowledgeCacheManager().stats()['scopes']).equals(1);

    container.read(_authOwnerSignalProvider.notifier).signOut();
    for (var attempt = 0; attempt < 50; attempt++) {
      if (KnowledgeCacheManager().stats()['scopes'] == 0) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    check(container.read(knowledgeCacheProvider).bases).isEmpty();
    check(KnowledgeCacheManager().stats()['scopes']).equals(0);
  });

  test('signing out reaches the knowledge cache once in a refresh, due for a '
      'new value already', () async {
    final client = NotifierProvider<_Client, ApiService>(_Client.new);
    final container = ProviderContainer(
      overrides: [
        authTokenProvider3.overrideWith(
          (ref) => ref.watch(_authOwnerSignalProvider).token,
        ),
        authNavigationStateProvider.overrideWith(
          (ref) => ref.watch(_authOwnerSignalProvider).navigation,
        ),
        isAuthLoadingProvider2.overrideWithValue(false),
        openWebUiAccountStorageIsolationProvider.overrideWith(
          _NoopAccountStorageIsolation.new,
        ),
        selectedModelProvider.overrideWith(_NullSelectedModel.new),
        apiServiceProvider.overrideWith((ref) => ref.watch(client)),
        appDatabaseProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(userScopedProviderCleanupProvider, (_, _) {})
      ..listen(knowledgeCacheProvider, (_, _) {});
    await pumpEventQueue();

    final signal = container.read(_authOwnerSignalProvider.notifier);
    for (final token in ['second-token', 'third-token']) {
      container.read(client.notifier).replace();
      signal.signOut();
      await pumpEventQueue();
      signal.signIn(token: token);
      await pumpEventQueue();
      // Still refreshed without being read.
      check(container.read(authTokenProvider3)).equals(token);
    }
  });

  test(
    'switching accounts mid-selection does not leave the chat loading',
    () async {
      final summary = withChatStorageProvenance(
        _conversation('pending-chat'),
        ChatStorageKind.directLocal,
      );
      final container = ProviderContainer(
        overrides: [
          authTokenProvider3.overrideWithValue('test-token'),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          isAuthLoadingProvider2.overrideWithValue(false),
          settledActiveAccountIdProvider.overrideWith(_SettledAccount.new),
          openWebUiAccountStorageIsolationProvider.overrideWith(
            _NoopAccountStorageIsolation.new,
          ),
          selectedModelProvider.overrideWith(_NullSelectedModel.new),
          apiServiceProvider.overrideWithValue(null),
          appDatabaseProvider.overrideWithValue(null),
          loadConversationProvider(
            conversationScopedId(summary),
          ).overrideWith((ref) => Completer<Conversation>().future),
        ],
      );
      addTearDown(container.dispose);
      container.read(userScopedProviderCleanupProvider);

      final selection = container
          .read(conversationSelectionProvider.notifier)
          .select(summary);
      await _flushMicrotasks(2);
      check(container.read(isLoadingConversationProvider)).isTrue();

      (container.read(settledActiveAccountIdProvider.notifier)
              as _SettledAccount)
          .settle('b');
      check(
        (await selection).disposition,
      ).equals(ConversationSelectionDisposition.canceled);

      check(container.read(isLoadingConversationProvider)).isFalse();
    },
  );

  test(
    'same-token reauthentication retires only departing attachment owners',
    () async {
      final stagingDirectory = Directory(
        '${Directory.systemTemp.path}/conduit-native-paste',
      );
      await stagingDirectory.create();
      final oldImage = File(
        '${stagingDirectory.path}/'
        '123e4567-e89b-12d3-a456-426614174111-old.png',
      );
      final replacementImage = File(
        '${stagingDirectory.path}/'
        '123e4567-e89b-12d3-a456-426614174112-new.png',
      );
      await oldImage.writeAsBytes([1]);
      await replacementImage.writeAsBytes([2]);
      addTearDown(() async {
        if (await oldImage.exists()) await oldImage.delete();
        if (await replacementImage.exists()) await replacementImage.delete();
      });

      final container = ProviderContainer(
        overrides: [
          authTokenProvider3.overrideWith(
            (ref) => ref.watch(_authOwnerSignalProvider).token,
          ),
          authNavigationStateProvider.overrideWith(
            (ref) => ref.watch(_authOwnerSignalProvider).navigation,
          ),
          isAuthLoadingProvider2.overrideWithValue(false),
          openWebUiAccountStorageIsolationProvider.overrideWith(
            _NoopAccountStorageIsolation.new,
          ),
          selectedModelProvider.overrideWith(_NullSelectedModel.new),
          apiServiceProvider.overrideWithValue(null),
          appDatabaseProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      container.read(attachedFilesProvider.notifier).addFiles([
        LocalAttachment(file: oldImage, displayName: 'old.png'),
      ]);
      container.read(userScopedProviderCleanupProvider);

      final authOwner = container.read(_authOwnerSignalProvider.notifier);
      authOwner.signOut();
      await _flushMicrotasks();
      check(container.read(authTokenProvider3)).isNull();
      check(container.read(authNavigationStateProvider))
          .equals(AuthNavigationState.needsLogin);
      authOwner.signIn(token: 'test-token');
      container.read(attachedFilesProvider.notifier).addFiles([
        LocalAttachment(file: replacementImage, displayName: 'new.png'),
      ]);

      for (var attempt = 0; attempt < 50; attempt++) {
        final attachments = container.read(attachedFilesProvider);
        if (attachments.length == 1 &&
            attachments.single.file.path == replacementImage.path &&
            !await oldImage.exists()) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      final attachments = container.read(attachedFilesProvider);
      check(attachments).length.equals(1);
      check(attachments.single.file.path).equals(replacementImage.path);
      check(await oldImage.exists()).isFalse();
      check(await replacementImage.exists()).isTrue();
    },
  );

  test(
    'same-token navigation revalidation preserves composer attachments',
    () async {
      final stagingDirectory = Directory(
        '${Directory.systemTemp.path}/conduit-native-paste',
      );
      await stagingDirectory.create();
      final image = File(
        '${stagingDirectory.path}/'
        '123e4567-e89b-12d3-a456-426614174116-revalidation.png',
      );
      await image.writeAsBytes([1]);
      addTearDown(() async {
        if (await image.exists()) await image.delete();
      });

      final container = ProviderContainer(
        overrides: [
          authTokenProvider3.overrideWith(
            (ref) => ref.watch(_authOwnerSignalProvider).token,
          ),
          authNavigationStateProvider.overrideWith(
            (ref) => ref.watch(_authOwnerSignalProvider).navigation,
          ),
          isAuthLoadingProvider2.overrideWith(
            (ref) =>
                ref.watch(_authOwnerSignalProvider).navigation ==
                AuthNavigationState.loading,
          ),
          openWebUiAccountStorageIsolationProvider.overrideWith(
            _NoopAccountStorageIsolation.new,
          ),
          selectedModelProvider.overrideWith(_NullSelectedModel.new),
          apiServiceProvider.overrideWithValue(null),
          appDatabaseProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      container.read(attachedFilesProvider.notifier).addFiles([
        LocalAttachment(file: image, displayName: 'revalidation.png'),
      ]);
      container.read(userScopedProviderCleanupProvider);

      check(container.read(isAuthLoadingProvider2)).isFalse();

      container
          .read(_authOwnerSignalProvider.notifier)
          .beginSameSessionRevalidation();
      check(container.read(isAuthLoadingProvider2)).isTrue();
      await Future<void>.delayed(const Duration(milliseconds: 120));

      check(container.read(authTokenProvider3)).equals('test-token');
      check(container.read(attachedFilesProvider)).length.equals(1);
      check(await image.readAsBytes()).deepEquals([1]);
    },
  );

  test(
    'reauthentication during slow attachment cleanup preserves new providers',
    () async {
      final stagingDirectory = Directory(
        '${Directory.systemTemp.path}/conduit-native-paste',
      );
      await stagingDirectory.create();
      final oldImage = File(
        '${stagingDirectory.path}/'
        '123e4567-e89b-12d3-a456-426614174117-old.png',
      );
      await oldImage.writeAsBytes([1]);
      addTearDown(() async {
        if (await oldImage.exists()) await oldImage.delete();
      });
      final cleanupStarted = Completer<void>();
      final releaseCleanup = Completer<void>();

      final container = ProviderContainer(
        overrides: [
          authTokenProvider3.overrideWith(
            (ref) => ref.watch(_authOwnerSignalProvider).token,
          ),
          authNavigationStateProvider.overrideWith(
            (ref) => ref.watch(_authOwnerSignalProvider).navigation,
          ),
          isAuthLoadingProvider2.overrideWithValue(false),
          openWebUiAccountStorageIsolationProvider.overrideWith(
            _NoopAccountStorageIsolation.new,
          ),
          selectedModelProvider.overrideWith(_NullSelectedModel.new),
          apiServiceProvider.overrideWithValue(null),
          appDatabaseProvider.overrideWithValue(null),
          terminalAttachmentCleanupProvider.overrideWithValue((
            filePath, {
            required beforeDeleteAdmission,
            required canDelete,
          }) async {
            if (!cleanupStarted.isCompleted) cleanupStarted.complete();
            await releaseCleanup.future;
            await beforeDeleteAdmission();
            if (!canDelete()) return true;
            final file = File(filePath);
            if (await file.exists()) await file.delete();
            return true;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(attachedFilesProvider.notifier).addFiles([
        LocalAttachment(file: oldImage, displayName: 'old.png'),
      ]);
      container.read(userScopedProviderCleanupProvider);

      final authOwner = container.read(_authOwnerSignalProvider.notifier);
      authOwner.signOut();
      await _flushMicrotasks(2);
      check(container.read(authTokenProvider3)).isNull();
      check(container.read(authNavigationStateProvider))
          .equals(AuthNavigationState.needsLogin);
      await cleanupStarted.future.timeout(const Duration(seconds: 1));
      authOwner.signIn();
      final replacementConversation = _conversation('replacement-chat');
      container
          .read(activeConversationProvider.notifier)
          .set(replacementConversation);
      releaseCleanup.complete();
      await _waitForFileDeletion(oldImage);

      check(container.read(authTokenProvider3)).equals('replacement-token');
      check(container.read(activeConversationProvider))
          .identicalTo(replacementConversation);
      check(await oldImage.exists()).isFalse();
    },
  );

  test(
    'forced warmup refreshes populated conversations while warming folders',
    () async {
      final container = await _createAuthenticatedWarmupContainer();

      container
          .read(appStartupFlowProvider.notifier)
          .scheduleConversationWarmup(force: true);
      await _flushMicrotasks(2);

      final notifiers = _readWarmupNotifiers(container);

      _expectForcedWarmup(
        notifiers.conversations,
        notifiers.folders,
        warmIfNeededCalls: 1,
      );
    },
  );

  test('forced warmup queued during an in-flight warmup reruns after folders finish', () async {
    final conversations = _RecordingWarmupConversations();
    final folders = _BlockingWarmupFolders();
    final container = await _createAuthenticatedWarmupContainer(
      conversationsOverride: conversationsProvider.overrideWith(
        () => conversations,
      ),
      foldersOverride: foldersProvider.overrideWith(() => folders),
    );

    container
        .read(appStartupFlowProvider.notifier)
        .scheduleConversationWarmup();
    await _flushMicrotasks(2);

    expect(folders.warmIfNeededCalls, 1);
    expect(conversations.refreshCalls, 0);

    container
        .read(appStartupFlowProvider.notifier)
        .scheduleConversationWarmup(force: true);
    await _flushMicrotasks();

    expect(conversations.refreshCalls, 0);

    folders.completeFirstWarmup();
    await _flushMicrotasks(3);

    _expectForcedWarmup(conversations, folders, warmIfNeededCalls: 2);
  });

  test(
    'already-authenticated startup runs post-auth warmup on start',
    () async {
      final container = await _createAuthenticatedWarmupContainer();

      container.read(appStartupFlowProvider.notifier).activateForTesting();
      await _flushMicrotasks(3);

      final notifiers = _readWarmupNotifiers(container);

      _expectForcedWarmup(
        notifiers.conversations,
        notifiers.folders,
        warmIfNeededCalls: 1,
      );
    },
  );

  fakeTimeTest(
    'post-auth startup waits for api service before forcing warmup',
    () async {
      ApiService? currentApi;
      final container = await _createAuthenticatedWarmupContainer(
        apiOverride: apiServiceProvider.overrideWith((ref) => currentApi),
      );

      final startupFuture = container
          .read(appStartupFlowProvider.notifier)
          .runPostAuthenticationStartup(
            apiWaitTimeout: const Duration(milliseconds: 250),
          );

      final notifiers = _readWarmupNotifiers(container);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(notifiers.conversations.refreshCalls, 0);
      expect(notifiers.folders.warmIfNeededCalls, 0);

      currentApi = _StubApiService();
      container.invalidate(apiServiceProvider);

      await startupFuture;
      await _flushMicrotasks(2);

      _expectForcedWarmup(
        notifiers.conversations,
        notifiers.folders,
        warmIfNeededCalls: 1,
      );
    },
  );

  fakeTimeTest('already-authenticated startup retries when api service becomes ready after the initial wait', () async {
    ApiService? currentApi;
    final container = await _createAuthenticatedWarmupContainer(
      apiOverride: apiServiceProvider.overrideWith((ref) => currentApi),
    );

    container
        .read(appStartupFlowProvider.notifier)
        .activateForTesting(apiWaitTimeout: const Duration(milliseconds: 40));

    final notifiers = _readWarmupNotifiers(container);

    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(notifiers.conversations.refreshCalls, 0);
    expect(notifiers.folders.warmIfNeededCalls, 0);

    currentApi = _StubApiService();
    container.invalidate(apiServiceProvider);

    await Future<void>.delayed(const Duration(milliseconds: 80));
    await _flushMicrotasks();

    _expectForcedWarmup(
      notifiers.conversations,
      notifiers.folders,
      warmIfNeededCalls: 1,
    );
  });

  fakeTimeTest('post-auth startup cancels delayed model preload after leaving authenticated flow', () async {
    var navState = AuthNavigationState.authenticated;
    var defaultModelLoads = 0;
    final container = await _createAuthenticatedWarmupContainer(
      authNavigationOverride: authNavigationStateProvider.overrideWith(
        (ref) => navState,
      ),
      extraOverrides: [
        defaultModelProvider.overrideWith((ref) async {
          defaultModelLoads += 1;
          return null;
        }),
      ],
    );

    container.read(appStartupFlowProvider.notifier).activateForTesting();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    navState = AuthNavigationState.needsLogin;
    container.invalidate(authNavigationStateProvider);

    await Future<void>.delayed(const Duration(seconds: 2));

    expect(defaultModelLoads, 0);
  });

  test(
    'post-auth startup retains auto-selection before preload resolves',
    () async {
      final defaultModelStarted = Completer<void>();
      final releaseDefaultModel = Completer<Model?>();
      var autoSelectionStarts = 0;
      final container = await _createAuthenticatedWarmupContainer(
        extraOverrides: [
          defaultModelProvider.overrideWith((ref) {
            defaultModelStarted.complete();
            return releaseDefaultModel.future;
          }),
          defaultModelAutoSelectionProvider.overrideWith((ref) {
            autoSelectionStarts += 1;
            ref.watch(defaultModelProvider);
          }),
        ],
      );

      container.read(appStartupFlowProvider.notifier).activateForTesting();

      await defaultModelStarted.future.timeout(const Duration(seconds: 1));
      expect(autoSelectionStarts, 1);
      releaseDefaultModel.complete(null);
      await _flushMicrotasks(4);
    },
  );

  test('the start schedules the calendar reminders again once the calendar is '
      'known to be allowed', () async {
    final notifications = _CountingNotifications();
    final container = await _createAuthenticatedWarmupContainer(
      extraOverrides: [
        localNotificationServiceProvider.overrideWithValue(notifications),
        appSettingsProvider.overrideWith(_RemindersOn.new),
        settledActiveAccountIdProvider.overrideWith(_AccountInUse.new),
        openWebUiAccountsProvider.overrideWith((ref) async => const []),
        currentUserProvider2.overrideWithValue(null),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        notificationSocketListenerProvider.overrideWithValue(null),
        // Worked out from the server's config and permissions, as in the app.
        calendarAccessProvider.overrideWith(
          (ref) => ref.watch(_arrivedProvider) ? true : null,
        ),
      ],
    );
    await container
        .read(appStartupFlowProvider.notifier)
        .runPostAuthenticationStartup();
    await _flushMicrotasks(3);
    check(notifications.looked).isGreaterThan(0);
    notifications.looked = 0;

    container.read(_arrivedProvider.notifier).arrive();
    await _flushMicrotasks(3);

    check(notifications.looked).isGreaterThan(0);
  });

  test(
    'direct completion relay is owned only by an authenticated session',
    () async {
      var navState = AuthNavigationState.authenticated;
      var relayStarts = 0;
      var relayDisposals = 0;
      final container = await _createAuthenticatedWarmupContainer(
        authNavigationOverride: authNavigationStateProvider.overrideWith(
          (ref) => navState,
        ),
        extraOverrides: [
          openWebUiDirectCompletionSocketRelayProvider.overrideWith((ref) {
            relayStarts += 1;
            ref.onDispose(() => relayDisposals += 1);
          }),
        ],
      );

      container.read(appStartupFlowProvider.notifier).activateForTesting();
      await _flushMicrotasks(4);
      expect(relayStarts, 1);
      expect(relayDisposals, 0);

      navState = AuthNavigationState.needsLogin;
      container.invalidate(authNavigationStateProvider);
      await _flushMicrotasks(2);
      expect(relayDisposals, 1);

      navState = AuthNavigationState.authenticated;
      container.invalidate(authNavigationStateProvider);
      await _flushMicrotasks(4);
      expect(relayStarts, 2);
      expect(relayDisposals, 1);
    },
  );

  test('resume warmup reuses the foreground conversations refresh', () async {
    final lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    final container = await _createAuthenticatedWarmupContainer(
      lifecycle: lifecycle,
    );
    container.read(foregroundRefreshProvider);

    lifecycle.emit(AppLifecyclePhase.paused);
    lifecycle.emit(AppLifecyclePhase.resumed);
    await _flushMicrotasks(3);

    final notifiers = _readWarmupNotifiers(container);

    // CDT-RFC-001 Phase 1: the resume refresh flows through the sync
    // engine (refreshConversationsCache -> requestPull), so the notifier's
    // own refresh is NOT re-invoked; the warmup pass only warms folders.
    expect(notifiers.conversations.refreshCalls, 0);
    expect(notifiers.folders.warmIfNeededCalls, 1);
  });

  test('resume refreshes the active conversation from the server', () async {
    final lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    final api = _StubApiService(
      conversations: {
        'active-chat': _conversation('active-chat')
            .copyWith(title: 'Server copy'),
      },
    );
    final container = await _createAuthenticatedWarmupContainer(
      lifecycle: lifecycle,
      apiOverride: apiServiceProvider.overrideWithValue(api),
    );
    container
        .read(activeConversationProvider.notifier)
        .set(_conversation('active-chat').copyWith(title: 'Local copy'));
    container.read(foregroundRefreshProvider);

    lifecycle.emit(AppLifecyclePhase.paused);
    lifecycle.emit(AppLifecyclePhase.resumed);
    await _flushMicrotasks(5);

    expect(api.requestedConversationIds, ['active-chat']);
    expect(container.read(activeConversationProvider)?.title, 'Server copy');
    expect(
      container
          .read(conversationsProvider)
          .requireValue
          .any(
            (conversation) =>
                conversation.id == 'active-chat' &&
                conversation.title == 'Server copy',
          ),
      isTrue,
    );
  });

  test(
    'resume active conversation refresh ignores server fetch failures',
    () async {
      final lifecycle = FakeAppLifecycle();
      addTearDown(lifecycle.dispose);
      final api = _StubApiService(getConversationError: StateError('offline'));
      final container = await _createAuthenticatedWarmupContainer(
        lifecycle: lifecycle,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation('active-chat').copyWith(title: 'Local copy'));
      container.read(foregroundRefreshProvider);

      lifecycle.emit(AppLifecyclePhase.paused);
      lifecycle.emit(AppLifecyclePhase.resumed);
      await _flushMicrotasks(5);

      expect(api.requestedConversationIds, ['active-chat']);
      expect(container.read(activeConversationProvider)?.title, 'Local copy');
    },
  );

  test('resume active conversation refresh ignores stale fetches', () async {
    final lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    final getConversationGate = Completer<void>();
    final api = _StubApiService(
      conversations: {
        'active-chat': _conversation('active-chat')
            .copyWith(title: 'Server copy'),
      },
      getConversationGate: getConversationGate,
    );
    final container = await _createAuthenticatedWarmupContainer(
      lifecycle: lifecycle,
      apiOverride: apiServiceProvider.overrideWithValue(api),
    );
    container
        .read(activeConversationProvider.notifier)
        .set(_conversation('active-chat').copyWith(title: 'Local copy'));
    container.read(foregroundRefreshProvider);

    lifecycle.emit(AppLifecyclePhase.paused);
    lifecycle.emit(AppLifecyclePhase.resumed);
    await _flushMicrotasks(2);

    container
        .read(activeConversationProvider.notifier)
        .set(_conversation('other-chat'));
    getConversationGate.complete();
    await _flushMicrotasks(5);

    expect(api.requestedConversationIds, ['active-chat']);
    expect(container.read(activeConversationProvider)?.id, 'other-chat');
  });

  test(
    'resume active conversation refresh skips protected streaming state',
    () async {
      final lifecycle = FakeAppLifecycle();
      addTearDown(lifecycle.dispose);
      final api = _StubApiService(
        conversations: {
          'active-chat': _conversation('active-chat')
              .copyWith(title: 'Server copy'),
        },
      );
      final container = await _createAuthenticatedWarmupContainer(
        lifecycle: lifecycle,
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [
          shouldProtectLocalStreamingStateProvider.overrideWithValue(true),
        ],
      );
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation('active-chat').copyWith(title: 'Local copy'));
      container.read(foregroundRefreshProvider);

      lifecycle.emit(AppLifecyclePhase.paused);
      lifecycle.emit(AppLifecyclePhase.resumed);
      await _flushMicrotasks(5);

      expect(api.requestedConversationIds, isEmpty);
      expect(container.read(activeConversationProvider)?.title, 'Local copy');
    },
  );

  test("Flutter's own pause and resume run the pause checkpoint and the "
      'resume refresh', () async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(
      () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
    );
    final flutter = FlutterAppLifecycle();
    addTearDown(flutter.dispose);
    final container = await _createAuthenticatedWarmupContainer(
      lifecycle: flutter,
      extraOverrides: [
        chatMessagesProvider.overrideWith(_CheckpointCountingMessages.new),
      ],
    );
    container.read(foregroundRefreshProvider);
    final messages =
        container.read(chatMessagesProvider.notifier)
            as _CheckpointCountingMessages;
    final folders = _readWarmupNotifiers(container).folders;

    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _flushMicrotasks(5);
    expect((messages.checkpoints, folders.warmIfNeededCalls), (1, 0));

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _flushMicrotasks(5);
    expect((messages.checkpoints, folders.warmIfNeededCalls), (1, 1));
  });
}

final class _CheckpointCountingMessages extends ChatMessagesNotifier {
  int checkpoints = 0;

  @override
  List<ChatMessage> build() => const <ChatMessage>[];

  @override
  Future<void> persistPauseCheckpoint() async => checkpoints++;
}

abstract class _TrackingWarmupFolders extends Folders {
  int warmIfNeededCalls = 0;
}

final class _NoopAccountStorageIsolation
    extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

/// Says when the files given up are cleaned up.
final class _FollowedUploads extends MediaUploadController {
  _FollowedUploads(super.ref);

  final Completer<void> retired = Completer<void>();

  @override
  Future<void> retireAttachmentOwnership(
    MediaAttachmentOwnershipSnapshot snapshot,
  ) async {
    try {
      await super.retireAttachmentOwnership(snapshot);
    } finally {
      if (!retired.isCompleted) retired.complete();
    }
  }
}

final class _NullSelectedModel extends SelectedModel {
  @override
  Model? build() => null;
}

final class _SettledAccount extends SettledActiveAccountId {
  @override
  String? build() => 'a';

  void settle(String accountId) => state = accountId;
}

class _RecordingWarmupConversations extends Conversations {
  int refreshCalls = 0;
  bool? lastIncludeFolders;
  bool? lastForceFresh;

  @override
  Future<List<Conversation>> build() async => <Conversation>[
    _conversation('existing-chat'),
  ];

  @override
  Future<PullResult?> refresh({
    bool includeFolders = false,
    bool forceFresh = false,
  }) async {
    refreshCalls += 1;
    lastIncludeFolders = includeFolders;
    lastForceFresh = forceFresh;
    state = AsyncData<List<Conversation>>(<Conversation>[
      _conversation('refreshed-chat'),
    ]);
    return null;
  }
}

class _RecordingWarmupFolders extends _TrackingWarmupFolders {
  @override
  Future<List<Folder>> build() async => const <Folder>[];

  @override
  Future<void> warmIfNeeded() async {
    warmIfNeededCalls += 1;
    state = const AsyncData<List<Folder>>(<Folder>[]);
  }
}

class _BlockingWarmupFolders extends _TrackingWarmupFolders {
  final Completer<void> _firstWarmupCompleter = Completer<void>();

  @override
  Future<List<Folder>> build() async => const <Folder>[];

  @override
  Future<void> warmIfNeeded() async {
    warmIfNeededCalls += 1;
    if (warmIfNeededCalls == 1) {
      await _firstWarmupCompleter.future;
    }
    state = const AsyncData<List<Folder>>(<Folder>[]);
  }

  void completeFirstWarmup() {
    if (!_firstWarmupCompleter.isCompleted) {
      _firstWarmupCompleter.complete();
    }
  }
}

class _FakeConnectivityService extends Fake implements ConnectivityService {
  @override
  bool get isAppForeground => true;

  @override
  int get lastLatencyMs => 0;
}

class _KnowledgeCleanupApi extends ApiService {
  _KnowledgeCleanupApi()
    : super(serverConfig: _testServer, workerManager: WorkerManager());

  @override
  Future<List<KnowledgeBase>> getKnowledgeBases() async => <KnowledgeBase>[
    KnowledgeBase(
      id: 'private-kb',
      name: 'Private',
      createdAt: DateTime.utc(2026, 1, 1),
      updatedAt: DateTime.utc(2026, 1, 2),
    ),
  ];
}

class _StubApiService extends ApiService {
  _StubApiService({
    Map<String, Conversation>? conversations,
    this.getConversationGate,
    this.getConversationError,
  }) : _conversations = conversations ?? const <String, Conversation>{},
       super(serverConfig: _testServer, workerManager: WorkerManager());

  final Map<String, Conversation> _conversations;
  final Completer<void>? getConversationGate;
  final Object? getConversationError;
  final List<String> requestedConversationIds = <String>[];

  @override
  Future<Conversation> getConversation(String id, {ApiAuthSnapshot? authSnapshot}) async {
    requestedConversationIds.add(id);
    final gate = getConversationGate;
    if (gate != null) {
      await gate.future;
    }
    final error = getConversationError;
    if (error != null) {
      throw error;
    }
    return _conversations[id] ?? _conversation(id);
  }
}

Conversation _conversation(String id) {
  final timestamp = DateTime.utc(2026, 1, 1);
  return Conversation(
    id: id,
    title: id,
    createdAt: timestamp,
    updatedAt: timestamp,
  );
}
