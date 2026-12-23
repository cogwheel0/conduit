import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Open extends ActiveConversationNotifier {
  _Open(this.chatId);

  final String? chatId;

  @override
  Conversation? build() => chatId == null
      ? null
      : Conversation(
          id: chatId!,
          title: 'New Chat',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        );
}

ChatRows _rows(String id) => ChatRows(
  chat: ChatRowData(
    id: id,
    title: 'Tide tables',
    currentMessageId: null,
    createdAt: 1,
    updatedAt: 1,
  ),
  messages: const [],
  blobHadTitle: true,
  blobTitleValue: 'Tide tables',
  blobHadHistory: true,
  historyHadMessages: true,
  historyHadCurrentId: true,
);

void main() {
  late AppDatabase server;
  late AppDatabase device;

  setUp(() {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    server = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    addTearDown(() async {
      await server.close();
      await device.close();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned;
    });
  });

  Future<String?> openable(String chatId, {String? open}) {
    final container = ProviderContainer(
      overrides: [
        activeConversationProvider.overrideWith(() => _Open(open)),
        chatDatabaseRepositoryProvider.overrideWithValue(
          ChatDatabaseRepository(
            openWebUiDatabase: server,
            directLocalDatabase: device,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    return openableChatId(container, chatId);
  }

  // A temporary chat and a stored chat its server has not made yet have ids
  // of the same shape: only the store and the open chat tell them apart.
  test('a temporary chat opens only while it is the open one', () async {
    check(await openable('local:s1:harbour')).isNull();
    check(await openable('local:s1:harbour', open: 'tides')).isNull();
    check(
      await openable('local:s1:harbour', open: 'local:s1:harbour'),
    ).equals('local:s1:harbour');
  });

  test('a stored chat opens under the id it goes by now', () async {
    check(await openable('tides')).equals('tides');

    await server.chatsDao.upsertServerChat(rows: _rows('local:tides'));
    check(await openable('local:tides')).equals('local:tides');

    await server.chatsDao.upsertServerChat(rows: _rows('kiln-log'));
    await server.syncMetaDao.setChatRemapTarget('local:kiln', 'kiln-log');
    check(await openable('local:kiln')).equals('kiln-log');
  });
}
