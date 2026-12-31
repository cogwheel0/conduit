import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart' show ChatRefusal;
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// What a LibreChat server says no to for good is told, and the chat is as its
/// server has it again.
void main() {
  const server = LibreChatServer(baseUrl: 'https://chat.example.com');
  late FakeLibreChatServer fake;
  late AppDatabase db;
  late LibreChatApiService api;
  late LibreChatSyncEngine engine;
  late List<(ChatRefusal, String)> told;
  late List<String> purged;
  late _Clock clock;

  LibreChatSyncEngine started() {
    final engine = LibreChatSyncEngine(
      db: db,
      api: api,
      clock: clock,
      backoff: Backoff(jitter: () => 0),
      onPurged: purged.add,
      onRefused: (refusal, id, title) => told.add((refusal, title)),
    );
    // Before the database: a change that waits has set a timer.
    addTearDown(engine.close);
    return engine;
  }

  setUp(() async {
    final now = DateTime.now().toUtc();
    clock = _Clock(now.millisecondsSinceEpoch ~/ 1000);
    fake = FakeLibreChatServer(clock: () => now)..addUser();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final auth = LibreChatAuthService(server, adapter: fake);
    addTearDown(auth.close);
    final signedIn =
        await auth.signIn(email: 'dev@example.com', password: 'devpassword')
            as LibreChatSignedIn;
    final client = LibreChatHttpClient(
      server: server,
      adapter: fake,
      session: LibreChatSessionHandle(
        session: signedIn.session,
        store: InMemoryLibreChatSessionStore(),
        renew: auth.renew,
      ),
    );
    addTearDown(client.close);
    api = LibreChatApiService(client);
    told = [];
    purged = [];
    engine = started();
    fake.addConversation('c1', title: 'Beds', updatedAt: now);
    await engine.pull();
  });

  Future<ChatRow?> chat() => db.chatsDao.getChat('c1');
  Future<List<OutboxOp>> queued() => db.select(db.outboxOps).get();
  Iterable<FakeLibreChatRequest> asked(String path) =>
      fake.requests.where((request) => request.path.endsWith(path));

  /// The server answers [path] with [status], after [first] has run.
  void refuses(String path, int status, {Future<void> Function()? first}) =>
      fake.on(path == '/api/convos' ? 'DELETE' : 'POST', path, (_, _) async {
        await first?.call();
        return FakeLibreChatResponse.json({'error': 'No'}, statusCode: status);
      });

  Future<void> change({String? title, bool? pinned, bool? archived}) =>
      db.chatsDao.updateEnvelopeWithOutbox(
        'c1',
        title: title == null ? const Value.absent() : Value(title),
        pinned: pinned == null ? const Value.absent() : Value(pinned),
        archived: archived == null ? const Value.absent() : Value(archived),
        enqueue: true,
      );

  /// The chat is [title], [pinned] and [archived] here, and nothing is owed.
  Future<void> isBack({
    String title = 'Beds',
    bool pinned = false,
    bool archived = false,
  }) async {
    final row = (await chat())!;
    check((row.title, row.pinned, row.archived, row.deleted, row.dirty))
        .equals((title, pinned, archived, false, false));
    check(await queued()).isEmpty();
  }

  for (final (what, path, status, act) in [
    ('name', '/api/convos/update', 400, () => change(title: 'Beans')),
    ('pin', '/api/convos/pin', 404, () => change(pinned: true)),
    ('archive', '/api/convos/archive', 403, () => change(archived: true)),
  ]) {
    test('a $what refused with $status goes back, and is told once', () async {
      refuses(path, status);
      await act();
      await engine.drain();

      check(told).deepEquals([
        (ChatRefusal.changed, what == 'name' ? 'Beans' : 'Beds'),
      ]);
      await isBack();
      await engine.drain();
      check(asked(path)).length.equals(1);
    });
  }

  for (final (what, path, act, there) in [
    (
      'name',
      '/api/convos/update',
      () => change(title: 'Beans'),
      {'title': 'Beans'},
    ),
    ('pin', '/api/convos/pin', () => change(pinned: true), {'pinned': true}),
    (
      'archive',
      '/api/convos/archive',
      () => change(archived: true),
      {'isArchived': true},
    ),
  ]) {
    test('the $what refused that the server has from elsewhere is no '
        'refusal', () async {
      fake.conversations['c1']!.addAll(there);
      refuses(path, 403);
      await act();
      await engine.drain();

      check(told).isEmpty();
      await isBack(
        title: what == 'name' ? 'Beans' : 'Beds',
        pinned: what == 'pin',
        archived: what == 'archive',
      );
      await engine.drain();
      check(asked(path)).length.equals(1);
    });
  }

  test('a delete that finds no address behind a proxy waits', () async {
    fake.on(
      'DELETE',
      '/api/convos',
      (_, _) => FakeLibreChatResponse.text('page not found', statusCode: 404),
    );
    await db.chatsDao.tombstoneWithOutbox('c1');
    await engine.drain();

    check(told).isEmpty();
    check(purged).isEmpty();
    check((await chat())!.deleted).isTrue();
    check((await queued()).single.status).equals(OutboxStatus.pending);
  });

  test('a chat that is gone from the server goes here, too', () async {
    await change(pinned: true);
    fake.conversations.remove('c1');
    fake.messages.remove('c1');
    refuses('/api/convos/pin', 404);
    await engine.drain();

    check(told).deepEquals([(ChatRefusal.gone, 'Beds')]);
    check(await chat()).isNull();
    check(await queued()).isEmpty();
    check(purged).deepEquals(['c1']);
  });

  test('a refused delete brings the chat back as its server has it', () async {
    refuses('/api/convos', 400);
    await change(title: 'Beans');
    await db.chatsDao.tombstoneWithOutbox('c1');
    await engine.drain();

    check(told).length.equals(1);
    check(told.single.$1).equals(ChatRefusal.deleted);
    await isBack();
  });

  test('only what was refused goes back', () async {
    refuses('/api/convos/update', 400);
    await change(title: 'Beans', pinned: true);
    await engine.drain();

    check(told).length.equals(1);
    await isBack(pinned: true);
    check(fake.conversations['c1']!['pinned']).equals(true);
  });

  test('what was changed since stays, and goes to the server', () async {
    var first = true;
    fake.on('POST', '/api/convos/update', (request, _) async {
      final title = ((request.data as Map)['arg'] as Map)['title'];
      if (first) {
        first = false;
        // Renamed again, and pinned, while the server says no.
        await change(title: 'Peas', pinned: true);
        return FakeLibreChatResponse.json({'error': 'No'}, statusCode: 400);
      }
      fake.conversations['c1']!['title'] = title;
      return FakeLibreChatResponse.json(
        fake.conversations['c1']!,
        statusCode: 201,
      );
    });
    await change(title: 'Beans');
    await engine.drain();

    check(told).length.equals(1);
    await isBack(title: 'Peas', pinned: true);
    check(fake.conversations['c1']!['title']).equals('Peas');
    check(fake.conversations['c1']!['pinned']).equals(true);
  });

  test('the same name given again meanwhile is not sent a second time', () async {
    var first = true;
    refuses(
      '/api/convos/update',
      400,
      first: () async {
        if (!first) return;
        first = false;
        await change(title: 'Peas');
        await change(title: 'Beans');
      },
    );
    await change(title: 'Beans');
    await engine.drain();

    check(told).deepEquals([(ChatRefusal.changed, 'Beans')]);
    await isBack();
    check(asked('/api/convos/update')).length.equals(1);
  });

  test('a copy read before the server lost the chat does not bring it back',
      () async {
    final copy = (await api.conversation('c1'))!;
    final messages = await api.messages('c1');
    await change(pinned: true);
    fake.conversations.remove('c1');
    refuses('/api/convos/pin', 404);
    await engine.drain();
    check(await chat()).isNull();

    await engine.storeFetched(copy, messages);
    check(await chat()).isNull();
  });

  test('a chat the lists leave out goes on LibreChat\'s word alone', () async {
    fake.conversations.remove('c1');
    var proxy = true;
    fake.on(
      'GET',
      '/api/convos/c1',
      (_, _) => proxy
          ? FakeLibreChatResponse.text('page not found', statusCode: 404)
          : FakeLibreChatResponse(404),
    );
    await engine.pull(forceReconcile: true);
    check(await chat()).isNotNull();

    proxy = false;
    await engine.pull(forceReconcile: true);
    check(await chat()).isNull();
  });

  test('a chat is not gone because a proxy knows no address now', () async {
    for (final (method, path) in [
      ('POST', '/api/convos/pin'),
      ('GET', '/api/convos/c1'),
    ]) {
      fake.on(
        method,
        path,
        (_, _) => FakeLibreChatResponse.text('page not found', statusCode: 404),
      );
    }
    await change(pinned: true);
    await engine.drain();

    check(told).isEmpty();
    check((await chat())!.pinned).isTrue();
    check((await queued()).single.status).equals(OutboxStatus.pending);
  });

  for (final kept in [false, true]) {
    test('of a chat that is deleted here since nothing is said, nor is more of it '
        'sent${kept ? ', and it is back when that is refused' : ''}', () async {
      if (kept) refuses('/api/convos', 400);
      refuses(
        '/api/convos/update',
        400,
        first: () => db.chatsDao.tombstoneWithOutbox('c1'),
      );
      await change(title: 'Beans', pinned: true, archived: true);
      await engine.drain();

      check(asked('/api/convos/pin')).isEmpty();
      check(asked('/api/convos/archive')).isEmpty();
      if (kept) {
        check(told.single.$1).equals(ChatRefusal.deleted);
        await isBack();
      } else {
        check(told).isEmpty();
        check(await chat()).isNull();
        check(fake.conversations).isEmpty();
      }
    });
  }

  test('of a chat that is gone by the next of its changes only that is '
      'said', () async {
    refuses('/api/convos/update', 400);
    refuses(
      '/api/convos/pin',
      404,
      first: () async => fake.conversations.remove('c1'),
    );
    await change(title: 'Beans', pinned: true);
    await engine.drain();

    check(told).deepEquals([(ChatRefusal.gone, 'Beds')]);
    check(await chat()).isNull();
  });

  test('a copy read before a refused delete goes over nothing of the chat that '
      'is back', () async {
    final adapter = LibreChatChatAdapter(engine);
    final before = (await adapter.fetchRaw('c1'))!;
    fake.conversations['c1']!['title'] = 'Beds and paths';
    refuses('/api/convos', 400);
    await db.chatsDao.tombstoneWithOutbox('c1');
    await engine.drain();
    await isBack(title: 'Beds and paths');

    await adapter.mergeServer(before);
    check((await chat())!.title).equals('Beds and paths');
  });

  for (final status in [401, 429, 500, 503]) {
    test('a pin met by $status waits', () async {
      refuses('/api/convos/pin', status);
      await change(pinned: true);
      await engine.drain();

      check(told).isEmpty();
      check((await chat())!.pinned).isTrue();
      check((await queued()).single.status).equals(OutboxStatus.pending);
    });
  }

  // A proxy's or a ban's no, which the read gets as well.
  for (final (name, answer) in [
    ('is refused', FakeLibreChatResponse.json({'error': 'No'}, statusCode: 403)),
    ('fails', FakeLibreChatResponse.json({'error': 'Down'}, statusCode: 502)),
    ('is a page of a proxy', FakeLibreChatResponse(200, body: '<html></html>')),
    (
      'finds no address behind a proxy',
      FakeLibreChatResponse.text('page not found', statusCode: 404),
    ),
  ]) {
    test('while the read of the chat $name, nothing is told or undone',
        () async {
      refuses('/api/convos/pin', 403);
      fake.on('GET', '/api/convos/c1', (_, _) => answer);
      await change(pinned: true);
      await engine.drain();

      check(told).isEmpty();
      check((await chat())!.pinned).isTrue();
      check((await queued()).single.status).equals(OutboxStatus.pending);
    });
  }

  // Set aside by a version that told nobody.
  for (final (name, act, refused) in [
    ('a pin', () => change(pinned: true), true),
    ('a pin the server takes by now', () => change(pinned: true), false),
    ('a delete', () => db.chatsDao.tombstoneWithOutbox('c1'), true),
  ]) {
    test('$name an earlier version set aside is settled after the update',
        () async {
      if (refused) {
        refuses('/api/convos/pin', 404);
        refuses('/api/convos', 400);
      }
      await act();
      await db.outboxDao.markParked(
        (await queued()).single.seq,
        error: 'LibreChatApiException(404): No',
      );
      engine = started();
      await engine.drain();

      check(told).length.equals(refused ? 1 : 0);
      await isBack(pinned: !refused);
    });
  }
}

final class _Clock implements SyncClock {
  _Clock(this.now);

  int now;

  @override
  int nowEpochSeconds() => now;
}
