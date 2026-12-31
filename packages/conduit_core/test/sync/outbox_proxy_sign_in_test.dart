/// A sign-in proxy in front of the server that turns the app away has refused
/// no change: the outbox keeps it, without counting a failed try, asks nothing
/// more while the proxy asks, and sends it once let through (#2312). Any other
/// refusal is the server's last word, as without a proxy.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/folders_dao.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/chat/services/request_completion_runner.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart' show ChatRefusal;
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

part 'outbox_proxy_sign_in_server.dart';

const _chatId = 'chat-heron';
const _completions = '/api/chat/completions';
const _whoIsSignedIn = '/api/v1/auths/';

Map<String, Object?> _stored(String id, {bool question = false}) => {
  'id': id,
  'parentId': question ? null : 'q1',
  'childrenIds': question ? ['a1', 'a2'] : <String>[],
  'role': question ? 'user' : 'assistant',
  'content': question ? 'Do herons fly?' : '',
  'timestamp': 1,
};

final _chat = {
  'id': _chatId,
  'user_id': FakeOpenWebUiServer.userId,
  'title': 'Herons',
  'updated_at': 1,
  'created_at': 1,
  'chat': {
    'title': 'Herons',
    'history': {
      'currentId': 'a1',
      'messages': {
        'q1': _stored('q1', question: true),
        'a1': _stored('a1'),
        'a2': _stored('a2'),
      },
    },
  },
};

/// The client in use; none while the account's server is read again.
final class _Client extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  void use(ApiService? client) => state = client;
}

final class _StorageReady extends Notifier<bool> {
  @override
  bool build() => true;

  void say(bool ready) => state = ready;
}

final _storageReady = NotifierProvider<_StorageReady, bool>(_StorageReady.new);

final class _FakeClock implements SyncClock {
  const _FakeClock();

  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

final _client = NotifierProvider<_Client, ApiService?>(_Client.new);

final class _Socket extends SocketService {
  _Socket(this.sessionId)
    : super(
        serverConfig: const ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://a.example',
        ),
      );

  @override
  bool get isConnected => true;
  @override
  final String? sessionId;
  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => true;
}

final class _Recovery implements SyncEntityAdapter, ParkedOpRecovery {
  int looks = 0;

  @override
  Future<bool> rearmRecoverable({required int nowEpochSeconds}) async {
    looks++;
    return false;
  }

  @override
  bool ownsKind(OutboxKind kind) => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

final class _NoCompletion implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) => throw UnimplementedError();
}

final class _Open extends ActiveConversationNotifier {
  @override
  Conversation? build() => withChatStorageProvenance(
    Conversation(
      id: _chatId,
      title: 'Herons',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      messages: _transcript,
    ),
    ChatStorageKind.openWebUi,
  );
}

final class _Transcript extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => _transcript;
}

final _transcript = [
  ChatMessage(
    id: 'q1',
    role: 'user',
    content: 'Do herons fly?',
    timestamp: DateTime.utc(2026),
  ),
  ChatMessage(
    id: 'a1',
    role: 'assistant',
    content: '',
    timestamp: DateTime.utc(2026),
    model: 'model-0',
    isStreaming: true,
  ),
];

/// LibreChat has the Chats tab.
final class _LibreChat implements PrimarySync {
  @override
  bool get canSync => true;
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
  @override
  Future<void> drainNow() async {}
  @override
  Future<void> drainOutbox() async {}
  @override
  Future<void> reconcileNow() async {}
  @override
  Future<Conversation?> pullChatNow(String chatId) async => null;
}

const _slots = [
  ComparisonSlotSnapshot(
    assistantMessageId: 'a1',
    model: 'model-0',
    modelIdx: 0,
  ),
  ComparisonSlotSnapshot(
    assistantMessageId: 'a2',
    model: 'model-1',
    modelIdx: 1,
  ),
];

Map<String, dynamic> _message({bool compared = false, bool queue = false}) =>
    RequestCompletionPayload(
      assistantMessageId: 'a1',
      queue: queue,
      model: 'model-0',
      comparison: compared
          ? const ComparisonGroupSnapshot(userMessageId: 'q1', slots: _slots)
          : null,
    ).toJson();

Future<void> _pin(AppDatabase db) => db.chatsDao.updateEnvelopeWithOutbox(
  _chatId,
  pinned: const Value(true),
  enqueue: true,
);

/// A note of the account's own, or shared with it to write in.
Future<void> _storeNote(AppDatabase db, {bool shared = false, int at = 1}) => db
    .into(db.notes)
    .insert(
      NotesCompanion.insert(
        id: 'n1',
        title: 'Reeds',
        createdAt: 1,
        updatedAt: 1,
        serverUpdatedAt: Value(at),
        rawExtra: Value(
          jsonEncode({
            'user_id': shared ? 'ben' : FakeOpenWebUiServer.userId,
            'write_access': true,
          }),
        ),
      ),
    );

Future<void> _storeFolder(AppDatabase db) => db
    .into(db.folders)
    .insert(
      FoldersCompanion.insert(
        id: 'f1',
        name: 'Marsh',
        createdAt: 1,
        updatedAt: 1,
      ),
    );

void main() {
  for (final (what, path) in [
    ('is read first', '/api/v1/notes/n1'),
    ('is saved', '/api/v1/notes/n1/update'),
  ]) {
    for (final own in [false, true]) {
      _queued(
        'a text whose note $what is ${own ? 'not sent again' : 'kept to be sent'} '
        'after a 404 of ${own ? 'the server' : 'a proxy without it'}',
        (server, op, drain, _) async {
          final left = await op();
          own ? check(left).isNull() : check(left).isNotNull();
          check(server.note).isNotNull()
            ..has((it) => it.dirtyData, 'dirtyData').isTrue()
            ..has((it) => it.data, 'data').contains('Reeds sway');
          server
            ..asksFrom = null
            ..proxyAsks = false
            ..arrived.clear();
          await Future<void>.delayed(const Duration(minutes: 10));
          await drain();
          check(await op()).isNull();
          check(server.arrived.contains('POST /api/v1/notes/n1/update'))
              .equals(!own);
          check(server.note!.dirtyData).equals(own);
        },
        given: (server) => server
          ..asksFrom = path
          ..asksWith = 404
          ..asksType = own ? 'application/json' : 'text/plain'
          ..asksSaying = own
              ? '{"detail":"We could not find what you\'re looking for :/"}'
              : '404 page not found',
        queue: (db) async {
          await _storeNote(db, at: 2);
          await db.notesDao.updateNoteWithOutbox(
            'n1',
            data: Value(
              jsonEncode({
                'content': {'json': null, 'html': '', 'md': 'Reeds sway'},
              }),
            ),
            localUpdatedAtNs: 3,
            enqueue: true,
          );
        },
      );
    }
  }

  // Any address answers so while the server behind the proxy is stopped.
  Future<void> folder(
    AppDatabase db,
    Future<void> Function(FoldersDao folders) change,
  ) async {
    await _storeFolder(db);
    await change(db.foldersDao);
  }

  Future<void> chat(
    AppDatabase db, {
    Value<String> title = const Value.absent(),
    Value<String?> folderId = const Value.absent(),
    Value<bool> archived = const Value.absent(),
  }) => db.chatsDao.updateEnvelopeWithOutbox(
    _chatId,
    title: title,
    folderId: folderId,
    archived: archived,
    enqueue: true,
  );

  const readsChat = 'GET /api/v1/chats/$_chatId';
  final writes =
      <(String, Future<void> Function(AppDatabase), String, String?)>[
        (
          'a deleted note',
          (db) async {
            await _storeNote(db);
            await db.notesDao.tombstoneWithOutbox('n1');
          },
          'DELETE /api/v1/notes/n1/delete',
          null,
        ),
        (
          'a pinned note',
          (db) async {
            await _storeNote(db);
            await db.notesDao.pinNoteWithOutbox('n1', desiredPinned: true);
          },
          'POST /api/v1/notes/n1/pin',
          'GET /api/v1/notes/n1',
        ),
        (
          'a deleted chat',
          (db) => db.chatsDao.tombstoneWithOutbox(_chatId),
          'DELETE /api/v1/chats/$_chatId',
          null,
        ),
        (
          'a renamed chat',
          (db) => chat(db, title: const Value('Egrets')),
          'POST /api/v1/chats/$_chatId',
          readsChat,
        ),
        ('a pinned chat', _pin, 'POST /api/v1/chats/$_chatId/pin', readsChat),
        (
          'a pinned chat whose pin is read first',
          _pin,
          'GET /api/v1/chats/$_chatId/pinned',
          null,
        ),
        (
          'an archived chat',
          (db) => chat(db, archived: const Value(true)),
          'POST /api/v1/chats/$_chatId/archive',
          readsChat,
        ),
        (
          'a chat moved to a folder',
          (db) async {
            await _storeFolder(db);
            await chat(db, folderId: const Value('f1'));
          },
          'POST /api/v1/chats/$_chatId/folder',
          readsChat,
        ),
        (
          'a deleted message',
          (db) => db.outboxDao.enqueue(
            kind: OutboxKind.deleteMessages,
            chatId: _chatId,
            payload: const {
              kDeleteMessagesIdsKey: ['a2'],
            },
          ),
          'DELETE /api/v1/chats/$_chatId/messages/a2',
          null,
        ),
        (
          'a renamed folder',
          (db) => folder(
            db,
            (it) => it.upsertFolderWithOutbox(
              id: 'f1',
              name: 'Fen',
              createIfAbsent: false,
            ),
          ),
          'POST /api/v1/folders/f1/update',
          null,
        ),
        (
          'a moved folder',
          (db) => folder(
            db,
            (it) => it.upsertFolderWithOutbox(
              id: 'f1',
              parentId: const Value(null),
              createIfAbsent: false,
            ),
          ),
          'POST /api/v1/folders/f1/update/parent',
          null,
        ),
        (
          'an opened folder',
          (db) => folder(
            db,
            (it) => it.setFolderExpandedWithOutbox(id: 'f1', isExpanded: true),
          ),
          'POST /api/v1/folders/f1/update/expanded',
          null,
        ),
        (
          'a deleted folder',
          (db) => folder(db, (it) => it.tombstoneFolderWithOutbox('f1')),
          'DELETE /api/v1/folders/f1',
          null,
        ),
      ];
  for (final (what, queue, sent, letThrough) in writes) {
    _queued(
      '$what waits while a proxy without its server answers 404, and goes '
      'once that is back',
      queue: queue,
      given: (server) => server
        ..asksFrom = sent.split(' ').last
        ..letThrough = letThrough
        ..asksWith = 404
        ..asksType = 'text/plain'
        ..asksSaying = '404 page not found',
      (server, op, drain, _) async {
        // Still queued, or just being tried again.
        check(await op())
            .isNotNull()
            .has((it) => it.status, 'status')
            .not((it) => it.equals(OutboxStatus.failed));
        check(server.folder != null).equals(what.contains('folder'));
        server
          ..asksFrom = null
          ..proxyAsks = false
          ..arrived.clear();
        await Future<void>.delayed(const Duration(minutes: 10));
        await drain();
        check(await op()).isNull();
        check(server.arrived).contains(sent);
      },
    );
  }

  for (final (what, queue, sent, _) in writes) {
    if (sent.startsWith('GET')) continue;
    // A move's 404 is about the folder.
    final thing = sent.endsWith('/folder')
        ? '/api/v1/folders/f1'
        : '/api/v1/${sent.split('/').skip(3).take(2).join('/')}';
    _queued(
      '$what goes out once, and what it is for is read before it goes again',
      kind: OutboxKind.updateChat,
      queue: queue,
      given: (server) {
        var refused = false;
        // The server is back just after.
        server.gone = (it) =>
            !refused && (refused = '${it.method} ${it.uri.path}' == sent);
      },
      (server, op, drain, _) async {
        await Future<void>.delayed(const Duration(minutes: 1));
        check(await op()).isNull();
        check(server.pages).deepEquals([sent]);
        // Else it could go over what somebody else changed in between.
        final since = server.arrived.sublist(server.refusedAfter!);
        check(since.takeWhile((it) => it != sent)).contains('GET $thing');
        check(since.where((it) => it == sent)).length.isLessThan(2);
      },
    );
  }

  // A 404 for the delete itself can also be a server without that route, for
  // which the chat is written without the message. The proxy answers that too.
  const deletesA2 = 'DELETE /api/v1/chats/$_chatId/messages/a2';
  var refusedLast = 0;
  _queued(
    'a deleted message refused both ways is read again before it goes again',
    kind: OutboxKind.deleteMessages,
    payload: const {
      kDeleteMessagesIdsKey: ['a2'],
    },
    given: (server) {
      final refuses = {deletesA2, 'POST /api/v1/chats/$_chatId'};
      server.gone = (it) {
        final refused = refuses.remove('${it.method} ${it.uri.path}');
        if (refused) refusedLast = server.arrived.length;
        return refused;
      };
    },
    (server, op, drain, _) async {
      await Future<void>.delayed(const Duration(minutes: 1));
      check(await op()).isNull();
      check(server.pages).length.equals(2);
      final since = server.arrived.sublist(refusedLast);
      check(since).contains(deletesA2);
      check(since.takeWhile((it) => it != deletesA2)).contains(readsChat);
      check(since.where((it) => it == deletesA2)).length.equals(1);
    },
  );

  // A proxy that puts a page of its own in the place of every error, in front
  // of a server that runs: what is gone there is gone.
  late AppDatabase here;
  Future<List<String>> waiting() async => [
    for (final op in await here.select(here.outboxOps).get()) op.kind,
  ];
  Future<void> newChatInFolder(AppDatabase db) async {
    await _storeFolder(db);
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'local:new',
            title: 'Bitterns',
            createdAt: 1,
            updatedAt: 1,
            folderId: const Value('f1'),
            bodySynced: const Value(true),
          ),
        );
    for (final (index, id) in ['q9', 'a9'].indexed) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              chatId: 'local:new',
              parentId: Value(index == 0 ? null : 'q9'),
              role: index == 0 ? 'user' : 'assistant',
              content: index == 0 ? 'Do bitterns boom?' : '',
              createdAt: 1,
              orderIndex: index,
              payload: '{}',
            ),
          );
    }
    await db.outboxDao.enqueue(
      kind: OutboxKind.createChat,
      chatId: 'local:new',
      contentHash: 'invented',
    );
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: 'local:new',
      payload: {..._message(), 'assistantMessageId': 'a9'},
    );
  }

  bool inFolder(RequestOptions request) =>
      request.uri.path.startsWith('/api/v1/folders/f1') ||
      request.uri.path == '/api/v1/chats/new' &&
          (request.data as Map)['folder_id'] != null;

  for (final (what, queue, gone)
      in <
        (
          String,
          Future<void> Function(AppDatabase),
          bool Function(RequestOptions),
        )
      >[
        (
          'a deleted chat',
          (db) => db.chatsDao.tombstoneWithOutbox(_chatId),
          (it) => it.uri.path == '/api/v1/chats/$_chatId',
        ),
        (
          'a deleted note',
          (db) async {
            await _storeNote(db);
            await db.notesDao.tombstoneWithOutbox('n1');
          },
          (it) => it.uri.path.startsWith('/api/v1/notes/n1'),
        ),
        (
          'a pinned note, and its new title behind that,',
          (db) async {
            await _storeNote(db);
            await db.notesDao.pinNoteWithOutbox('n1', desiredPinned: true);
            await db.notesDao.updateNoteWithOutbox(
              'n1',
              title: const Value('Sedges'),
              localUpdatedAtNs: 3,
              enqueue: true,
            );
          },
          (it) => it.uri.path.startsWith('/api/v1/notes/n1'),
        ),
        (
          'a renamed folder',
          (db) => folder(
            db,
            (it) => it.upsertFolderWithOutbox(
              id: 'f1',
              name: 'Fen',
              createIfAbsent: false,
            ),
          ),
          inFolder,
        ),
      ]) {
    _queued(
      '$what waits no longer when it is gone on a server whose proxy puts a '
      'page in the place of its 404',
      queue: (db) => queue(here = db),
      given: (server) => server.gone = gone,
      (server, op, drain, _) async {
        check(await waiting()).isEmpty();
        check(server.pages).isNotEmpty();
        check(server.configs).isGreaterThan(0);
        check(await here.foldersDao.getFolder('f1')).isNull();
      },
    );
  }

  _queued(
    'a message in a new chat goes out, outside its folder, when that is gone '
    'on a server whose proxy puts a page in the place of its 404',
    queue: (db) => newChatInFolder(here = db),
    given: (server) => server.gone = inFolder,
    (server, op, drain, _) async {
      check(server.madeIn).deepEquals([null]);
      check(server.arrived).contains('POST $_completions');
      check(await waiting()).isEmpty();
    },
  );

  /// Renames the chat, and sends its message after that.
  Future<void> renameAndSend(AppDatabase db) async {
    here = db;
    await db.chatsDao.updateEnvelopeWithOutbox(
      _chatId,
      title: const Value('Egrets'),
      enqueue: true,
    );
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: _chatId,
      payload: _message(),
    );
  }

  _queued(
    'a change of a chat, and a message after it, come to an end when the chat '
    'is gone on a server whose proxy puts a page in the place of its 401',
    queue: renameAndSend,
    given: (server) =>
        server.hidden = (it) =>
            it.uri.path.startsWith('/api/v1/chats/$_chatId'),
    (server, op, drain, _) async {
      await drain();
      check(server.told).deepEquals(['${ChatRefusal.gone} Egrets']);
      final ops = await here.select(here.outboxOps).get();
      check(ops.first.status).equals(OutboxStatus.failed);
      // It is shown as held up by a change that was refused.
      check(queuedCompletionDisplaysOf(ops, isOnline: true)['a1'])
          .isNotNull()
          .has((it) => it.changeRefused, 'waits behind a refused change')
          .isTrue();
      check(server.arrived).not((it) => it.contains('POST $_completions'));
    },
  );

  _queued(
    'they wait while such a proxy hides that no chat is shown to the account, '
    'and go out after that',
    queue: renameAndSend,
    given: (server) =>
        server.hidden = (it) => it.uri.path.startsWith('/api/v1/chats/'),
    (server, op, drain, _) async {
      await drain();
      check(server.told).isEmpty();
      check(await waiting()).length.equals(2);
      // Still queued, or just being tried again.
      check(await op())
          .isNotNull()
          .has((it) => it.status, 'status')
          .not((it) => it.equals(OutboxStatus.failed));
      server.hidden = null;
      await Future<void>.delayed(const Duration(minutes: 10));
      check(await waiting()).isEmpty();
      check(server.arrived).contains('POST $_completions');
      check(server.told).isEmpty();
    },
  );

  _queued(
    'a change the account may no longer make in a chat it still sees is not '
    'told as a chat that is gone',
    queue: renameAndSend,
    given: (server) =>
        server.hidden = (it) =>
            it.method == 'POST' && it.uri.path == '/api/v1/chats/$_chatId',
    (server, op, drain, _) async {
      await drain();
      check(server.told).deepEquals(['${ChatRefusal.changed} Egrets']);
    },
  );

  _queued(
    'a chat deleted elsewhere goes when a proxy puts a page in the place of '
    'the server\'s 401',
    queue: (db) async => here = db,
    given: (server) =>
        server.hidden = (it) => it.uri.path == '/api/v1/chats/$_chatId',
    (server, op, drain, _) async {
      await server.reconcile();
      check(await here.chatsDao.getChat(_chatId)).isNull();
    },
  );

  _queued(
    'a chat that seems gone behind such a proxy stays with a change and a '
    'message that were not sent',
    queue: renameAndSend,
    given: (server) =>
        server.hidden = (it) => it.uri.path == '/api/v1/chats/$_chatId',
    (server, op, drain, _) async {
      await server.reconcile();
      check(await here.chatsDao.getChat(_chatId))
          .isNotNull()
          .has((it) => it.title, 'title')
          .equals('Egrets');
      check(await waiting()).deepEquals([
        OutboxKind.updateChat.name,
        OutboxKind.requestCompletion.name,
      ]);
    },
  );

  _queued(
    'a change goes to a server that came back as it was asked whether it runs',
    queue: (db) async {
      here = db;
      await _storeNote(db);
      await db.notesDao.tombstoneWithOutbox('n1');
    },
    given: (server) => server
      ..gone = ((_) => false)
      ..stopped = true
      ..onConfig = () => server.stopped = false,
    (server, op, drain, _) async {
      check(
        server.pages,
      ).deepEquals(['DELETE /api/v1/notes/n1/delete', 'GET /api/v1/notes/n1']);
      await Future<void>.delayed(const Duration(minutes: 1));
      check(server.arrived).contains('DELETE /api/v1/notes/n1/delete');
      check(await waiting()).isEmpty();
    },
  );

  _queued(
    'the words written in a note gone on a server whose proxy puts a page in '
    'the place of its 404 end in a copy, which goes out',
    queue: (db) async {
      here = db;
      await _storeNote(db, at: 2);
      await db.notesDao.updateNoteWithOutbox(
        'n1',
        data: Value(
          jsonEncode({
            'content': {'json': null, 'html': '', 'md': 'Reeds sway'},
          }),
        ),
        localUpdatedAtNs: 3,
        enqueue: true,
      );
    },
    given: (server) =>
        server.gone = (it) => it.uri.path.startsWith('/api/v1/notes/n1'),
    (server, op, drain, _) async {
      check(await waiting()).isEmpty();
      await server.reconcile();
      check(await here.notesDao.getNote('n1')).isNull();
      final copy = (await here.select(here.notes).get()).single;
      check(copy.isConflictCopy).isTrue();
      check(copy.data).contains('Reeds sway');
      await drain();
      check(server.arrived).contains('POST /api/v1/notes/create');
    },
  );

  for (final stopped in [false, true]) {
    _queued(
      'many notes deleted elsewhere at once ${stopped ? 'stay while the '
                'server is stopped' : 'go when a proxy puts a page in the '
                'place of the server\'s 404'}',
      queue: (db) async {
        here = db;
        for (var i = 0; i < 8; i++) {
          await db
              .into(db.notes)
              .insert(
                NotesCompanion.insert(
                  id: 'many-$i',
                  title: 'Reeds $i',
                  createdAt: 1,
                  updatedAt: 1,
                  serverUpdatedAt: const Value(1),
                ),
              );
        }
      },
      given: (server) => server.gone = (it) =>
          it.uri.path.startsWith('/api/v1/notes/many-') ||
          stopped && it.uri.path == '/api/config',
      (server, op, drain, _) async {
        final before = await here.syncMetaDao.getNotesLastFullReconcileAt();
        await server.reconcile();
        check(await here.select(here.notes).get()).length
            .equals(stopped ? 8 : 0);
        final last = await here.syncMetaDao.getNotesLastFullReconcileAt();
        check(last > before).equals(!stopped);
        // Five to begin with, as so many at once are unlikely, then each.
        check(server.configs).equals(stopped ? 1 : 2 * (5 + 8));
      },
    );
  }

  for (final stopped in [false, true]) {
    _queued(
      'a note deleted elsewhere ${stopped ? 'stays while the server is '
                'stopped' : 'goes when a proxy puts a page in the place of the '
                'server\'s 404'}',
      queue: (db) => _storeNote(db),
      given: (server) => server.gone = (it) =>
          it.uri.path == '/api/v1/notes/n1' ||
          stopped && it.uri.path == '/api/config',
      (server, op, drain, _) async {
        await op();
        check(server.note).isNotNull();
        await server.reconcile();
        await op();
        check(server.pages).contains('GET /api/v1/notes/n1');
        check(server.note != null).equals(stopped);
      },
    );
  }

  final changes = <String, (OutboxKind, Map<String, dynamic>?, String, String)>{
    'a message': (
      OutboxKind.requestCompletion,
      _message(),
      _completions,
      'POST $_completions',
    ),
    'a message in the open chat': (
      OutboxKind.requestCompletion,
      _message(),
      _completions,
      'POST $_completions',
    ),
    'a message met by a page': (
      OutboxKind.requestCompletion,
      _message(),
      _completions,
      'POST $_completions',
    ),
    'a message met by a redirect': (
      OutboxKind.requestCompletion,
      _message(),
      _completions,
      'POST $_completions',
    ),
    'a message in the open chat met by a redirect': (
      OutboxKind.requestCompletion,
      _message(),
      _completions,
      'POST $_completions',
    ),
    'a message to two models met by a redirect': (
      OutboxKind.requestCompletion,
      _message(compared: true),
      _completions,
      'POST $_completions',
    ),
    'a deleted chat met by a redirect': (
      OutboxKind.deleteChat,
      null,
      '/api/v1/chats/$_chatId',
      'DELETE /api/v1/chats/$_chatId',
    ),
    'a message to two models': (
      OutboxKind.requestCompletion,
      _message(compared: true),
      _completions,
      'POST $_completions',
    ),
    'a message whose settings are not read': (
      OutboxKind.requestCompletion,
      _message(),
      '/api/v1/users/user/settings',
      'POST $_completions',
    ),
    'a deleted chat': (
      OutboxKind.deleteChat,
      null,
      '/api/v1/chats/$_chatId',
      'DELETE /api/v1/chats/$_chatId',
    ),
  };
  // Its chat is saved, but the request for the answer goes on to https: only a
  // proxy in front of a few addresses does that, and it is the same wait.
  for (final MapEntry(key: what, value: payload) in {
    'a message': _message(),
    'a message to two models': _message(compared: true),
  }.entries) {
    _queued(
      '$what a server takes at its https address only waits, however long, '
      'and goes once it is saved there',
      url: 'http://a.example',
      payload: payload,
      proxyCookie: false,
      given: (server) => server.httpsOnly = _completions,
      (server, op, drain, useAnotherClient) async {
        for (var tries = 0; tries < 8; tries++) {
          final waiting = (await op())!;
          check(waiting.status).equals(OutboxStatus.pending);
          check(waiting.lastError).equals(kHttpsOnlyError);
          await Future<void>.delayed(const Duration(minutes: 6));
          await drain();
        }
        check(server.arrived).not((it) => it.contains('POST $_completions'));

        server.url = 'https://a.example';
        await useAnotherClient();
        // A second try looks for the first one's answer before it asks.
        await Future<void>.delayed(const Duration(minutes: 1));
        check(await op()).isNull();
        check(server.arrived.where((it) => it == 'POST $_completions')).length
            .equals(1);
      },
    );
  }

  // The request a redirect turned away was never made: the next one does not
  // look for its answer, and asks for what it asked for.
  for (final open in [false, true]) {
    final where = open ? ' in the open chat' : '';
    for (final (version, path) in [
      (null, _completions),
      // It saves the chat again before it asks.
      ('0.8.12', '/api/v1/chats/$_chatId'),
    ]) {
      _queued(
        'a message$where whose $path is sent on to https by a server that does '
        'not say what it took goes at its https address',
        url: 'http://a.example',
        // Asked to queue, it reads the server's version first.
        payload: _message(queue: version != null),
        proxyCookie: false,
        open: open,
        socketSession: null,
        given: (server) => server
          ..httpsOnly = path
          ..version = version,
        (server, op, drain, useAnotherClient) async {
          check((await op())!.lastError).equals(kHttpsOnlyError);
          server.url = 'https://a.example';
          await useAnotherClient();
          await Future<void>.delayed(const Duration(minutes: 1));
          check(await op()).isNull();
          check(server.asksToQueue).length.equals(1);
        },
      );
    }
    for (final asks in [false, true]) {
      _queued(
        'a message$where sent on to https still asks to be queued at its https '
        'address${asks ? ', after the sign-in its proxy asks for' : ''}',
        url: 'http://a.example',
        payload: _message(queue: true),
        proxyCookie: asks,
        open: open,
        given: (server) => server
          ..httpsOnly = _completions
          ..version = '0.13.5'
          ..asksFrom = asks ? _whoIsSignedIn : null,
        (server, op, drain, signInAtProxy) async {
          check(server.requests).contains(_completions);
          check((await op())!.lastError)
              .equals(asks ? 'offline' : kHttpsOnlyError);
          server.url = 'https://a.example';
          await signInAtProxy();
          await Future<void>.delayed(const Duration(minutes: 1));
          check(await op()).isNull();
          check(server.asksToQueue).deepEquals([true]);
        },
      );
    }
  }

  for (final MapEntry(key: what, value: (kind, payload, from, sent))
      in changes.entries) {
    _queued(
      '$what waits while the proxy asks, and goes once it lets the app '
      'through, whoever has the Chats tab',
      kind: kind,
      payload: payload,
      libreChat: true,
      open: what.contains('open chat'),
      given: (server) => server
        ..asksFrom = from
        ..asksWith = switch (what) {
          'a deleted chat' => 403,
          _ when what.contains('redirect') => 302,
          'a message met by a page' => 200,
          _ => 401,
        },
      (server, op, drain, signInAtProxy) async {
        final waiting = (await op())!;
        check(waiting.status).equals('pending');
        check(waiting.attempts).equals(0);
        check(waiting.lastError).equals('offline');

        server.requests.clear();
        for (var i = 0; i < 8; i++) {
          await Future<void>.delayed(const Duration(minutes: 1));
          await drain();
        }
        check(server.requests).isEmpty();
        check((await op())!.attempts).equals(0);

        await signInAtProxy();
        await Future<void>.delayed(const Duration(minutes: 1));
        check(await op()).isNull();
        check(server.arrived.where((it) => it == sent)).length.equals(1);
      },
    );
  }

  for (final MapEntry(key: what, value: (kind, payload, from, _))
      in changes.entries.where((it) => !it.key.contains('met by'))) {
    _queued(
      '$what that meets a server in trouble does not ask about the session',
      kind: kind,
      payload: payload,
      open: what.contains('open chat'),
      proxyCookie: false,
      given: (server) => server
        ..asksFrom = from
        ..asksWith = 500,
      (server, op, drain, _) async {
        check((await op())!.attempts).isGreaterThan(0);
        check(server.requests).not((it) => it.contains(_whoIsSignedIn));
      },
    );
  }

  // Open WebUI's own refusal of the session, at every address.
  for (final cookie in [false, true]) {
    for (final MapEntry(key: what, value: (kind, payload, from, sent))
        in changes.entries.where((it) => !it.key.contains('met by'))) {
      _queued(
        '$what refused because the session is over waits, and goes once with '
        'the next one${cookie ? ', behind a proxy too' : ''}',
        kind: kind,
        payload: payload,
        open: what.contains('open chat'),
        proxyCookie: cookie,
        given: (server) => server
          ..asksFrom = from
          ..asksSaying = '{"detail":"401 Unauthorized"}',
        (server, op, drain, signInAgain) async {
          check((await op())!.status).equals('pending');

          await signInAgain();
          await drain();
          await Future<void>.delayed(const Duration(minutes: 1));
          check(await op()).isNull();
          check(server.arrived.where((it) => it == sent)).length.equals(1);
        },
      );
    }
  }

  _queued(
    'a message whose refusal its answer already shows is not sent again as the '
    'proxy asks after that',
    payload: _message(),
    given: (server) => server
      ..refused = _completions
      ..asksFrom = _whoIsSignedIn
      ..before = 1,
    (server, op, drain, _) async {
      check((await op())!.status).equals('failed');
    },
  );

  for (final (what, letThrough) in [
    ('', null),
    (', also when it lets the chat be read', 'GET /api/v1/chats/$_chatId'),
  ]) {
    _queued(
      'a pin the proxy refuses is not told as refused by the server, and goes '
      'once let through$what',
      kind: OutboxKind.updateChat,
      queue: _pin,
      given: (server) => server
        ..asksFrom = '/api/v1/chats/$_chatId/pin'
        ..letThrough = letThrough,
      (server, op, drain, signInAtProxy) async {
        final waiting = (await op())!;
        check(waiting.lastError).equals('offline');
        check(waiting.attempts).equals(0);
        check(server.told).isEmpty();

        await signInAtProxy();
        await Future<void>.delayed(const Duration(minutes: 1));
        check(await op()).isNull();
        check(server.pinned).isTrue();
        check(server.told).isEmpty();
      },
    );
  }

  for (final (what, queue, from, sent)
      in <(String, Future<void> Function(AppDatabase), String, String)>[
        (
          'a deleted note',
          (db) async {
            await _storeNote(db);
            await db.notesDao.tombstoneWithOutbox(
              'n1',
              askedBy: FakeOpenWebUiServer.userId,
            );
          },
          '/api/v1/notes/n1/delete',
          'DELETE /api/v1/notes/n1/delete',
        ),
        (
          'a change of a shared note',
          (db) async {
            await _storeNote(db, shared: true);
            await db.notesDao.updateNoteWithOutbox(
              'n1',
              title: const Value('Rushes'),
              localUpdatedAtNs: 2,
              enqueue: true,
            );
          },
          '/api/v1/notes/n1',
          'POST /api/v1/notes/n1/update',
        ),
        (
          'a renamed folder',
          (db) async {
            await _storeFolder(db);
            await db.foldersDao.upsertFolderWithOutbox(
              id: 'f1',
              name: 'Fen',
              createIfAbsent: false,
            );
          },
          '/api/v1/folders/f1/update',
          'POST /api/v1/folders/f1/update',
        ),
        (
          'a deleted folder',
          (db) async {
            await _storeFolder(db);
            await db.foldersDao.tombstoneFolderWithOutbox('f1');
          },
          '/api/v1/folders/f1',
          'DELETE /api/v1/folders/f1',
        ),
      ]) {
    _queued(
      '$what waits as the proxy refuses it, changes nothing here and is told '
      'to nobody',
      queue: queue,
      given: (server) => server
        ..asksFrom = from
        ..asksWith = 403,
      (server, op, drain, signInAtProxy) async {
        final waiting = (await op())!;
        check(waiting.lastError).equals('offline');
        check(waiting.attempts).equals(0);
        if (server.note case final note?) {
          check(note.deleted).equals(what == 'a deleted note');
          check(noteRowWriteAccess(note, accountId: FakeOpenWebUiServer.userId))
              .equals(NoteWriteAccess.allowed);
        }

        await signInAtProxy();
        await Future<void>.delayed(const Duration(minutes: 1));
        check(await op()).isNull();
        check(server.arrived).contains(sent);
        check(server.told).isEmpty();
      },
    );
  }

  _queued(
    'a chat that must be read before its change goes waits as the proxy '
    'refuses the read',
    kind: OutboxKind.updateChat,
    libreChat: true,
    queue: _pin,
    given: (server) => server
      ..asksFrom = '/api/v1/chats/$_chatId'
      ..asksWith = 403,
    (server, op, drain, signInAtProxy) async {
      check((await op())!.lastError).equals('offline');
      check((await op())!.attempts).equals(0);

      await signInAtProxy();
      await Future<void>.delayed(const Duration(minutes: 1));
      check(await op()).isNull();
      check(server.pinned).isTrue();
    },
  );

  _queued(
    'a message whose settings are not read is a failed try when nothing says '
    'that a proxy asks',
    payload: _message(),
    given: (server) => server
      ..refused = '/api/v1/users/user/settings'
      ..silent = true,
    (server, op, drain, _) async {
      check((await op())!.attempts).isGreaterThan(0);
    },
  );

  for (final (open, path) in [
    (false, _completions),
    (true, _completions),
    (false, '/api/v1/chats/$_chatId'),
  ]) {
    _queued(
      'a refused message waits while nothing tells whose refusal it is, and is '
      'tried again by itself: $path${open ? ', in the open chat' : ''}',
      payload: _message(),
      libreChat: true,
      open: open,
      given: (server) => server
        ..refused = path
        ..silent = true,
      (server, op, drain, _) async {
        for (var i = 0; i < 8; i++) {
          await drain();
        }
        check((await op())!.status).equals('pending');
        check((await op())!.attempts).equals(0);

        server
          ..refused = null
          ..silent = false;
        await Future<void>.delayed(const Duration(minutes: 1));
        check(await op()).isNull();
        check(server.arrived.where((it) => it == 'POST $_completions')).length
            .equals(1);
      },
    );
  }

  _queued(
    'a message that waits for an answer to whose refusal it is goes by itself '
    'also when the client is replaced meanwhile',
    payload: _message(),
    given: (server) => server
      ..refused = _completions
      ..silent = true,
    (server, op, drain, anotherClient) async {
      check((await op())!.lastError).equals('offline');
      server
        ..refused = null
        ..silent = false;
      await anotherClient();
      check(await op()).isNotNull();
      await Future<void>.delayed(const Duration(minutes: 1));
      check(await op()).isNull();
      check(server.arrived.where((it) => it == 'POST $_completions')).length
          .equals(1);
    },
  );

  for (final kind in [OutboxKind.updateChat, OutboxKind.requestCompletion]) {
    _queued(
      'a proxy that says not found to the read before ${kind.name} is not '
      'taken for the server without the chat',
      kind: kind,
      payload: kind == OutboxKind.requestCompletion ? _message() : null,
      libreChat: true,
      queue: kind == OutboxKind.updateChat ? _pin : null,
      given: (server) => server
        ..asksFrom = '/api/v1/chats/$_chatId'
        ..asksSaying = '{"message":"Page not found"}',
      (server, op, drain, signInAtProxy) async {
        check(server.told).isEmpty();
        check((await op())!.lastError).equals('offline');

        await signInAtProxy();
        await Future<void>.delayed(const Duration(minutes: 1));
        check(await op()).isNull();
        check(server.told).isEmpty();
      },
    );
  }

  late AppDatabase stored;
  for (final proxyAsks in [false, true]) {
    _queued(
      'a Stop while the last try asks whose refusal it was ends the message, '
      'and leaves nothing to retry${proxyAsks ? ', also when a proxy asks' : ''}',
      queue: (db) async {
        stored = db;
        await db.outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: _chatId,
          payload: _message(),
        );
        await db
            .update(db.outboxOps)
            .write(const OutboxOpsCompanion(attempts: Value(4)));
      },
      given: (server) {
        const settings = '/api/v1/users/user/settings';
        proxyAsks ? server.asksFrom = settings : server.refused = settings;
        server.onWho = () => stored.chatsDao.cancelPendingCompletion(_chatId);
      },
      (server, op, drain, _) async {
        check(await op()).isNull();
      },
    );
  }

  _queued(
    'a refusal told as the server\'s is not asked about again, whatever comes '
    'of that',
    queue: (db) => db.chatsDao.patchChatParamsWithOutbox(
      _chatId,
      set: const {'seed': 3},
      updatedAt: 2,
    ),
    given: (server) => server
      ..refused = 'POST /api/v1/chats/$_chatId'
      ..refusal = '{"detail":"Not yours"}'
      ..onWho = () async => server.silent = true,
    (server, op, drain, _) async {
      check(server.told).length.equals(1);
      check((await op())!.status).equals('failed');
    },
  );

  _queued(
    'a chat found gone, whose second read then fails, is told so by itself',
    queue: (db) async {
      await db.foldersDao.upsertFolderWithOutbox(
        id: 'local:reeds',
        name: 'Reeds',
        createIfAbsent: true,
      );
      await db.chatsDao.updateEnvelopeWithOutbox(
        _chatId,
        folderId: const Value('local:reeds'),
        enqueue: true,
      );
    },
    given: (server) {
      const gone = (401, '{"detail":"Chat not found"}');
      final there = (200, jsonEncode(_chat));
      server.chatReads.addAll([there, gone, (500, '{}'), gone, gone]);
    },
    (server, op, drain, _) async {
      await Future<void>.delayed(const Duration(minutes: 1));
      check(server.told).deepEquals(['${ChatRefusal.gone} Herons']);
      // Not before the read that failed.
      check(server.chatReads).isEmpty();
    },
  );

  test('changes set aside are looked at again only once something can go', () {
    onFakeTime(() async {
      final db = AppDatabase(NativeDatabase.memory());
      final recovery = _Recovery();
      var goes = false;
      final drainer = OutboxDrainer(
        db: db,
        clock: const SystemSyncClock(),
        backoff: Backoff(jitter: () => 0),
        isOnline: () => goes,
        completion: _NoCompletion(),
        adapters: [recovery],
      );
      try {
        await drainer.drain();
        await Future<void>.delayed(const Duration(minutes: 1));
        await drainer.drain();
        check(recovery.looks).equals(0);
        goes = true;
        await drainer.drain();
        check(recovery.looks).equals(1);
      } finally {
        await db.close();
      }
    });
  });

  // Nobody can sign in there: a message or a change waits for Retry.
  for (final MapEntry(key: what, value: (kind, payload, path, _))
      in changes.entries.where(
        (it) => !it.key.contains('settings') && !it.key.contains('met by'),
      )) {
    for (final (why, body, shown, cookie) in [
      ('a firewall refuses that one request', '{}', true, true),
      ('the server refuses it', '{"detail":"Not yours"}', true, true),
      ('nothing of a proxy is kept', '{}', true, false),
      ('the host has no place to say it', '{}', false, true),
    ]) {
      // A chat's delete shows nowhere, so there is no Retry: it is asked again
      // by itself while nothing says that the chat stays.
      final deletes = kind == OutboxKind.deleteChat;
      _queued(
        '$what ${deletes ? 'goes on waiting' : 'is set aside'} where $why',
        kind: kind,
        payload: payload,
        open: what.contains('open chat'),
        shownInPlace: shown,
        proxyCookie: cookie,
        // The proxy asks where the app cannot help; else one request is refused.
        given: (server) => shown && cookie
            ? (server
                ..refused = path
                ..refusal = body)
            : (server
                ..asksFrom = path
                ..asksWith = 403),
        (server, op, drain, _) async {
          final status = (await op())!.status;
          deletes
              ? check(status).not((it) => it.equals('failed'))
              : check(status).equals('failed');
        },
      );
    }
  }
}
