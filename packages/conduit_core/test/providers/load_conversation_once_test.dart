import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show LibreChatAccountChangedException;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/read_settled.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Log extends NullLogSink {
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
  }) => lines.add('$scope $message');
}

/// A device's own chats, each read of which waits for its word.
final class _Kept extends ChatDatabaseRepository {
  _Kept(this._database)
    : super(openWebUiDatabase: null, directLocalDatabase: _database);

  final AppDatabase _database;

  final reads = <Completer<String>>[];

  @override
  Future<LocatedConversation?> loadConversation(
    String chatId, {
    ChatStorageKind? preferred,
    ConversationParseOffload? offload,
    bool Function(ChatDatabaseLocation location)? locationIsCurrent,
  }) async {
    final read = Completer<String>();
    reads.add(read);
    final title = await read.future;
    return LocatedConversation(
      location: ChatDatabaseLocation(
        storage: ChatStorageKind.directLocal,
        database: _database,
      ),
      // Put together off this thread, as the rows are.
      conversation: await offload!({
        'conversation': {
          'id': chatId,
          'title': title,
          'created_at': 1,
          'updated_at': 1,
          'chat': {'title': title, 'messages': const <Object?>[]},
        },
      }),
    );
  }
}

void main() {
  const id = 'direct-local:tides';

  ({ProviderContainer container, _Kept kept}) device() {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final kept = _Kept(database);
    final container = ProviderContainer(
      overrides: [
        chatDatabaseRepositoryProvider.overrideWithValue(kept),
        conversationsProvider.overrideWithBuild((_, _) => const []),
        apiServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    return (container: container, kept: kept);
  }

  test('a load that is asked for anew while it reads is no failure: who waits '
      'gets the newer one', () async {
    final log = _Log();
    DebugLogger.sink = log;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    final (:container, :kept) = device();
    final asked = loadConversationOnce(container, id);
    await pumpEventQueue();
    container.invalidate(loadConversationProvider(id));
    await pumpEventQueue();
    check(kept.reads).length.equals(2);
    kept.reads.first.complete('Older');
    await pumpEventQueue();
    kept.reads.last.complete('Newer');
    check((await asked).title).equals('Newer');
    check(log.lines.where((it) => it.contains('load-failed'))).isEmpty();
  });

  for (final (how, load)
      in <(String, Future<Conversation> Function(ProviderContainer))>[
        ('its first answer', (app) => loadConversationOnce(app, id)),
        (
          'it settled',
          (app) => readSettled(app, loadConversationProvider(id).future),
        ),
      ]) {
    test('a load that nobody waits for any more, and that ends late, takes '
        'nothing from who reads the chat now: $how', () async {
      final (:container, :kept) = device();
      // Somebody asked and left, and the chat changed.
      container.read(loadConversationProvider(id));
      await pumpEventQueue();
      container.invalidate(loadConversationProvider(id));
      await pumpEventQueue();

      Object? told;
      load(container).then<void>(
        (chat) => told = chat.title,
        onError: (Object error) => told = error,
      );
      final shown = container.listen(loadConversationProvider(id), (_, _) {});
      await pumpEventQueue();
      check(kept.reads).length.equals(2);
      kept.reads.first.complete('Older');
      await pumpEventQueue();
      check(shown.closed).isFalse();
      kept.reads.last.complete('Newer');
      await pumpEventQueue();
      check(told).equals('Newer');
      check(shown.read().value?.title).equals('Newer');
    });
  }

  for (final (name, retry) in <(String, Duration? Function(int, Object)?)>[
    ('tried again', null),
    ('not tried again', (_, _) => null),
  ]) {
    test('a load that fails twice with the very same error answers both times, '
        '$name', () async {
      final container = ProviderContainer(
        retry: retry,
        overrides: [
          loadConversationProvider('chat-1').overrideWith((ref) async {
            await Future<void>.value();
            throw const LibreChatAccountChangedException();
          }),
        ],
      );
      addTearDown(container.dispose);
      // Somebody else shows the chat, so the first failure is kept.
      container.listen(loadConversationProvider('chat-1'), (_, _) {});
      for (var load = 0; load < 2; load++) {
        container.invalidate(loadConversationProvider('chat-1'));
        Object? why;
        loadConversationOnce(
          container,
          'chat-1',
        ).then<void>((_) {}, onError: (Object error) => why = error);
        await pumpEventQueue();
        check(
          because: 'load $load',
          why,
        ).isA<LibreChatAccountChangedException>();
      }
    });
  }
}
