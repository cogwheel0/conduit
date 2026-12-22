@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show primaryAccountKindProvider, PrimaryAccountKind;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/chats_service_fakes.dart';

/// A new route or new proxy cookies rebuild an account's client within its
/// session.
void main() {
  late PullCountingEngine engine;
  late NotingOwuiApi asked;
  late NotingOwuiApi rebuilt;
  late Object session;
  late ProviderContainer container;
  late ChatsService chats;
  late void Function() rebuild;

  /// The chats the windows were told of by id.
  late List<Object?> told;

  setUp(() {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    engine = PullCountingEngine();
    asked = NotingOwuiApi();
    addTearDown(asked.dispose);
    rebuilt = NotingOwuiApi();
    addTearDown(rebuilt.dispose);
    session = Object();
    var client = asked;
    container = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        modelsProvider.overrideWith(NoModels.new),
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

    expect(asked.toggles, ['rename srv-chat']);
    expect(engine.pulled, ['srv-chat']);
    expect(engine.clients, [same(rebuilt)]);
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

  test('a generated title is never fetched again as another account, however '
      'soon after its save the account changed', () async {
    final afterChange = <int>[];
    // Each turn of the microtasks between the save and the fetch.
    for (var turns = 0; turns < 40; turns++) {
      final asking = session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      asked.whileTitling = () {
        Future<void> later() async {
          for (var i = 0; i < turns; i++) {
            await null;
          }
          session = Object();
          container.invalidate(openWebUiAuthSessionEpochProvider);
        }

        unawaited(later());
      };
      engine.whilePulling = () {
        if (!identical(session, asking)) afterChange.add(turns);
      };

      await chats.generateTitle('srv-chat');
      await pumpEventQueue();
    }

    expect(afterChange, isEmpty);
    // Some changed too late to matter.
    expect(engine.pulled, isNotEmpty);
  });
}
