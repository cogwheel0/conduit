@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show primaryAccountKindProvider, PrimaryAccountKind;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Notes the client in use as each chat is pulled.
final class _Engine extends SyncEngine {
  final pulled = <(String, ApiService?)>[];

  /// Runs while a chat is fetched.
  void Function()? whilePulling;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  @override
  Future<Conversation?> pullChatNow(String chatId) async {
    pulled.add((chatId, ref.read(apiServiceProvider)));
    whilePulling?.call();
    return null;
  }
}

final class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const <Conversation>[];
}

final class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const <Folder>[];
}

/// The account's client, noting each change it sends.
final class _Client extends ApiService {
  _Client()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-owui',
          name: 'Garden server',
          url: 'https://garden.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final sent = <String>[];

  /// Runs while the server takes a new title.
  void Function()? whileTitling;

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    whileTitling?.call();
    sent.add('title $id');
  }
}

/// A new route or new proxy cookies rebuild an account's client within its
/// session.
void main() {
  late _Engine engine;
  late _Client asked;
  late _Client rebuilt;
  late Object session;
  late ProviderContainer container;
  late ChatsService chats;
  late void Function() rebuild;

  /// The chats the windows were told of by id.
  late List<Object?> told;

  setUp(() {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    engine = _Engine();
    asked = _Client();
    addTearDown(asked.dispose);
    rebuilt = _Client();
    addTearDown(rebuilt.dispose);
    session = Object();
    var client = asked;
    container = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(_Conversations.new),
        foldersProvider.overrideWith(_Folders.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWith((ref) => client),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
      ],
    );
    addTearDown(container.dispose);
    rebuild = () {
      client = rebuilt;
      container.invalidate(apiServiceProvider);
    };
    told = [];
    final events = EventBus()
      ..tap((event, _, payload) {
        if (event == ConduitEventSpecs.chatsChanged.name &&
            payload['chatId'] != null) {
          told.add(payload['chatId']);
        }
      });
    chats = ChatsService(
      container,
      events: events,
      now: () => DateTime(2026, 11, 9, 12),
    );
  });

  test('a chat renamed while its account\'s client was rebuilt is fetched '
      'again through the new client', () async {
    asked.whileTitling = rebuild;

    await chats.rename('srv-chat', 'Seed swap');

    expect(asked.sent, ['title srv-chat']);
    expect(engine.pulled, [('srv-chat', rebuilt)]);
    expect(told, ['srv-chat']);
  });

  test('the windows are told of a rename when the client is rebuilt during '
      'the fetch after it', () async {
    engine.whilePulling = rebuild;

    await chats.rename('srv-chat', 'Seed swap');

    expect(told, ['srv-chat']);
  });

  test('the windows are not told of a rename when the account changes during '
      'the fetch after it', () async {
    engine.whilePulling = () {
      session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    };

    await chats.rename('srv-chat', 'Seed swap');

    expect(told, isEmpty);
  });
}
