import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

class _TestClock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

class _Busy implements OutboxDeferralException {}

class _Later implements TimedOutboxDeferral {
  @override
  Duration get retryAfter => const Duration(seconds: 20);
}

/// Runs each chat as [chats] has it.
class _ByChat implements RequestCompletionRunner {
  _ByChat(this.chats);

  final Map<String, RequestCompletionRunner> chats;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) => chats[chatId]!.run(chatId: chatId, payload: payload);
}

/// Fails its first [times] tries with [error].
class _Runner implements RequestCompletionRunner {
  _Runner(this.times, [this.error]);

  final int times;
  final Object? error;
  final List<DateTime> ran = [];

  /// The seconds from the first try to each.
  List<int> get at => [for (final t in ran) t.difference(ran.first).inSeconds];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    ran.add(clock.now());
    if (ran.length <= times) throw error ?? StateError('502');
  }
}

/// Notes each chat it runs.
class _Chats implements RequestCompletionRunner {
  final List<String> ran = [];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async => ran.add(chatId);
}

/// Its first try lasts until [first].
class _Held extends _Runner {
  _Held(super.times, super.error);

  final first = Completer<void>();

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    ran.add(clock.now());
    if (ran.length == 1) await first.future;
    if (ran.length <= times) throw error!;
  }
}

/// Always put off, each try after 1.5 seconds.
class _Lasting extends _Runner {
  _Lasting() : super(99);

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    ran.add(clock.now());
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    throw _Busy();
  }
}

/// Writes a reply in 'chat-slow' until [over], beside the tries [others] has.
class _Slow implements RequestCompletionRunner {
  _Slow(this.others);

  final _Runner others;
  final over = Completer<void>();

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) => chatId == 'chat-slow'
      ? over.future
      : others.run(chatId: chatId, payload: payload);
}

/// Fails every save of a chat, and counts them.
class _DownClient extends FakeSyncApiClient {
  _DownClient() : super(FakeOpenWebUiServer());

  final List<DateTime> tried = [];

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    tried.add(clock.now());
    throw StateError('502');
  }
}

/// Makes each chat once its entry in [held] is over, if it has one, by title.
class _SlowSaves extends FakeSyncApiClient {
  _SlowSaves(this.held) : super(FakeOpenWebUiServer());

  final Map<String, Completer<void>> held;
  final List<String> asked = [];

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    final title = chatBlob['title'] as String;
    asked.add(title);
    await held[title]?.future;
    return super.createChat(chatBlob, folderId: folderId);
  }
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool value) => state = value;
}

class _App {
  _App(this.db, RequestCompletionRunner runner, {SyncApiClient? client}) {
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        isAuthenticatedProvider2.overrideWith((ref) => ref.watch(_signedIn)),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(
          const User(
            id: FakeOpenWebUiServer.userId,
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
        socketServiceProvider.overrideWithValue(null),
        syncApiClientProvider.overrideWith(
          (ref) => client ?? FakeSyncApiClient(FakeOpenWebUiServer()),
        ),
        syncClockProvider.overrideWithValue(_TestClock()),
        // The longest each wait can be.
        backoffProvider.overrideWithValue(const Backoff(jitter: _longest)),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        appLifecycleProvider.overrideWithValue(lifecycle),
        outboxDrainGateProvider.overrideWithValue(() async => drains++),
        requestCompletionRunnerProvider.overrideWithValue(runner),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    container.listen(syncEngineProvider, (_, _) {});
  }

  static double _longest() => 0.9999;
  static final _signedIn = NotifierProvider<_Online, bool>(_Online.new);

  final AppDatabase db;
  final FakeAppLifecycle lifecycle = FakeAppLifecycle();
  late final ProviderContainer container;

  /// How often the outbox was drained.
  int drains = 0;

  SyncEngine get engine => container.read(syncEngineProvider.notifier);
  void online(bool value) => container.read(_online.notifier).set(value);
  void signedIn(bool value) => container.read(_signedIn.notifier).set(value);
}

Future<void> _seconds(int n) => Future<void>.delayed(Duration(seconds: n));

// An op that failed is due again after its backoff, and nothing else drains
// the outbox then.
void main() {
  void wakeTest(
    String name,
    Future<void> Function(
      AppDatabase db,
      _App Function(RequestCompletionRunner runner, {SyncApiClient? client})
      open,
    )
    body,
  ) => test(
    name,
    () => onFakeTime(() async {
      final db = AppDatabase(NativeDatabase.memory());
      final apps = <_App>[];
      try {
        await body(db, (runner, {client}) {
          final app = _App(db, runner, client: client);
          apps.add(app);
          return app;
        });
      } finally {
        for (final app in apps) {
          app.container.dispose();
        }
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    }),
  );

  Future<int> send(AppDatabase db, [String chatId = 'chat-heron']) =>
      db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: chatId,
        payload: const RequestCompletionPayload(
          assistantMessageId: 'a1',
          model: 'model-0',
        ).toJson(),
      );

  /// A chat made here, called [title], to be saved.
  Future<void> make(AppDatabase db, String title) {
    final rows = ChatBlobMapper.blobToRows(
      chatId: 'local:$title',
      title: title,
      createdAt: 1,
      updatedAt: 1,
      blob: {
        'title': title,
        'history': const {'messages': <String, dynamic>{}, 'currentId': null},
      },
    );
    return db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: 'hash',
    );
  }

  wakeTest('a message goes at once beside another chat\'s slow save, and one '
      'in that chat after it', (db, open) async {
    final slow = Completer<void>();
    final client = _SlowSaves({'heron': slow});
    await make(db, 'heron');
    final runner = _Chats();
    final app = open(runner, client: client);
    final drained = app.engine.drainOutbox();
    await _seconds(1);

    await send(db, 'local:heron');
    await app.engine.drainOutbox();
    await send(db, 'chat-egret');
    await app.engine.drainOutbox();
    await _seconds(1);
    check(runner.ran).deepEquals(['chat-egret']);

    slow.complete();
    await drained;
    check(runner.ran).length.equals(2);
    check(runner.ran.last).not((it) => it.startsWith('local:'));
    check(client.asked).deepEquals(['heron']);
  });

  wakeTest('no more than two go at once, and the next as one ends', (
    db,
    open,
  ) async {
    final heron = Completer<void>(), egret = Completer<void>();
    final client = _SlowSaves({'heron': heron, 'egret': egret});
    await make(db, 'heron');
    final runner = _Chats();
    final app = open(runner, client: client);
    final drained = app.engine.drainOutbox();
    await _seconds(1);
    await make(db, 'egret');
    await app.engine.drainOutbox();
    await _seconds(1);
    check(client.asked).deepEquals(['heron', 'egret']);
    for (final chat in ['chat-crane', 'chat-stork']) {
      await send(db, chat);
      await app.engine.drainOutbox();
    }
    await _seconds(1);
    check(runner.ran).isEmpty();

    egret.complete();
    await _seconds(1);
    check(runner.ran).deepEquals(['chat-crane', 'chat-stork']);
    heron.complete();
    await drained;
  });

  wakeTest('a request that failed is tried again as each wait ends, and then '
      'given up on', (db, open) async {
    final seq = await send(db);
    final runner = _Runner(9);
    await open(runner).engine.drainOutbox();
    await _seconds(600);
    check(runner.at).deepEquals([0, 15, 45, 105, 225]);
    check((await db.outboxDao.opBySeq(seq))!.status)
        .equals(OutboxStatus.failed);
  });

  wakeTest('a chat\'s save that failed is tried again too', (db, open) async {
    await make(db, 'heron');
    final client = _DownClient();
    await open(_Runner(0), client: client).engine.drainOutbox();
    await _seconds(40);
    check(client.tried.length).equals(5);
  });

  for (final (name, tries) in [('over', 1), ('still under way', 9)]) {
    wakeTest('one put off for another reply, asked for before it is due, goes '
        'once as it is: that reply $name', (db, open) async {
      await send(db);
      final runner = _Runner(tries, _Busy());
      final app = open(runner);
      await app.engine.drainOutbox();
      await app.engine.drainOutbox();
      check(runner.at).deepEquals([0]);
      await _seconds(30);
      check(runner.at).deepEquals([0, 1]);
    });
  }

  for (final (name, tries) in [('over', 1), ('still under way', 9)]) {
    wakeTest('one put off for another reply goes once as it is due, beside a '
        'long reply in another chat: that reply $name', (db, open) async {
      await send(db, 'chat-slow');
      await send(db);
      final runner = _Runner(tries, _Busy());
      final slow = _Slow(runner);
      final app = open(slow);
      final drained = app.engine.drainOutbox();
      await _seconds(0);
      await app.engine.drainOutbox();
      check(runner.at).deepEquals([0]);
      await _seconds(30);
      check(runner.at).deepEquals([0, 1]);
      slow.over.complete();
      await drained;
    });

    wakeTest('one asked for while the try that puts it off is under way goes '
        'once as it is due: the other reply $name', (db, open) async {
      await send(db);
      final runner = _Held(tries, _Busy());
      final app = open(runner);
      final drained = app.engine.drainOutbox();
      await _seconds(0);
      check(runner.at).deepEquals([0]);
      await app.engine.drainOutbox();
      runner.first.complete();
      await drained;
      await _seconds(30);
      check(runner.at).deepEquals([0, 1]);
    });
  }

  wakeTest('two put off, each due while the other is tried, do not wake each '
      'other for ever', (db, open) async {
    await send(db);
    await send(db, 'chat-egret');
    final first = _Lasting(), second = _Lasting();
    final app = open(_ByChat({'chat-heron': first, 'chat-egret': second}));
    final drained = app.engine.drainOutbox();
    await _seconds(0);
    await app.engine.drainOutbox();
    await drained;
    await _seconds(60);
    check(first.ran.length).isLessOrEqual(3);
    check(second.ran.length).isLessOrEqual(3);
    check(first.ran.length + second.ran.length).isGreaterThan(2);
  });

  wakeTest('one that failed before a restart is tried as it comes due', (
    db,
    open,
  ) async {
    await send(db);
    final first = open(_Runner(9));
    await first.engine.drainOutbox();
    await _seconds(7);
    first.container.dispose();
    final runner = _Runner(0);
    await open(runner).engine.drainOutbox();
    check(runner.ran).isEmpty();
    await _seconds(10);
    check(runner.ran.length).equals(1);
  });

  for (final (name, leave, back)
      in <(String, void Function(_App), void Function(_App))>[
        ('offline', (app) => app.online(false), (app) => app.online(true)),
        (
          'in the background',
          (app) => app.lifecycle.emit(AppLifecyclePhase.paused),
          (app) => app.lifecycle.emit(AppLifecyclePhase.resumed),
        ),
        (
          'signed out',
          (app) => app.signedIn(false),
          (app) => app.signedIn(true),
        ),
      ]) {
    wakeTest('nothing is tried again while $name', (db, open) async {
      final seq = await send(db);
      final runner = _Runner(1);
      final app = open(runner);
      await app.engine.drainOutbox();
      leave(app);
      await _seconds(600);
      check(runner.ran.length).equals(1);
      final op = (await db.outboxDao.opBySeq(seq))!;
      check(op.status).equals(OutboxStatus.pending);
      check(op.lastError).isNotNull().contains('502');
      // No sync of another account's is what brings this one back: only a
      // sign-in drains it for its own reasons.
      back(app);
      if (name == 'signed out') await app.engine.drainOutbox();
      await _seconds(1);
      check(runner.ran.length).equals(2);
    });
  }

  wakeTest('one that failed is tried as it comes due while a long reply runs '
      'in another chat', (db, open) async {
    await send(db, 'chat-slow');
    await send(db);
    final runner = _Runner(1);
    final slow = _Slow(runner);
    final drained = open(slow).engine.drainOutbox();
    await _seconds(20);
    check(runner.at).deepEquals([0, 15]);
    slow.over.complete();
    await drained;
  });

  wakeTest('each that failed is tried as it comes due while a long reply runs, '
      'the second after the first went through', (db, open) async {
    await send(db, 'chat-slow');
    await send(db);
    // One try behind it, and so due 30 seconds after this one.
    await db.outboxDao.markFailedRetryable(
      await send(db, 'chat-egret'),
      error: '502',
      nextAttemptAt: _TestClock().nowEpochSeconds(),
    );
    final first = _Runner(1), second = _Runner(1);
    final slow = _Slow(first);
    final app = open(
      _ByChat({'chat-slow': slow, 'chat-heron': first, 'chat-egret': second}),
    );
    final drained = app.engine.drainOutbox();
    await _seconds(40);
    check(first.at).deepEquals([0, 15]);
    check(second.at).deepEquals([0, 30]);
    slow.over.complete();
    await drained;
  });

  for (final (name, away) in [
    ('after a restart', false),
    ('though the app was away in between', true),
  ]) {
    wakeTest('one that failed is tried as it comes due beside a long reply, '
        '$name', (db, open) async {
      final seq = await send(db);
      await db.outboxDao.markFailedRetryable(
        seq,
        error: '502',
        nextAttemptAt: _TestClock().nowEpochSeconds() + 15,
      );
      await send(db, 'chat-slow');
      final runner = _Runner(0);
      final slow = _Slow(runner);
      final app = open(slow);
      final drained = app.engine.drainOutbox();
      await _seconds(5);
      if (away) {
        app.lifecycle.emit(AppLifecyclePhase.paused);
        // Another drain while away, and so waiting for the app to be back.
        await app.engine.drainOutbox();
        app.lifecycle.emit(AppLifecyclePhase.resumed);
      }
      check(runner.ran).isEmpty();
      await _seconds(12);
      check(runner.ran.length).equals(1);
      slow.over.complete();
      await drained;
    });
  }

  for (final offline in [false, true]) {
    wakeTest('the engine built anew for the same session still tries again'
        '${offline ? ', once online' : ''}', (db, open) async {
      await send(db);
      final runner = _Runner(1);
      final app = open(runner);
      await app.engine.drainOutbox();
      if (offline) {
        app.online(false);
        await _seconds(20);
      }
      app.container.invalidate(syncEngineProvider);
      app.container.read(syncEngineProvider);
      await _seconds(20);
      if (offline) {
        check(runner.ran.length).equals(1);
        app.online(true);
        await _seconds(1);
      }
      check(runner.ran.length).equals(2);
    });
  }

  wakeTest('an answer is looked for again as it comes due while a long reply '
      'runs in another chat', (db, open) async {
    await send(db, 'chat-slow');
    await send(db, 'chat-later');
    final later = _Runner(1, _Later());
    final slow = _Slow(later);
    final drained = open(slow).engine.drainOutbox();
    await _seconds(22);
    check(later.at).deepEquals([0, 20]);
    slow.over.complete();
    await drained;
  });

  for (final restarted in [false, true]) {
    wakeTest('in the background an answer is looked for again, and what failed '
        'is not tried beside it'
        '${restarted ? ', though due before the engine was built anew' : ''}', (
      db,
      open,
    ) async {
      await send(db);
      await send(db, 'chat-later');
      // One try behind it, and so due after the answer is looked for.
      await db.outboxDao.markFailedRetryable(
        await send(db, 'chat-egret'),
        error: '502',
        nextAttemptAt: _TestClock().nowEpochSeconds(),
      );
      final failed = _Runner(1), later = _Runner(1, _Later());
      final app = open(
        _ByChat({
          'chat-heron': failed,
          'chat-later': later,
          'chat-egret': _Runner(1),
        }),
      );
      await app.engine.drainOutbox();
      app.lifecycle.emit(AppLifecyclePhase.paused);
      await _seconds(17);
      if (restarted) {
        app.container.invalidate(syncEngineProvider);
        app.container.read(syncEngineProvider);
      }
      await _seconds(43);
      check(later.at.length).equals(2);
      check(failed.ran.length).equals(1);
      app.lifecycle.emit(AppLifecyclePhase.resumed);
      await _seconds(1);
      check(failed.ran.length).equals(2);
    });
  }

  wakeTest('one that failed once and now waits for another reply is not asked '
      'after, after a restart either', (db, open) async {
    final seq = await send(db);
    await db.outboxDao.markFailedRetryable(
      seq,
      error: '502',
      nextAttemptAt: _TestClock().nowEpochSeconds(),
    );
    final first = open(_Runner(99, _Busy()));
    await first.engine.drainOutbox();
    first.container.dispose();
    final app = open(_Runner(99, _Busy()));
    await app.engine.drainOutbox();
    await _seconds(60);
    check(app.drains).equals(1);
  });

  wakeTest('one waiting for another reply to end is not asked after', (
    db,
    open,
  ) async {
    await send(db);
    final runner = _Runner(99, _Busy());
    final app = open(runner);
    await app.engine.drainOutbox();
    await _seconds(60);
    check(runner.ran.length).equals(1);
    check(app.drains).equals(1);
  });

  wakeTest('one behind a request given up on is not asked after', (
    db,
    open,
  ) async {
    final first = await send(db);
    await db.outboxDao.markParked(first, error: 'refused');
    final second = await send(db);
    await db.outboxDao.markFailedRetryable(
      second,
      error: '502',
      nextAttemptAt: _TestClock().nowEpochSeconds() + 5,
    );
    final runner = _Runner(0);
    final app = open(runner);
    await app.engine.drainOutbox();
    app.drains = 0;
    await _seconds(60);
    check(runner.ran).isEmpty();
    check(app.drains).isLessOrEqual(1);
  });
}
