import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/features/chat/utils/chat_share_url.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_memories_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_server_speech.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/rights_unread.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

const _root = '00000000-0000-0000-0000-000000000000';

final class _Preferred extends PreferredBackendController {
  _Preferred(this.value);

  PreferredBackend value;

  @override
  PreferredBackend build() => value;

  void choose(PreferredBackend backend) => state = value = backend;
}

/// Whether the device is online, as the test sets it.
final class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool value) => state = value;
}

final _onlineProvider = NotifierProvider<_Online, bool>(_Online.new);

final class _ActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _IdleSyncEngine extends SyncEngine {
  final List<String> pulls = <String>[];

  @override
  Future<PullResult?> requestPull({required String reason}) {
    pulls.add(reason);
    return Future<PullResult?>.value(null);
  }
}

/// The app going to the background and coming back, as the test says.
final class _Lifecycle implements AppLifecyclePort {
  final StreamController<AppLifecyclePhase> _changes =
      StreamController<AppLifecyclePhase>.broadcast();

  @override
  AppLifecyclePhase? get current => AppLifecyclePhase.resumed;

  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;

  void emit(AppLifecyclePhase phase) => _changes.add(phase);

  Future<void> close() => _changes.close();
}

List<Map<String, dynamic>> _turn(String id) => [
  {
    'messageId': '$id-q',
    'parentMessageId': _root,
    'isCreatedByUser': true,
    'text': 'Question $id',
    'createdAt': '2026-10-18T10:00:00.000Z',
  },
  {
    'messageId': '$id-a',
    'parentMessageId': '$id-q',
    'isCreatedByUser': false,
    'text': 'Answer $id',
    'content': [
      {'type': 'text', 'text': 'Answer $id'},
    ],
    'createdAt': '2026-10-18T10:00:05.000Z',
  },
];

ChatRows _owuiRows(String id) => ChatBlobMapper.blobToRows(
  chatId: id,
  blob: {
    'title': 'Open WebUI chat',
    'history': {
      'messages': {
        'm1': {
          'id': 'm1',
          'parentId': null,
          'childrenIds': <String>[],
          'role': 'user',
          'content': 'from open webui',
          'timestamp': 1,
        },
      },
      'currentId': 'm1',
    },
  },
  title: 'Open WebUI chat',
  createdAt: 1,
  updatedAt: 1,
);

void main() {
  const server = LibreChatServer(baseUrl: 'https://chat.example.com');
  late FakeLibreChatServer fake;
  late AppDatabase libreChatDb;
  late AppDatabase owuiDb;
  late AppDatabase directDb;
  late ProviderContainer container;
  late _Lifecycle lifecycle;
  // LibreChat database holds taken and not yet released.
  var databaseHolds = 0;
  // The real date: sessions the fake server issues are checked against the
  // real clock, and would lapse against a fixed one.
  final now = DateTime.now().toUtc();

  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    fake = FakeLibreChatServer(clock: () => now)..addUser();
    lifecycle = _Lifecycle();
    addTearDown(lifecycle.close);
    // Each closed however far the setup gets, the container (registered
    // last) first.
    libreChatDb = AppDatabase(NativeDatabase.memory());
    addTearDown(libreChatDb.close);
    owuiDb = AppDatabase(NativeDatabase.memory());
    addTearDown(owuiDb.close);
    directDb = AppDatabase(NativeDatabase.memory());
    addTearDown(directDb.close);
    await owuiDb.chatsDao.upsertServerChat(rows: _owuiRows('owui-chat'));

    container = ProviderContainer(
      overrides: [
        // Open WebUI's store is open and populated, as at the moment a
        // switch completes: it must still never be consulted.
        ...openWebUiStorageOpenOverrides(database: owuiDb),
        preferredBackendProvider.overrideWith(
          () => _Preferred(PreferredBackend.libreChat),
        ),
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        libreChatDatabaseHoldProvider.overrideWithValue((database) {
          databaseHolds++;
          return () async => databaseHolds--;
        }),
        libreChatDatabaseProvider.overrideWith((ref) {
          final session = ref.watch(libreChatSessionProvider).asData?.value;
          return session is LibreChatSignedInState ? libreChatDb : null;
        }),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
        appLifecycleProvider.overrideWithValue(lifecycle),
        activeConversationProvider.overrideWith(_ActiveConversation.new),
        isAuthenticatedProvider2.overrideWithValue(false),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_IdleSyncEngine.new),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    addTearDown(container.dispose);

    final auth = LibreChatAuthService(server, adapter: fake);
    final signedIn =
        await auth.signIn(email: 'dev@example.com', password: 'devpassword')
            as LibreChatSignedIn;
    auth.close();
    await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(server: server, session: signedIn.session);
    await container.read(libreChatSessionProvider.future);

    fake
      ..addConversation(
        'lc-1',
        title: 'Paris weather',
        updatedAt: now,
        messageList: _turn('lc-1'),
      )
      ..addConversation(
        'lc-2',
        title: 'Recipes',
        updatedAt: now.subtract(const Duration(hours: 1)),
        messageList: _turn('lc-2'),
      );
  });

  tearDown(PreferencesStore.debugReset);

  Future<void> pull() async {
    final result = await container
        .read(primarySyncProvider)
        .requestPull(reason: 'test');
    check(result?.success).equals(true);
  }

  Future<Conversation> listedChat(String id) async {
    await pull();
    container.invalidate(conversationsProvider);
    final conversations = await container.read(conversationsProvider.future);
    return conversations.singleWhere((conversation) => conversation.id == id);
  }

  group('share links', () {
    /// The role's shared-link permissions, as LibreChat serves them.
    void rolePermits({required bool links, bool? public}) => fake
      ..on(
        'GET',
        '/api/roles/(.+)',
        (request, match) => FakeLibreChatResponse.json({
          'permissions': {
            'SHARED_LINKS': {
              'CREATE': links,
              'SHARE': links,
              'SHARE_PUBLIC': public ?? links,
            },
          },
        }),
      )
      ..on(
        'GET',
        '/api/endpoints',
        (request, match) => FakeLibreChatResponse.json(<String, Object>{}),
      );

    setUp(() => rolePermits(links: true));

    test('create, re-snapshot and delete a LibreChat link', () async {
      String? linked;
      Object? patch;
      fake
        ..on(
          'GET',
          '/api/share/link/lc-1',
          (request, match) => FakeLibreChatResponse.json({
            'success': linked != null,
            'shareId': linked,
            // Made in LibreChat without the chat's files, say.
            'snapshotFiles': false,
          }),
        )
        ..on('POST', '/api/share/lc-1', (request, match) {
          linked = 's1';
          return FakeLibreChatResponse.json({'shareId': 's1'});
        })
        ..on('PATCH', '/api/share/s1', (request, match) {
          linked = 's2';
          patch = request.data;
          return FakeLibreChatResponse.json({'shareId': 's2'});
        })
        ..on('DELETE', '/api/share/s2', (request, match) {
          linked = null;
          return FakeLibreChatResponse.json({'success': true});
        });
      final conversation = await listedChat('lc-1');
      final id = conversationScopedId(conversation);

      final first = await shareConversationLink(container, id);
      check(first.shareId).equals('s1');
      check(first.url).equals('https://chat.example.com/share/s1');
      check(
        (await libreChatDb.chatsDao.getChat('lc-1'))!.shareId,
      ).equals('s1');

      // An existing link is snapshotted again, under a new id, and still
      // without the files it was made without.
      final second = await shareConversationLink(container, id);
      check(second.url).equals('https://chat.example.com/share/s2');
      check(patch as Map).deepEquals({'snapshotFiles': false});

      await deleteConversationShareLink(container, id);
      check(linked).isNull();
      check((await libreChatDb.chatsDao.getChat('lc-1'))!.shareId).isNull();
      // Nothing went to Open WebUI's store.
      check(await owuiDb.chatsDao.getChat('lc-1')).isNull();
    });

    test('the database stays held while the server makes the link',
        () async {
      final heldDuringRequests = <int>[];
      fake
        ..on('GET', '/api/share/link/lc-1', (request, match) {
          heldDuringRequests.add(databaseHolds);
          return FakeLibreChatResponse.json({'success': false});
        })
        ..on('POST', '/api/share/lc-1', (request, match) {
          heldDuringRequests.add(databaseHolds);
          return FakeLibreChatResponse.json({'shareId': 's1'});
        });
      final id = conversationScopedId(await listedChat('lc-1'));

      await shareConversationLink(container, id);
      // An account switch meanwhile cannot close it before the share id is
      // written.
      check(heldDuringRequests).length.equals(2);
      check(heldDuringRequests).every((it) => it.isGreaterThan(0));
      check(
        (await libreChatDb.chatsDao.getChat('lc-1'))!.shareId,
      ).equals('s1');
    });

    test('a link made elsewhere is found, and only updated once shown',
        () async {
      final patched = <String>[];
      fake
        ..on(
          'GET',
          '/api/share/link/lc-1',
          (request, match) =>
              FakeLibreChatResponse.json({'success': true, 'shareId': 'web'}),
        )
        ..on('PATCH', '/api/share/web', (request, match) {
          patched.add('web');
          return FakeLibreChatResponse.json({'shareId': 'web'});
        });
      final conversation = await listedChat('lc-1');
      final id = conversationScopedId(conversation);
      check(conversation.shareId).isNull();

      // Copied before the chat showed it: handed out as it is.
      final copied = await shareConversationLink(container, id);
      check(copied.url).equals('https://chat.example.com/share/web');
      check(patched).isEmpty();
      check(
        (await libreChatDb.chatsDao.getChat('lc-1'))!.shareId,
      ).equals('web');

      // Now that the chat shows it, copying updates it.
      await shareConversationLink(container, id);
      check(patched).deepEquals(['web']);
    });

    test('a link another reader recorded is not updated for one shown none',
        () async {
      final patched = <String>[];
      fake
        ..on(
          'GET',
          '/api/share/link/lc-1',
          (request, match) =>
              FakeLibreChatResponse.json({'success': true, 'shareId': 'web'}),
        )
        ..on('PATCH', '/api/share/web', (request, match) {
          patched.add('web');
          return FakeLibreChatResponse.json({'shareId': 'web'});
        });
      final id = conversationScopedId(await listedChat('lc-1'));
      // Another reader's look-up records the link on the chat.
      check(await lookUpLibreChatShareLink(container, id)).equals('web');

      // This one was shown no link, its own read having gone unanswered:
      // the link is handed out as it is.
      final copied = await shareConversationLink(
        container,
        id,
        unconfirmedShareId: '',
      );
      check(copied.shareId).equals('web');
      check(patched).isEmpty();

      // Shown it, a copy updates it.
      await shareConversationLink(container, id, unconfirmedShareId: 'web');
      check(patched).deepEquals(['web']);
    });

    test('looking a link up records it without publishing', () async {
      fake.on(
        'GET',
        '/api/share/link/lc-1',
        (request, match) =>
            FakeLibreChatResponse.json({'success': true, 'shareId': 'web'}),
      );
      final conversation = await listedChat('lc-1');
      final id = conversationScopedId(conversation);
      check(await lookUpLibreChatShareLink(container, id)).equals('web');
      check(
        (await libreChatDb.chatsDao.getChat('lc-1'))!.shareId,
      ).equals('web');
      check(
        fake.requests
            .where((request) => request.path.startsWith('/api/share'))
            .map((request) => request.method),
      ).deepEquals(['GET']);
    });

    test('a look-up overtaken by a new link leaves that link', () async {
      final asked = Completer<void>();
      final answer = Completer<void>();
      fake
        ..on('GET', '/api/share/link/lc-1', (request, match) async {
          if (!asked.isCompleted) {
            asked.complete();
            await answer.future;
          }
          return FakeLibreChatResponse.json({'success': false});
        })
        ..on(
          'POST',
          '/api/share/lc-1',
          (request, match) => FakeLibreChatResponse.json({'shareId': 's1'}),
        );
      final conversation = await listedChat('lc-1');
      final id = conversationScopedId(conversation);
      final lookUp = lookUpLibreChatShareLink(container, id);
      await asked.future;

      // Shared while the look-up waits for an answer from before the share.
      await shareConversationLink(container, id);
      answer.complete();
      check(await lookUp).equals('s1');
      check(
        (await libreChatDb.chatsDao.getChat('lc-1'))!.shareId,
      ).equals('s1');
    });

    test('a look-up that gave up records nothing it hears later', () async {
      final answer = Completer<void>();
      final answered = Completer<void>();
      fake.on('GET', '/api/share/link/lc-1', (request, match) async {
        await answer.future;
        answered.complete();
        return FakeLibreChatResponse.json({'success': true, 'shareId': 'web'});
      });
      final conversation = await listedChat('lc-1');
      final id = conversationScopedId(conversation);
      await check(
        lookUpLibreChatShareLink(
          container,
          id,
          timeout: const Duration(milliseconds: 50),
        ),
      ).throws<TimeoutException>();

      answer.complete();
      await answered.future;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      check((await libreChatDb.chatsDao.getChat('lc-1'))!.shareId).isNull();
    });

    test('a link the chat has survives the chat syncing again', () async {
      fake
        ..on(
          'GET',
          '/api/share/link/lc-1',
          (request, match) => FakeLibreChatResponse.json({'success': false}),
        )
        ..on(
          'POST',
          '/api/share/lc-1',
          (request, match) => FakeLibreChatResponse.json({'shareId': 's1'}),
        );
      final conversation = await listedChat('lc-1');
      await shareConversationLink(
        container,
        conversationScopedId(conversation),
      );

      // The chat changes on the server and is stored again.
      fake.addConversation(
        'lc-1',
        title: 'Paris weather, later',
        updatedAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        messageList: _turn('lc-1'),
      );
      await pull();
      final stored = (await libreChatDb.chatsDao.getChat('lc-1'))!;
      check(stored.title).equals('Paris weather, later');
      check(stored.shareId).equals('s1');
    });

    test('a share sheet learns of a link made elsewhere before it shows',
        () async {
      rolePermits(links: true);
      fake.on(
        'GET',
        '/api/share/link/lc-1',
        (request, match) =>
            FakeLibreChatResponse.json({'success': true, 'shareId': 'web'}),
      );
      final conversation = await listedChat('lc-1');
      check(conversation.shareId).isNull();

      final state = await lookUpChatShareLink(container, conversation);
      check(state.unavailable).isNull();
      check(state.shareId).equals('web');
      check(state.confirmed).isTrue();
      check(state.canPublish).isTrue();
      // A LibreChat link opens for whoever has it.
      check(state.audienceOffered).isFalse();
    });

    test('a role that may not make links still learns of the chat\'s link',
        () async {
      rolePermits(links: false);
      fake.on(
        'GET',
        '/api/share/link/lc-1',
        (request, match) =>
            FakeLibreChatResponse.json({'success': true, 'shareId': 'web'}),
      );
      final state = await lookUpChatShareLink(
        container,
        await listedChat('lc-1'),
      );
      check(state.shareId).equals('web');
      check(state.confirmed).isTrue();
      check(state.canPublish).isFalse();
    });

    test('a server that cannot say leaves the link the chat holds, '
        'unconfirmed', () async {
      rolePermits(links: true);
      fake.on(
        'GET',
        '/api/share/link/lc-1',
        (request, match) =>
            FakeLibreChatResponse.text('unavailable', statusCode: 503),
      );
      final state = await lookUpChatShareLink(
        container,
        await listedChat('lc-1'),
      );
      check(state.shareId).equals('');
      check(state.confirmed).isFalse();
      check(state.canPublish).isTrue();
    });

    for (final (what, role) in <(String, FutureOr<FakeLibreChatResponse> Function())>[
      (
        'cannot be read',
        () => FakeLibreChatResponse.text('unavailable', statusCode: 503),
      ),
      (
        'is not read in time',
        () => Completer<FakeLibreChatResponse>().future,
      ),
    ]) {
      fakeTimeTest('a role that $what may make a link', () async {
        fake
          ..on(
            'GET',
            '/api/share/link/lc-1',
            (request, match) => FakeLibreChatResponse.json({'success': false}),
          )
          ..on('GET', '/api/roles/(.+)', (request, match) => role());
        final state = await lookUpChatShareLink(
          container,
          await listedChat('lc-1'),
        );
        check(state.canPublish).isTrue();
      });
    }

    for (final linked in [false, true]) {
      test('a role that may not is told as that when the server refuses to '
          '${linked ? 'update' : 'make'} the link', () async {
        // May still, when the press asks; not by the time the link is made.
        await container.read(libreChatCapabilitiesProvider.future);
        rolePermits(links: false);
        fake.on(
          'GET',
          '/api/share/link/lc-1',
          (request, match) => FakeLibreChatResponse.json({
            'success': linked,
            if (linked) 'shareId': 'web',
          }),
        );
        for (final method in ['POST', 'PATCH']) {
          fake.on(
            method,
            '/api/share/(.+)',
            (request, match) => FakeLibreChatResponse.json(
              {'message': 'Forbidden: Insufficient permissions'},
              statusCode: 403,
            ),
          );
        }
        final chat = conversationScopedId(await listedChat('lc-1'));
        await check(
          shareConversationLink(
            container,
            chat,
            unconfirmedShareId: linked ? 'web' : '',
          ),
        ).throws<ChatShareForbiddenException>();
        final now = await container.read(libreChatCapabilitiesProvider.future);
        check(now.sharedLinks).isFalse();
      });
    }

    for (final linked in [false, true]) {
      final change = linked ? 'updated' : 'made';

      /// Presses Share while the role is not known, [read] being what asking
      /// for it once more gives; what was sent to change a link.
      Future<List<String>> pressed(
        Future<void> Function(Future<ChatShareLink> link) expected, {
        required void Function() read,
      }) async {
        final sent = <String>[];
        fake
          ..on(
            'GET',
            '/api/share/link/lc-1',
            (request, match) => FakeLibreChatResponse.json({
              'success': linked,
              if (linked) 'shareId': 'web',
            }),
          )
          ..on(
            'GET',
            '/api/roles/(.+)',
            (request, match) =>
                FakeLibreChatResponse.text('broken', statusCode: 500),
          );
        // LibreChat makes the link all the same, for its owner alone.
        for (final method in ['POST', 'PATCH']) {
          fake.on(method, '/api/share/(.+)', (request, match) {
            sent.add(method);
            return FakeLibreChatResponse.json({'shareId': 'web'});
          });
        }
        final chat = await listedChat('lc-1');
        final shown = await lookUpChatShareLink(container, chat);
        check(shown.canPublish).isTrue();
        read();
        await expected(
          shareConversationLink(
            container,
            conversationScopedId(chat),
            unconfirmedShareId: linked ? 'web' : '',
          ),
        );
        return sent;
      }

      fakeTimeTest('no link is $change that only its owner could open', () async {
        final sent = await pressed(
          (link) => check(link).throws<ChatShareForbiddenException>(),
          read: () => rolePermits(links: true, public: false),
        );
        check(sent).isEmpty();
      });

      fakeTimeTest('no link is $change while the role can\'t be read', () async {
        final sent = await pressed(
          (link) => check(link).throws<RightsUnread>(
            (it) => it
                .has((error) => error.cause, 'cause')
                .isA<LibreChatApiException>()
                .has((error) => error.statusCode, 'statusCode')
                .equals(500),
          ),
          read: () {},
        );
        check(sent).isEmpty();
      });

      fakeTimeTest('a link is $change once the role is read at the press', () async {
        final sent = await pressed(
          (link) async => check((await link).shareId).equals('web'),
          read: () => rolePermits(links: true),
        );
        check(sent).deepEquals([linked ? 'PATCH' : 'POST']);
      });
    }

    test('a link there is, never shown, is handed out whatever the role',
        () async {
      fake
        ..on(
          'GET',
          '/api/share/link/lc-1',
          (request, match) =>
              FakeLibreChatResponse.json({'success': true, 'shareId': 'web'}),
        )
        ..on(
          'GET',
          '/api/roles/(.+)',
          (request, match) =>
              FakeLibreChatResponse.text('broken', statusCode: 500),
        );
      final link = await shareConversationLink(
        container,
        conversationScopedId(await listedChat('lc-1')),
        unconfirmedShareId: '',
      );
      check(link.shareId).equals('web');
    });

    test('the role is asked beside the link, not after it', () async {
      // The link answers only once the role has been asked for: a look-up
      // that asked for the role afterwards would wait for each in turn.
      final roleAsked = Completer<void>();
      fake
        ..on('GET', '/api/roles/(.+)', (request, match) {
          if (!roleAsked.isCompleted) roleAsked.complete();
          return FakeLibreChatResponse.json({
            'permissions': {
              'SHARED_LINKS': {
                'CREATE': true,
                'SHARE': true,
                'SHARE_PUBLIC': true,
              },
            },
          });
        })
        ..on(
          'GET',
          '/api/endpoints',
          (request, match) => FakeLibreChatResponse.json(<String, Object>{}),
        )
        ..on('GET', '/api/share/link/lc-1', (request, match) async {
          await roleAsked.future;
          return FakeLibreChatResponse.json({
            'success': true,
            'shareId': 'web',
          });
        });
      final state = await lookUpChatShareLink(
        container,
        await listedChat('lc-1'),
        // Never reached when both are asked together; long, so a slow run
        // cannot end the look-up first.
        timeout: const Duration(seconds: 20),
      );
      check(state.confirmed).isTrue();
      check(state.shareId).equals('web');
      check(state.canPublish).isTrue();
    });

    test('a LibreChat link honours a sub-path base', () {
      check(
        buildLibreChatShareUrl(
          baseUrl: 'https://example.com/librechat/',
          shareId: 'a b',
        ),
      ).equals('https://example.com/librechat/share/a%20b');
      check(
        () => buildLibreChatShareUrl(baseUrl: 'https://x.com', shareId: ' '),
      ).throws<FormatException>();
    });
  });

  group('fork and duplicate', () {
    Map<String, dynamic> copyOf(String id, String title) => {
      'conversation': {
        'conversationId': id,
        'title': title,
        'endpoint': 'Ollama',
        'createdAt': now.toIso8601String(),
        'updatedAt': now.toIso8601String(),
      },
      'messages': [
        for (final message in _turn(id)) {...message, 'conversationId': id},
      ],
    };

    test('a branch is stored and comes back ready to open', () async {
      fake.on(
        'POST',
        '/api/convos/fork',
        (request, match) => FakeLibreChatResponse.json(copyOf('lc-3', 'Fork')),
      );
      final conversation = await listedChat('lc-1');
      final copy = await copyLibreChatConversation(
        container,
        conversationScopedId(conversation),
        upToMessageId: 'lc-1-a',
      );
      check(copy.id).equals('lc-3');
      check(isLibreChatConversation(copy)).isTrue();
      final sent = fake.requests.last.data as Map;
      check(sent['conversationId']).equals('lc-1');
      check(sent['messageId']).equals('lc-1-a');
      final stored = await libreChatDb.chatsDao.getChat('lc-3');
      check(stored!.title).equals('Fork');
      check(stored.bodySynced).isTrue();
    });

    test('a duplicate copies the whole chat', () async {
      fake.on(
        'POST',
        '/api/convos/duplicate',
        (request, match) =>
            FakeLibreChatResponse.json(copyOf('lc-4', 'Paris weather (copy)')),
      );
      final conversation = await listedChat('lc-1');
      final copy = await copyLibreChatConversation(
        container,
        conversationScopedId(conversation),
      );
      check(copy.id).equals('lc-4');
      check(await libreChatDb.messagesDao.getForChat('lc-4')).length.equals(2);
    });

    test('branching is offered for an open LibreChat chat', () async {
      final conversation = await listedChat('lc-1');
      container.read(activeConversationProvider.notifier).set(conversation);
      check(
        container.read(chatForkAvailabilityProvider),
      ).equals(ChatForkAvailability.available);
    });
  });

  test('LibreChat chats speak through their server\'s engines', () async {
    fake.on(
      'GET',
      '/api/files/speech/config/get',
      (request, match) => FakeLibreChatResponse.json({
        'sttExternal': true,
        'ttsExternal': true,
      }),
    );
    final model = libreChatCatalog(
      startupConfig: const {},
      endpoints: const {
        'Ollama': {'type': 'custom'},
      },
      models: const {
        'Ollama': ['llama3.2'],
      },
    ).single;
    container.read(selectedModelProvider.notifier).set(model);
    await container.read(libreChatServerSpeechProvider.future);
    final speech = container.read(serverSpeechProviderProvider);
    check(speech).isA<LibreChatServerSpeech>()
      ..has((it) => it.canTranscribe, 'canTranscribe').isTrue()
      ..has((it) => it.canSynthesize, 'canSynthesize').isTrue();
  });

  test('speech settings missed offline are read once back online', () async {
    var reachable = false;
    fake.on(
      'GET',
      '/api/files/speech/config/get',
      (request, match) => reachable
          ? FakeLibreChatResponse.json({
              'sttExternal': true,
              'ttsExternal': true,
            })
          : FakeLibreChatResponse.json({'message': 'down'}, statusCode: 500),
    );
    container.read(_onlineProvider.notifier).set(false);
    final subscription = container.listen(
      libreChatServerSpeechProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    check(await container.read(libreChatServerSpeechProvider.future)).isNull();

    reachable = true;
    container.read(_onlineProvider.notifier).set(true);
    await pumpEventQueue();
    check(
      await container.read(libreChatServerSpeechProvider.future),
    ).isA<LibreChatServerSpeech>().has(
      (it) => it.canSynthesize,
      'canSynthesize',
    ).isTrue();
  });

  test('speech settings a failing server missed are read again when the app '
      'comes back', () async {
    var reachable = false;
    fake.on(
      'GET',
      '/api/files/speech/config/get',
      (request, match) => reachable
          ? FakeLibreChatResponse.json({
              'sttExternal': true,
              'ttsExternal': true,
            })
          : FakeLibreChatResponse.json({'message': 'down'}, statusCode: 500),
    );
    final subscription = container.listen(
      libreChatServerSpeechProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    check(await container.read(libreChatServerSpeechProvider.future)).isNull();

    // The device stayed online; the server is back by the time the app is.
    reachable = true;
    lifecycle.emit(AppLifecyclePhase.resumed);
    await pumpEventQueue();
    check(
      await container.read(libreChatServerSpeechProvider.future),
    ).isA<LibreChatServerSpeech>();
  });

  test('speech settings are read again when the app comes back while they '
      'are still being read', () async {
    var reads = 0;
    fake.on('GET', '/api/files/speech/config/get', (request, match) async {
      if (++reads > 1) {
        return FakeLibreChatResponse.json({
          'sttExternal': true,
          'ttsExternal': true,
        });
      }
      // The app comes back while this read is out, and the read then fails.
      lifecycle.emit(AppLifecyclePhase.resumed);
      await pumpEventQueue();
      return FakeLibreChatResponse.json({'message': 'down'}, statusCode: 500);
    });
    final subscription = container.listen(
      libreChatServerSpeechProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    await container.read(libreChatServerSpeechProvider.future);
    await pumpEventQueue();
    check(
      await container.read(libreChatServerSpeechProvider.future),
    ).isA<LibreChatServerSpeech>();
    check(reads).equals(2);
  });

  test('LibreChat is on unless the preference turns it off', () async {
    check(container.read(libreChatBackendEnabledProvider)).isTrue();
    await PreferencesStore.put(kLibreChatBackendEnabledPreference, false);
    container.invalidate(libreChatBackendEnabledProvider);
    check(container.read(libreChatBackendEnabledProvider)).isFalse();
  });

  test('memories: list, add, edit, delete and the switch', () async {
    final memories = <String, String>{'work': 'Engineer'};
    var enabled = true;
    Completer<void>? held;
    var refuses = false;
    var refusesSaves = false;
    final asked = <bool>[];
    fake
      ..on(
        'GET',
        '/api/memories',
        (request, match) => FakeLibreChatResponse.json({
          'memories': [
            for (final entry in memories.entries)
              {'key': entry.key, 'value': entry.value, 'tokenCount': 4},
          ],
          'totalTokens': memories.length * 4,
          'tokenLimit': 100,
        }),
      )
      ..on('POST', '/api/memories', (request, match) async {
        final body = request.data as Map;
        await held?.future;
        if (refusesSaves) {
          return FakeLibreChatResponse.json({'error': 'no'}, statusCode: 403);
        }
        if (memories.containsKey(body['key'])) {
          return FakeLibreChatResponse.json({
            'error': 'Memory with this key already exists.',
          }, statusCode: 409);
        }
        memories[body['key'] as String] = body['value'] as String;
        return FakeLibreChatResponse.json({'created': true}, statusCode: 201);
      })
      ..on('PATCH', '/api/memories/([^/]+)', (request, match) async {
        final body = request.data as Map;
        await held?.future;
        if (refuses || refusesSaves) {
          return FakeLibreChatResponse.json({'error': 'no'}, statusCode: 403);
        }
        final key = Uri.decodeComponent(match.group(1)!);
        memories.remove(key);
        memories[(body['key'] ?? key) as String] = body['value'] as String;
        return FakeLibreChatResponse.json({'updated': true});
      })
      ..on('DELETE', '/api/memories/([^/]+)', (request, match) async {
        await held?.future;
        if (refuses) {
          return FakeLibreChatResponse.json({'error': 'no'}, statusCode: 403);
        }
        memories.remove(Uri.decodeComponent(match.group(1)!));
        return FakeLibreChatResponse.json({'deleted': true});
      })
      // Registered last so it wins over the key route, as the server's own
      // route does.
      ..on('PATCH', '/api/memories/preferences', (request, match) async {
        asked.add((request.data as Map)['memories'] as bool);
        await held?.future;
        if (refuses) {
          return FakeLibreChatResponse.json({'error': 'no'}, statusCode: 403);
        }
        enabled = asked.last;
        return FakeLibreChatResponse.json({'updated': true});
      })
      // The setting is read back from the user's personalization.
      ..on('GET', '/api/user', (request, match) {
        final user = fake.userFor(request);
        if (user == null) {
          return FakeLibreChatResponse.text('Unauthorized', statusCode: 401);
        }
        return FakeLibreChatResponse.json({
          ...user.toJson(),
          'personalization': {'memories': enabled},
        });
      });

    final notifier = container.read(libreChatMemoriesProvider.notifier);
    var state = await container.read(libreChatMemoriesProvider.future);
    check(state.enabled).isTrue();
    check(state.memories.memories.single.key).equals('work');
    check(state.memories.usage).equals(0.04);

    await notifier.save(key: 'tone', value: 'Concise');
    await notifier.save(originalKey: 'work', key: 'job', value: 'Designer');
    state = await container.read(libreChatMemoriesProvider.future);
    check({
      for (final memory in state.memories.memories) memory.key: memory.value,
    }).deepEquals({'tone': 'Concise', 'job': 'Designer'});

    // The server's reason comes back for the page to show.
    Object? refused;
    try {
      await notifier.save(key: 'tone', value: 'Again');
    } catch (error) {
      refused = error;
    }
    check(refused).isA<LibreChatApiException>().has(
      (it) => it.message,
      'message',
    ).equals('Memory with this key already exists.');

    // A delete shows at once, over a list read before the answer, too, and what is
    // refused is back in its place.
    (String, int) left() {
      final now = container.read(libreChatMemoriesProvider).value!.memories;
      return (now.memories.map((it) => it.key).join(' '), now.totalTokens);
    }

    refuses = true;
    final kept = check(notifier.delete('tone')).throws<LibreChatApiException>();
    check(left()).equals(('job', 4));
    await kept;
    check(left()).equals(('tone job', 8));
    refuses = false;
    held = Completer<void>();
    final gone = notifier.delete('tone');
    container.invalidate(libreChatMemoriesProvider);
    await container.read(libreChatMemoriesProvider.future);
    check(left()).equals(('job', 4));
    held.complete();
    await gone;
    await container.read(libreChatMemoriesProvider.future);
    check(left()).equals(('job', 4));

    // So does one that is saved, on top, and a delete of it waits for that.
    String rows() => [
      for (final memory
          in container.read(libreChatMemoriesProvider).value!.memories.memories)
        '${memory.key}=${memory.value}',
    ].join(' ');
    final was = rows();
    refuses = true;
    final over = check(
      notifier.save(originalKey: 'job', key: 'craft', value: 'Potter'),
    ).throws<LibreChatApiException>();
    check(rows()).equals('craft=Potter');
    await over;
    check(rows()).equals(was);
    refuses = false;
    final taken = check(
      notifier.save(key: 'job', value: 'Other'),
    ).throws<LibreChatApiException>();
    check(rows(), because: 'its key is taken').equals(was);
    await taken;
    held = Completer<void>();
    final adding = notifier.save(key: 'tone', value: 'Dry');
    check(rows()).equals('tone=Dry $was');
    container.invalidate(libreChatMemoriesProvider);
    await container.read(libreChatMemoriesProvider.future);
    check(rows()).equals('tone=Dry $was');
    final leaving = notifier.delete('tone');
    check(rows()).equals(was);
    held.complete();
    await Future.wait([adding, leaving]);
    await container.read(libreChatMemoriesProvider.future);
    check(rows()).equals(was);

    // One that is deleted while its new name, or itself, is still to be taken goes
    // whatever becomes of that.
    for (final (original, no) in [('reef', true), ('reef', false), (null, true)]) {
      if (original != null) memories[original] = 'Coral';
      container.invalidate(libreChatMemoriesProvider);
      await container.read(libreChatMemoriesProvider.future);
      held = Completer<void>();
      refusesSaves = no;
      final saving = notifier.save(
        originalKey: original,
        key: 'kelp',
        value: 'Coral',
      )..ignore();
      final leaving = notifier.delete('kelp');
      check(rows()).equals(was);
      held.complete();
      await leaving;
      await saving.then((_) {}, onError: (Object _) {});
      await container.read(libreChatMemoriesProvider.future);
      check(rows(), because: '$original, $no').equals(was);
      refusesSaves = false;
    }

    // A memory that is there already goes itself, whatever is tried over its key.
    for (final original in ['reef', null]) {
      memories.addAll({'reef': 'Coral', 'kelp': 'Forest'});
      container.invalidate(libreChatMemoriesProvider);
      await container.read(libreChatMemoriesProvider.future);
      held = Completer<void>();
      refusesSaves = true;
      notifier.save(originalKey: original, key: 'kelp', value: 'Other').ignore();
      final leaving = notifier.delete('kelp');
      held.complete();
      await leaving;
      refusesSaves = false;
      check(because: '$original', memories.keys)
          .unorderedEquals(['job', 'reef']);
      memories.remove('reef');
    }
    container.invalidate(libreChatMemoriesProvider);
    await container.read(libreChatMemoriesProvider.future);

    // The switch shows at once, over a list read before the answer, too.
    bool? shown() => container.read(libreChatMemoriesProvider).value?.enabled;
    held = Completer<void>();
    final presses = [
      for (final on in [false, true, false]) notifier.setEnabled(on),
    ];
    check(shown()).equals(false);
    container.invalidate(libreChatMemoriesProvider);
    await container.read(libreChatMemoriesProvider.future);
    check(shown()).equals(false);
    held.complete();
    check(await Future.wait(presses)).deepEquals([false, false, true]);
    check(asked).deepEquals([false]);
    refuses = true;
    await check(notifier.setEnabled(true)).throws<LibreChatApiException>();
    check(shown()).equals(false);
    refuses = false;
    state = await container.read(libreChatMemoriesProvider.future);
    check(state.memories.memories.single.key).equals('job');
    check(enabled).isFalse();
    check(state.enabled).isFalse();

    // A write the server accepted reports success even when reading the
    // list back fails; the list shows the error instead.
    fake.on(
      'GET',
      '/api/memories',
      (request, match) =>
          FakeLibreChatResponse.json({'error': 'down'}, statusCode: 503),
    );
    await notifier.save(key: 'city', value: 'Lisbon');
    check(memories['city']).equals('Lisbon');
  });
}
