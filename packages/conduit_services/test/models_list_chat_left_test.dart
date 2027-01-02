import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// This device's chats: the first two reads wait for their word.
final class _Kept extends ChatDatabaseRepository {
  _Kept(this._database)
    : super(openWebUiDatabase: null, directLocalDatabase: _database);

  final AppDatabase _database;
  final reads = <Completer<void>>[];

  @override
  Future<LocatedConversation?> loadConversation(
    String chatId, {
    ChatStorageKind? preferred,
    ConversationParseOffload? offload,
    bool Function(ChatDatabaseLocation location)? locationIsCurrent,
  }) async {
    final read = Completer<void>();
    reads.add(read);
    if (reads.length > 2) read.complete();
    await read.future;
    return LocatedConversation(
      location: ChatDatabaseLocation(
        storage: ChatStorageKind.directLocal,
        database: _database,
      ),
      conversation: await offload!({
        'conversation': {
          'id': chatId,
          'title': 'Tides',
          'created_at': 1,
          'updated_at': 1,
          'chat': {'title': 'Tides', 'messages': const <Object?>[]},
        },
      }),
    );
  }
}

/// A list that is there once [gate] is open.
final class _Gated extends Models {
  _Gated(this.gate);
  final Completer<void> gate;

  @override
  Future<List<core.Model>> build() async {
    await gate.future;
    return const [core.Model(id: 'harbour', name: 'Harbour')];
  }
}

/// A chat's models are asked for, its answer is changed or ended, and they are asked
/// for again, while the first read of the chat still goes on.
void main() {
  test('an earlier read of the chat that ends late leaves the list of its '
      'models be', () async {
    const id = 'direct-local:tides';
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final kept = _Kept(database);
    final gate = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        ...signedOut,
        chatDatabaseRepositoryProvider.overrideWithValue(kept),
        conversationsProvider.overrideWithBuild((_, _) => const []),
        apiServiceProvider.overrideWithValue(null),
        modelsProvider.overrideWith(() => _Gated(gate)),
      ],
    );
    addTearDown(container.dispose);
    final models = ModelsService(container);
    addTearDown(models.dispose);

    container.read(loadConversationProvider(id));
    await pumpEventQueue();
    container.invalidate(loadConversationProvider(id));
    await pumpEventQueue();
    final list = models.list(const ModelListQuery(chatId: id));
    await pumpEventQueue();
    check(kept.reads).length.equals(2);
    // The chat is there, and the list waits for the models.
    kept.reads.last.complete();
    await pumpEventQueue();
    kept.reads.first.complete();
    await pumpEventQueue();
    gate.complete();
    check((await list).models.map((it) => it.id)).deepEquals(['harbour']);
  });
}
