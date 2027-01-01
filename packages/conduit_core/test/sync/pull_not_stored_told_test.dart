import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

final class _Lines implements LogSink {
  final lines = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add(message);
}

/// Nobody sees a chat that a pull read and did not store: its log says why, once, and
/// not what the chat is called.
void main() {
  for (final (reason, makes)
      in <(String?, Future<void> Function(FakeSyncApiClient, AppDatabase)?)>[
        (null, null),
        ('missing', (client, _) async => client.nullChatIds.add('chat-kite')),
        ('reading', (client, _) async => client.failChatIds.add('chat-kite')),
        (
          'storing',
          (_, db) => db.customStatement(
            'CREATE TRIGGER full BEFORE INSERT ON chats '
            "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
          ),
        ),
        ('anothers', null),
      ]) {
    test(
      'a chat that is ${reason == null ? 'stored' : 'not stored: $reason'}',
      () async {
        final log = _Lines();
        DebugLogger.sink = log;
        addTearDown(() => DebugLogger.sink = const NullLogSink());
        final server = FakeOpenWebUiServer();
        final client = FakeSyncApiClient(server);
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        server.seedChat(
          id: 'chat-kite',
          blob: const {
            'title': 'Kite festival',
            'history': {'messages': {}},
          },
          createdAt: 100,
          updatedAt: 100,
        );
        await makes?.call(client, db);
        await PullSync(
          client: client,
          db: db,
          locks: ConversationLocks(),
          readerAccountId: () =>
              reason == 'anothers' ? 'rae' : FakeOpenWebUiServer.userId,
        ).run();

        check(await db.chatsDao.getChat('chat-kite'))
            .which((it) => reason == null ? it.isNotNull() : it.isNull());
        final told = log.lines.where(
          (line) => line.contains('chatId=chat-kite'),
        );
        check([
          for (final line in told)
            RegExp('reason=([a-z]+)').firstMatch(line)?[1],
        ]).deepEquals([?reason]);
        check(told.where((line) => line.contains('Kite festival'))).isEmpty();
      },
    );
  }
}
