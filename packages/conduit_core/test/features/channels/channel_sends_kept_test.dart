// A message that wasn't sent is there again after the app was ended, by the user or by
// the system, and is never sent by itself.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

User _person(String id) =>
    User(id: id, username: id, email: '$id@example.test', role: 'user');

final _lost = DioException(
  requestOptions: RequestOptions(),
  type: DioExceptionType.connectionError,
);

DioException _refused(int status) => DioException(
  requestOptions: RequestOptions(),
  type: DioExceptionType.badResponse,
  response: Response(requestOptions: RequestOptions(), statusCode: status),
);

/// An Open WebUI with channels, for everybody who is signed in.
final class _Server {
  final rows = <Map<String, dynamic>>[];
  var _at = 10;

  bool has(String id) => rows.any((row) => row['id'] == id);

  Map<String, dynamic> store(
    String content, {
    required String by,
    String channel = 'c',
    String? parentId,
    String? replyToId,
    Object? files,
  }) {
    final row = <String, dynamic>{
      'id': 'm${++_at}',
      'channel_id': channel,
      'user_id': by,
      'user': {'id': by, 'name': by, 'role': 'user'},
      'content': content,
      'parent_id': parentId,
      'reply_to_id': replyToId,
      if (files != null) 'data': {'files': files},
      'created_at': _at,
    };
    rows.insert(0, row);
    return row;
  }
}

final class _Api implements ApiService {
  _Api(this.server, this.person);

  final _Server server;
  final String person;

  /// What becomes of a post: taken, or not; null hangs.
  Future<Map<String, dynamic>> Function(Map<String, dynamic> Function() take)?
  answers;

  /// Whether a post is answered at all.
  bool get hangs => answers == null || _isGone;
  var _isGone = false;

  /// It takes what is posted, and never says so.
  void takesAndIsGone() {
    _isGone = true;
    answers = (take) {
      take();
      return Completer<Map<String, dynamic>>().future;
    };
  }

  /// Whether its pages can't be read.
  var isUnreadable = false;

  final posts = <String>[];
  final _arrivals = StreamController<String>.broadcast(sync: true);
  var refuses = false;

  /// [content] is posted.
  Future<void> arrival(String content) => posts.contains(content)
      ? Future.value()
      : _arrivals.stream.firstWhere((it) => it == content);

  @override
  Future<Map<String, dynamic>> postChannelMessage(
    String channelId, {
    required String content,
    String? tempId,
    String? replyToId,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) {
    if (replyToId != null && !server.has(replyToId)) {
      return Future.error(_refused(400));
    }
    posts.add(content);
    _arrivals.add(content);
    final answer = answers;
    return answer == null
        ? Completer<Map<String, dynamic>>().future
        : answer(
            () => server.store(
              content,
              by: person,
              channel: channelId,
              parentId: parentId,
              replyToId: replyToId,
              files: data?['files'],
            ),
          );
  }

  Future<List<Map<String, dynamic>>> _page(
    String channelId,
    String? parentId,
    int skip,
    int limit,
  ) async => server.rows
      .where(
        (row) =>
            row['channel_id'] == channelId && row['parent_id'] == parentId,
      )
      .skip(skip)
      .take(limit)
      .toList();

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async => server.has(messageId)
      ? server.rows.firstWhere((row) => row['id'] == messageId)
      : throw _refused(404);

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) => isUnreadable
      ? Future.error(_lost)
      : _page(channelId, null, skip, limit);

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) => _page(channelId, messageId, skip, limit);

  @override
  Future<bool> updateMemberActiveStatus(
    String channelId, {
    required bool isActive,
  }) async {
    if (refuses) throw _lost;
    return true;
  }

  @override
  Future<void> deleteChannel(String channelId) async {
    if (refuses) throw _lost;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A device that is slow to store and to read, while [held].
final class _Slow extends QueryInterceptor {
  Completer<void>? held;

  /// What it can't do for a moment.
  bool writes = true;
  bool reads = true;

  /// How many of the next writes fail, whatever [writes] says.
  int refuses = 0;

  void _write() {
    if (writes && refuses == 0) return;
    if (refuses > 0) refuses--;
    throw StateError('full');
  }

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    await held?.future;
    _write();
    return executor.runInsert(statement, args);
  }

  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    await held?.future;
    _write();
    return executor.runDelete(statement, args);
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    await held?.future;
    if (!reads) throw StateError('busy');
    return executor.runSelect(statement, args);
  }
}

class _Channels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [
    Channel(id: 'c', name: 'Harbour'),
    Channel(id: 'd', name: 'Mole'),
  ];
}

final _session = NotifierProvider<_Session, Object>(_Session.new);

class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void next() => state = Object();
}

/// One start of the app, signed in to one account.
final class _Run {
  _Run(
    this.api,
    AppDatabase? database, {
    Future<User?>? knows,
  })
    : app = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          socketServiceProvider.overrideWithValue(null),
          channelsListProvider.overrideWith(_Channels.new),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_session),
          ),
          currentUserProvider2.overrideWithValue(
            knows == null ? _person(api.person) : null,
          ),
          if (knows != null) currentUserProvider.overrideWith((ref) => knows),
          appDatabaseProvider.overrideWithValue(database),
        ],
      );

  final _Api api;
  final ProviderContainer app;

  ChannelSends get sends => app.read(channelSendsProvider.notifier);

  Future<void> open({String channel = 'c', String? parentId}) async {
    parentId == null
        ? await app.read(channelMessagesProvider(channel).future)
        : await app.read(threadMessagesProvider(channel, parentId).future);
    await pumpEventQueue();
  }

  List<ChannelMessage> messages({String channel = 'c', String? parentId}) =>
      withChannelSends(
        parentId == null
            ? app.read(channelMessagesProvider(channel)).requireValue
            : app.read(threadMessagesProvider(channel, parentId)).requireValue,
        app
            .read(channelSendsProvider)
            .where(
              (send) => send.channelId == channel && send.parentId == parentId,
            ),
      );

  /// Oldest first: `!` one not sent, `…` one on its way.
  List<String> shown({String channel = 'c', String? parentId}) => [
    for (final message in messages(
      channel: channel,
      parentId: parentId,
    ).reversed)
      '${message.content}${switch (app.read(channelSendsProvider).where((it) => it.id == message.id).firstOrNull) {
        null => '',
        ChannelSend(failed: true) => '!',
        _ => '…',
      }}',
  ];

  /// Sends and waits for what comes of it: for its post alone where that hangs, and for
  /// nothing where it [waits] behind another or for the device. Then for the device.
  Future<void> send(
    String content, {
    String channel = 'c',
    String? parentId,
    ChannelMessage? replyTo,
    List<Map<String, dynamic>> files = const [],
    bool waits = false,
  }) async {
    final arrival = api.arrival(content);
    final sending = sends.send(
      channel,
      content: content,
      parentId: parentId,
      replyTo: replyTo,
      files: files,
    );
    final sent = sending.sent.then((_) {}, onError: (_) {});
    if (waits) {
      await pumpEventQueue();
      return;
    }
    await (api.hangs ? arrival : sent);
    await sends.stored(channel);
  }

  /// The app is gone: nothing of it runs on.
  void end() => app.dispose();
}

void main() {
  late _Server server;
  late AppDatabase database;

  setUp(() {
    server = _Server()
      ..store('Hello', by: 'bea')
      ..store('Ahoy', by: 'ada');
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
  });

  _Run start({
    String person = 'ada',
    AppDatabase? on,
    Future<User?>? knows,
  }) {
    final run = _Run(_Api(server, person), on ?? database, knows: knows);
    addTearDown(run.end);
    return run;
  }

  Future<Map<String, dynamic>> fails(Object _) async => throw _lost;

  for (final parentId in [null, 'm11']) {
    final place = parentId == null ? 'a channel' : 'a thread';

    test('in $place one that failed stands where it stood after the next start',
        () async {
      var run = start()..api.answers = fails;
      await run.open(parentId: parentId);
      await run.send('Tides?', parentId: parentId);
      final before = run.shown(parentId: parentId);
      check(before.last).equals('Tides?!');
      run.end();
      server.store('Later', by: 'bea', parentId: parentId);

      run = start()..api.answers = (take) async => take();
      await run.open(parentId: parentId);
      check(run.shown(parentId: parentId)).deepEquals([...before, 'Later']);
      // Nothing goes out by itself.
      check(run.api.posts).isEmpty();

      await run.sends.again(run.app.read(channelSendsProvider).single.id);
      await pumpEventQueue();
      check(run.shown(parentId: parentId).last).equals('Tides?');
      check(run.api.posts).deepEquals(['Tides?']);
      run.end();

      run = start();
      await run.open(parentId: parentId);
      check(run.shown(parentId: parentId).last).equals('Tides?');
      check(run.app.read(channelSendsProvider)).isEmpty();
    });
  }

  test('one on its way, and one that waits behind it, are not sent after the app was '
      'ended', () async {
    var run = start();
    await run.open();
    await run.send('One');
    await run.send('Two', waits: true);
    await run.sends.stored('c');
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'One…', 'Two…']);
    check(run.api.posts).deepEquals(['One']);
    run.end();

    run = start();
    await run.open();
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'One!', 'Two!']);
    check(run.api.posts).isEmpty();
  });

  test('one that the server took as the app ended is there once, whoever said the '
      'same', () async {
    server.store('Yes', by: 'ada');
    var run = start();
    await run.open();
    run.api.takesAndIsGone();
    await run.send('Yes');
    run.end();
    server.store('Yes', by: 'bea');

    run = start();
    await run.open();
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'Yes', 'Yes', 'Yes']);
    check(run.app.read(channelSendsProvider)).isEmpty();
    run.end();
    run = start();
    await run.open();
    check(run.shown()).has((it) => it.length, 'messages').equals(5);
  });

  test('one with a file that the server took as the app ended is there once', () async {
    final file = {'type': 'file', 'id': 'f1', 'url': 'f1', 'name': 'tides.pdf'};
    var run = start();
    await run.open();
    run.api.takesAndIsGone();
    await run.send('', files: [file]);
    run.end();

    run = start();
    await run.open();
    check(run.app.read(channelSendsProvider)).isEmpty();
    check(run.messages()).length.equals(3);
    check(run.messages().first.data).isNotNull().deepEquals({
      'files': [file],
    });
  });

  test('one that did not get there is not taken for the same words of somebody else, '
      'or for its own of before', () async {
    server.store('Yes', by: 'ada');
    var run = start();
    await run.open();
    await run.send('Yes');
    run.end();
    server.store('Yes', by: 'bea');

    run = start();
    await run.open();
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'Yes', 'Yes!', 'Yes']);
  });

  test('Retry finds one that the server took and that is further up than the page',
      () async {
    var run = start();
    await run.open();
    run.api.takesAndIsGone();
    await run.send('Yes');
    run.end();
    for (var i = 0; i < 70; i++) {
      server.store('Chatter $i', by: 'bea');
    }

    run = start()..api.answers = (take) async => take();
    await run.open();
    check(run.app.read(channelSendsProvider)).length.equals(1);
    await run.sends.again(run.app.read(channelSendsProvider).single.id);
    await pumpEventQueue();
    check(run.api.posts).isEmpty();
    check(run.app.read(channelSendsProvider)).isEmpty();
    check(server.rows.where((row) => row['content'] == 'Yes')).length.equals(1);
  });

  test('it keeps its files, what it answers, and its sender', () async {
    final file = {'type': 'file', 'id': 'f1', 'url': 'f1', 'name': 'tides.pdf'};
    var run = start()..api.answers = fails;
    await run.open();
    await run.send(
      'See this',
      replyTo: run.messages().last,
      files: [file],
    );
    final before = run.messages().first;
    run.end();

    run = start();
    await run.open();
    final after = run.messages().first;
    check(after.content).equals('See this');
    check(after.data).isNotNull().deepEquals({
      'files': [file],
    });
    check(after.replyToId).equals('m11');
    check(after.replyToMessage?.content).equals('Hello');
    check(after.replyToMessage?.userName).equals('bea');
    check(after.user).equals(before.user);
    check(after.createdAt).equals(before.createdAt);
  });

  for (final (what, arrived, isThere) in [
    ('answers it still where that is there', false, true),
    ('goes out as an ordinary one where that is gone', false, false),
    ('is not posted again where it got there before that went', true, false),
  ]) {
    test('Retry of one that answers a message $what', () async {
      var run = start()..api.answers = fails;
      await run.open();
      final hello = run.messages().last;
      if (arrived) run.api.takesAndIsGone();
      await run.send('Yes', replyTo: hello);
      run.end();
      // Further up than the page.
      for (var i = 0; i < 70; i++) {
        server.store('Chatter $i', by: 'bea');
      }
      if (!isThere) server.rows.removeWhere((row) => row['id'] == hello.id);

      run = start()..api.answers = (take) async => take();
      await run.open();
      final alone = <String>[];
      run.sends.sentAlone.add((_, replyToId) => alone.add(replyToId));
      await run.sends.again(run.app.read(channelSendsProvider).single.id);
      await run.sends.stored('c');
      check(alone).deepEquals([if (!arrived && !isThere) hello.id]);
      check(run.app.read(channelSendsProvider)).isEmpty();
      check(run.api.posts).deepEquals([if (!arrived) 'Yes']);
      final row = server.rows.singleWhere((row) => row['content'] == 'Yes');
      check(row['reply_to_id']).equals(arrived || isThere ? hello.id : null);
    });
  }

  test('one that went out as an ordinary one is still the one that answered', () async {
    final run = start()..api.answers = fails;
    await run.open();
    final hello = run.messages().last;
    await run.send('Yes', replyTo: hello);
    server.rows.removeWhere((row) => row['id'] == hello.id);
    final id = run.app.read(channelSendsProvider).single.id;
    await check(run.sends.again(id)).throws<DioException>();
    check(run.app.read(channelSendsProvider).single.message.replyToId).isNull();
    // As a window knows it, and as it is now.
    for (final replyToId in [hello.id, null]) {
      check(run.sends.unsent('c', content: 'Yes', replyToId: replyToId))
          .equals(id);
    }
    check(run.sends.unsent('c', content: 'Yes', replyToId: 'm99')).isNull();

    // Sent at last, which is told once.
    final alone = <String>[];
    run.sends.sentAlone.add((_, replyToId) => alone.add(replyToId));
    run.api.answers = (take) async => take();
    await run.sends.again(id);
    check(alone).deepEquals([hello.id]);
  });

  // It got there without an answer to its post.
  for (final way in ['the socket', 'a page', 'a page read while it was out']) {
    for (final asReply in [false, true]) {
      test('one that $way brings is told of ${asReply ? 'never where it '
          'answers still' : 'once where it went out as an ordinary one'}', () async {
        final run = start()..api.answers = fails;
        await run.open();
        final hello = run.messages().last;
        await run.send('Yes', replyTo: hello);
        server.rows.removeWhere((row) => row['id'] == hello.id);
        final alone = <String>[];
        run.sends.sentAlone.add((_, replyToId) => alone.add(replyToId));
        final id = run.app.read(channelSendsProvider).single.id;
        final answer = Completer<void>();
        run.api
          ..posts.clear()
          ..answers = (_) async {
            await answer.future;
            throw _lost;
          };
        final over = run.sends.again(id).then((_) {}, onError: (_) {});
        await run.api.arrival('Yes');
        Map<String, dynamic> arrives() => server.store(
          'Yes',
          by: 'ada',
          replyToId: asReply ? hello.id : null,
        );
        Future<void> readPage() async {
          run.app.invalidate(channelMessagesProvider('c'));
          await run.open();
        }

        if (way == 'a page read while it was out') {
          arrives();
          await readPage();
          check(run.app.read(channelSendsProvider).single.foundAs).isNotNull();
          run.api.isUnreadable = true;
          answer.complete();
          await over;
        } else {
          answer.complete();
          await over;
          check(run.app.read(channelSendsProvider).single.failed).isTrue();
          check(alone).isEmpty();
          final row = arrives();
          way == 'the socket'
              ? run.sends.heard(id, ChannelMessage.fromJson(row))
              : await readPage();
        }
        run.api.isUnreadable = false;
        await readPage();
        check(run.app.read(channelSendsProvider)).isEmpty();
        check(alone).deepEquals([if (!asReply) hello.id]);
      });
    }
  }

  test('one that went out as an ordinary one is found as that', () async {
    var run = start()..api.answers = fails;
    await run.open();
    final hello = run.messages().last;
    await run.send('Yes', replyTo: hello);
    server.rows.removeWhere((row) => row['id'] == hello.id);
    // It gets there, and the app ends before the answer.
    run.api
      ..posts.clear()
      ..takesAndIsGone();
    unawaited(
      run.sends
          .again(run.app.read(channelSendsProvider).single.id)
          .then((_) {}, onError: (_) {}),
    );
    await run.api.arrival('Yes');
    run.end();
    for (var i = 0; i < 70; i++) {
      server.store('Chatter $i', by: 'bea');
    }

    run = start()..api.answers = (take) async => take();
    await run.open();
    await run.sends.again(run.app.read(channelSendsProvider).single.id);
    check(run.api.posts).isEmpty();
    check(server.rows.where((row) => row['content'] == 'Yes')).length.equals(1);
  });

  for (final restarts in [false, true]) {
    final when = restarts ? 'after a restart' : 'in the same run';

    test('an ordinary one of the same words is not taken for an answer that failed, '
        '$when', () async {
      var run = start()..api.answers = fails;
      _Run next() {
        if (!restarts) return run;
        run.end();
        return start()..api.answers = fails;
      }

      await run.open();
      final hello = run.messages().last;
      await run.send('Yes', replyTo: hello);
      run = next();
      await run.open();
      // Written on another device: not in the list here, which hears of nothing.
      server.store('Yes', by: 'ada');
      server.rows.removeWhere((row) => row['id'] == hello.id);
      for (var times = 0; times < 2; times++) {
        final id = run.app.read(channelSendsProvider).single.id;
        await check(run.sends.again(id)).throws<DioException>();
        check(run.app.read(channelSendsProvider).single.failed).isTrue();
        run = next();
        await run.open();
        check(run.app.read(channelSendsProvider)).length.equals(1);
      }
      run.api.answers = (take) async => take();
      await run.sends.again(run.app.read(channelSendsProvider).single.id);
      check(run.app.read(channelSendsProvider)).isEmpty();
      check(server.rows.where((row) => row['content'] == 'Yes')).length.equals(2);
    });

    test('an answer that got there late is found once it goes out as an ordinary one, '
        '$when', () async {
      var run = start()..api.answers = fails;
      await run.open();
      final hello = run.messages().last;
      await run.send('Yes', replyTo: hello);
      server.rows.removeWhere((row) => row['id'] == hello.id);
      await check(
        run.sends.again(run.app.read(channelSendsProvider).single.id),
      ).throws<DioException>();
      server.store('Yes', by: 'ada', replyToId: hello.id);
      // Further up than the page.
      for (var i = 0; i < 70; i++) {
        server.store('Chatter $i', by: 'bea');
      }
      if (restarts) {
        run.end();
        run = start();
        await run.open();
      }
      run.api
        ..posts.clear()
        ..answers = (take) async => take();
      await run.sends.again(run.app.read(channelSendsProvider).single.id);
      check(run.api.posts).isEmpty();
      check(run.app.read(channelSendsProvider)).isEmpty();
      check(server.rows.where((row) => row['content'] == 'Yes')).length.equals(1);
    });
  }

  test('an answer that got there late is found on a page that is read', () async {
    var run = start()..api.answers = fails;
    await run.open();
    final hello = run.messages().last;
    await run.send('Yes', replyTo: hello);
    server.rows.removeWhere((row) => row['id'] == hello.id);
    await check(
      run.sends.again(run.app.read(channelSendsProvider).single.id),
    ).throws<DioException>();
    run.end();
    server.store('Yes', by: 'ada', replyToId: hello.id);
    run = start();
    await run.open();
    check(run.shown()).deepEquals(['Ahoy', 'Yes']);
  });

  test('one that is let go of stays gone', () async {
    var run = start()..api.answers = fails;
    await run.open();
    await run.send('One');
    await run.send('Two');
    run.sends.drop(run.app.read(channelSendsProvider).first.id);
    await pumpEventQueue();
    run.end();

    run = start();
    await run.open();
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'Two!']);
  });

  group('one that is let go of', () {
    final file = {'type': 'file', 'id': 'f1', 'url': 'f1', 'name': 'tides.pdf'};

    /// Three that weren't sent, the second an answer with a file, and let go of.
    Future<(_Run, String)> dropped() async {
      final run = start()..api.answers = fails;
      await run.open();
      await run.send('One');
      await run.send('Two', replyTo: run.messages().last, files: [file]);
      await run.send('Three');
      final id = run.app.read(channelSendsProvider)[1].id;
      check(await run.sends.drop(id)).isTrue();
      check(run.shown()).deepEquals(['Hello', 'Ahoy', 'One!', 'Three!']);
      return (run, id);
    }

    test('is there again as it was, also after the next start', () async {
      var (run, id) = await dropped();
      check(await run.sends.restore(id)).isTrue();
      void isBack() {
        check(run.shown())
            .deepEquals(['Hello', 'Ahoy', 'One!', 'Two!', 'Three!']);
        final two = run.messages().singleWhere((it) => it.content == 'Two');
        check(two.data).isNotNull().deepEquals({
          'files': [file],
        });
        check(two.replyToId).equals('m11');
      }

      isBack();
      check(await run.sends.restore(id)).isFalse();
      run.end();
      run = start();
      await run.open();
      isBack();
    });

    test('is there again though the device still deletes it', () async {
      final run = start()..api.answers = fails;
      await run.open();
      await run.send('One');
      final id = run.app.read(channelSendsProvider).single.id;
      final drops = run.sends.drop(id);
      check(await run.sends.restore(id)).isTrue();
      check(await drops).isTrue();
      run.end();
      final next = start();
      await next.open();
      check(next.shown()).deepEquals(['Hello', 'Ahoy', 'One!']);
    });

    for (final (what, goes) in <(String, Future<void> Function(_Run, String))>[
      (
        'another was let go of since',
        (run, _) =>
            run.sends.drop(run.app.read(channelSendsProvider).first.id),
      ),
      ('its channel is left', (run, _) => run.sends.forget('c')),
      (
        'the socket brought it',
        (run, id) async => run.sends.heard(
          id,
          ChannelMessage.fromJson(server.store('Two', by: 'ada')),
        ),
      ),
      (
        'the account changed',
        (run, _) async => run.app.read(_session.notifier).next(),
      ),
    ]) {
      test('stays away once $what', () async {
        final (run, id) = await dropped();
        // As the notice holds it: after a change of account nobody has asked anew.
        final sends = run.sends;
        await goes(run, id);
        check(await sends.restore(id)).isFalse();
        check(run.app.read(channelSendsProvider).map((it) => it.id))
            .not((it) => it.contains(id));
      });
    }

    test('is not there twice where the server had it', () async {
      final (run, id) = await dropped();
      server.store('Two', by: 'ada', replyToId: 'm11', files: [file]);
      run.app.invalidate(channelMessagesProvider('c'));
      await run.open();
      check(await run.sends.restore(id)).isFalse();
      check(run.shown()).deepEquals(['Hello', 'Ahoy', 'One!', 'Three!', 'Two']);
    });
  });

  // The account is changed while it is out, and is back later.
  for (final taken in [true, false]) {
    test('one that the account was changed over is there once, '
        '${taken ? 'as the server took it' : 'not sent, as the server never had it'}',
        () async {
      final run = start();
      await run.open();
      final late = Completer<void>();
      run.api.answers = (take) async {
        final row = taken ? take() : null;
        await late.future;
        return row ?? (throw _lost);
      };
      final arrival = run.api.arrival('Low tide');
      final sent = run.sends.send('c', content: 'Low tide').sent;
      final refused = check(sent).throws<Object>();
      await arrival;
      run.app.read(_session.notifier).next();
      await pumpEventQueue();
      late.complete();
      await refused;
      run.app.read(_session.notifier).next();
      await run.open();
      check(run.shown())
          .deepEquals(['Hello', 'Ahoy', 'Low tide${taken ? '' : '!'}']);
      check(run.api.posts).deepEquals(['Low tide']);
    });
  }

  test('two accounts of one server see their own', () async {
    final other = AppDatabase(NativeDatabase.memory());
    addTearDown(other.close);
    final ada = start()..api.answers = fails;
    await ada.open();
    await ada.send("Ada's");
    ada.end();
    final bea = start(person: 'bea', on: other)..api.answers = fails;
    await bea.open();
    check(bea.shown()).deepEquals(['Hello', 'Ahoy']);
    await bea.send("Bea's");
    bea.end();

    final again = start();
    await again.open();
    check(again.shown()).deepEquals(['Hello', 'Ahoy', "Ada's!"]);
    again.end();
    // Somebody else signed in to the same account: not theirs, and not lost.
    final somebody = start(person: 'bea')..api.answers = fails;
    await somebody.open();
    check(somebody.shown()).deepEquals(['Hello', 'Ahoy']);
    await somebody.send('Mine');
    somebody.end();
    final back = start();
    await back.open();
    check(back.shown()).deepEquals(['Hello', 'Ahoy', "Ada's!"]);
  });

  test('a sign-out takes it with the rest of the account', () async {
    final directory = Directory.systemTemp.createTempSync('unsent');
    addTearDown(() => directory.deleteSync(recursive: true));
    final manager = DatabaseManager(
      databaseDirectory: () async => directory,
      openDatabase: (name) =>
          AppDatabase(NativeDatabase(File('${directory.path}/$name.sqlite'))),
    );
    final device = ProviderContainer(
      overrides: [databaseManagerProvider.overrideWithValue(manager)],
    );
    addTearDown(device.dispose);
    for (final signsOut in [false, true]) {
      final run = start(on: manager.openForServerId('home'))
        ..api.answers = fails;
      await run.open();
      check(run.shown().where((it) => it.endsWith('!')))
          .length.equals(signsOut ? 1 : 0);
      if (!signsOut) await run.send('Tides?');
      run.end();
      if (signsOut) await device.read(openWebUiDatabasePurgeProvider)('home');
    }
    final run = start(on: manager.openForServerId('home'));
    await run.open();
    check(run.shown()).deepEquals(['Hello', 'Ahoy']);
    await manager.deleteFor('home');
  });

  for (final (what, part) in <(String, Future<void> Function(ChannelsList))>[
    ('leaves', (channels) => channels.leave('c')),
    ('deletes', (channels) => channels.delete('c')),
  ]) {
    test('it goes with a channel that the user $what, if the server lets them',
        () async {
      var run = start()..api.answers = fails;
      await run.app.read(channelsListProvider.future);
      await run.open();
      await run.open(channel: 'd');
      await run.send('Here');
      await run.send('There', channel: 'd');
      run.api.refuses = true;
      await check(
        part(run.app.read(channelsListProvider.notifier)),
      ).throws<DioException>();
      await pumpEventQueue();
      run.end();

      run = start();
      await run.app.read(channelsListProvider.future);
      await run.open();
      check(run.shown()).deepEquals(['Hello', 'Ahoy', 'Here!']);
      await part(run.app.read(channelsListProvider.notifier));
      await pumpEventQueue();
      run.end();

      run = start();
      await run.open();
      await run.open(channel: 'd');
      check(run.shown()).deepEquals(['Hello', 'Ahoy']);
      check(run.shown(channel: 'd')).deepEquals(['There!']);
    });
  }

  test('it goes out only once it is stored, with the time it is sent after', () async {
    final slow = _Slow();
    final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
    addTearDown(device.close);
    final run = start(on: device);
    await run.open();
    final stored = <String?>[];
    run.api.answers = (take) async {
      final row = await device
          .customSelect('SELECT content FROM composer_drafts')
          .getSingleOrNull();
      stored.add(row?.read<String>('content'));
      return take();
    };
    slow.held = Completer();
    await run.send('Tides?', waits: true);
    check(run.shown().last).equals('Tides?…');
    check(run.api.posts).isEmpty();
    // First as written, then with the time.
    final first = slow.held!;
    slow.held = Completer();
    first.complete();
    await pumpEventQueue();
    check(run.api.posts).isEmpty();
    slow.held!.complete();
    slow.held = null;
    await pumpEventQueue();
    check(run.api.posts).deepEquals(['Tides?']);
    check(stored.single).isNotNull().contains('"sentAfter":12');
    check(run.shown().last).equals('Tides?');
  });

  test('it is there with the messages, not after them', () async {
    final slow = _Slow();
    final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
    addTearDown(device.close);
    var run = start(on: device)..api.answers = fails;
    await run.open();
    await run.send('Tides?');
    run.end();

    run = start(on: device);
    final held = slow.held = Completer();
    final messages = run.app.listen(channelMessagesProvider('c'), (_, _) {});
    await pumpEventQueue();
    check(messages.read().hasValue).isFalse();
    slow.held = null;
    held.complete();
    await pumpEventQueue();
    check(messages.read().hasValue).isTrue();
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'Tides?!']);
  });

  // A start without a connection: who is signed in is known only later.
  for (final known in [true, false]) {
    test('it is stored before it is known who is signed in, '
        'who ${known ? 'is known then' : 'never is in that run'}', () async {
      var run = start()..api.answers = fails;
      await run.open();
      await run.send('Before');
      run.end();

      final user = Completer<User?>();
      run = start(knows: user.future)..api.answers = fails;
      await run.send('Meanwhile');
      if (known) {
        user.complete(_person('ada'));
        await run.open();
        check(run.shown()).deepEquals([
          'Hello',
          'Ahoy',
          'Before!',
          'Meanwhile!',
        ]);
      }
      run.end();

      run = start();
      await run.open();
      check(run.shown()).deepEquals(['Hello', 'Ahoy', 'Before!', 'Meanwhile!']);
    });
  }

  for (final parentId in [null, 'm11']) {
    test('one that the server took is there once as an older page of '
        '${parentId == null ? 'the channel' : 'the thread'} has it', () async {
      var run = start();
      await run.open(parentId: parentId);
      run.api.takesAndIsGone();
      await run.send('Yes', parentId: parentId);
      run.end();
      for (var i = 0; i < 60; i++) {
        server.store('Chatter $i', by: 'bea', parentId: parentId);
      }

      run = start();
      await run.open(parentId: parentId);
      check(run.app.read(channelSendsProvider)).length.equals(1);
      await (parentId == null
          ? run.app.read(channelMessagesProvider('c').notifier).loadMore()
          : run.app
                .read(threadMessagesProvider('c', parentId).notifier)
                .loadMore());
      await pumpEventQueue();
      check(run.app.read(channelSendsProvider)).isEmpty();
      check(
        run.shown(parentId: parentId).where((it) => it.startsWith('Yes')),
      ).deepEquals(['Yes']);
    });
  }

  for (final odd in [
    '[{"id":"later-version","v":9}]',
    '{"v":9,"unsent":[]}',
    '[{"id":"cut',
  ]) {
    test('what cannot be read is neither written over nor in the way: $odd',
        () async {
      await database.composerDraftsDao.saveDraft(
        scope: 'channel-unsent',
        chatId: 'c',
        content: odd,
        updatedAt: 1,
      );
      Future<String> stored() async =>
          (await database.composerDraftsDao.readDraft('channel-unsent', 'c'))!
              .content;
      bool isThere(Object? json) =>
          json == odd ||
          jsonEncode(json) == odd ||
          jsonEncode([json]) == odd ||
          json is List && json.any(isThere);
      var run = start()..api.answers = fails;
      await run.open();
      await run.send('One');
      run.end();
      check(isThere(jsonDecode(await stored()))).isTrue();

      run = start();
      await run.open();
      check(run.shown()).deepEquals(['Hello', 'Ahoy', 'One!']);
      run.sends.drop(run.app.read(channelSendsProvider).single.id);
      await pumpEventQueue();
      check(isThere(jsonDecode(await stored()))).isTrue();
    });
  }

  test('a channel is left only once what was not sent there is gone', () async {
    final slow = _Slow();
    final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
    addTearDown(device.close);
    final run = start(on: device)..api.answers = fails;
    await run.app.read(channelsListProvider.future);
    await run.open();
    await run.send('Here');
    final held = slow.held = Completer();
    var isLeft = false;
    final left = run.app
        .read(channelsListProvider.notifier)
        .leave('c')
        .then((_) => isLeft = true);
    await pumpEventQueue();
    // It is off the list at the press.
    check(run.app.read(channelsListProvider).requireValue.map((it) => it.id))
        .deepEquals(['d']);
    check(isLeft).isFalse();
    slow.held = null;
    held.complete();
    await left;
    check(await device.select(device.composerDrafts).get()).isEmpty();
  });

  test('one that arrives while Retry is stored is not posted again', () async {
    var run = start();
    await run.open();
    await run.send('Yes');
    run.end();

    final slow = _Slow();
    final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
    addTearDown(device.close);
    run = start(on: device)..api.answers = fails;
    await run.open();
    await run.send('Yes');
    final id = run.app.read(channelSendsProvider).single.id;
    run.api
      ..posts.clear()
      ..answers = (take) async => take();
    final held = slow.held = Completer();
    final again = run.sends.again(id);
    await pumpEventQueue();
    check(run.api.posts).isEmpty();
    // The first post gets there after all, and the socket tells of it.
    final row = server.store('Yes', by: 'ada');
    run.sends.heard(id, ChannelMessage.fromJson(row));
    slow.held = null;
    held.complete();
    check((await again).id).equals(row['id'] as String);
    await run.sends.stored('c');
    check(run.api.posts).isEmpty();
  });

  test('one that could not be deleted on the device is there, and can be let go of '
      'again', () async {
    final slow = _Slow();
    final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
    addTearDown(device.close);
    var run = start(on: device)..api.answers = fails;
    await run.open();
    await run.send('One');
    await run.send('Two');
    final id = run.app.read(channelSendsProvider).first.id;
    slow.writes = false;
    check(await run.sends.drop(id)).isFalse();
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'One!', 'Two!']);
    slow.writes = true;
    check(await run.sends.drop(id)).isTrue();
    run.end();
    run = start(on: device);
    await run.open();
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'Two!']);
  });

  for (final what in ['read', 'written']) {
    test('what was not sent in a channel that is left goes, though the device cannot be '
        '$what at that moment', () => fakeAsync((async) {
      final slow = _Slow();
      final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
      Future<void> first() async {
        final run = start(on: device)..api.answers = fails;
        await run.open();
        await run.send('Here');
        run.end();
      }

      var steps = 0;
      late _Run run;
      Future<void> leaves() async {
        run = start(on: device);
        await run.app.read(channelsListProvider.future);
        if (what == 'written') await run.open();
        slow
          ..reads = what != 'read'
          ..writes = what != 'written';
        await run.app.read(channelsListProvider.notifier).leave('c');
        slow.reads = slow.writes = true;
        steps++;
      }

      unawaited(first().then((_) => leaves()));
      async.elapse(const Duration(minutes: 2));
      check(steps).equals(1);
      late List<Object?> left;
      unawaited(
        device
            .select(device.composerDrafts)
            .get()
            .then((rows) => left = [for (final row in rows) row.content]),
      );
      async.flushMicrotasks();
      check(left).isEmpty();
      run.end();
      unawaited(device.close());
      async.elapse(const Duration(minutes: 1));
    }));
  }

  for (final (what, arrives, isNamed) in [
    ('and arrives meanwhile is there once', true, true),
    ('and is on a page read meanwhile is there once', true, false),
    ('stays stored as another one is deleted behind it', false, false),
  ]) {
    test('one that could not be deleted $what', () async {
      final slow = _Slow();
      final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
      addTearDown(device.close);
      var run = start(on: device)..api.answers = fails;
      await run.open();
      await run.send('One');
      await run.send('Two');
      final [one, two] = [
        for (final send in run.app.read(channelSendsProvider)) send.id,
      ];
      final held = slow.held = Completer();
      slow.refuses = 1;
      final drops = run.sends.drop(one);
      check(run.shown()).deepEquals(['Hello', 'Ahoy', 'Two!']);
      final alsoDrops = arrives ? null : run.sends.drop(two);
      if (arrives) {
        final row = ChannelMessage.fromJson(server.store('One', by: 'ada'));
        run.app.read(channelMessagesProvider('c').notifier).prependMessage(row);
        if (isNamed) run.sends.heard(one, row);
      }
      slow.held = null;
      held.complete();
      check(await drops).equals(arrives);
      if (alsoDrops != null) check(await alsoDrops).isTrue();
      await run.sends.stored('c');
      check(slow.refuses).equals(0);
      final row = await device.composerDraftsDao.readDraft('channel-unsent', 'c');
      check([
        for (final one in jsonDecode(row!.content) as List) (one as Map)['text'],
      ]).deepEquals([arrives ? 'Two' : 'One']);
      final shown = run.shown();
      check(shown.toSet()).deepEquals({
        'Hello',
        'Ahoy',
        ...arrives ? ['One', 'Two!'] : ['One!'],
      });
      check(shown).length.equals(arrives ? 4 : 3);
      run.end();
      run = start(on: device);
      await run.open();
      check(run.shown().toSet()).deepEquals(shown.toSet());
      check(run.shown()).length.equals(shown.length);
    });
  }

  test('one that is let go of can be back though the one before could not be '
      'deleted', () async {
    final slow = _Slow();
    final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
    addTearDown(device.close);
    final run = start(on: device)..api.answers = fails;
    await run.open();
    await run.send('One');
    await run.send('Two');
    final [one, two] = [
      for (final send in run.app.read(channelSendsProvider)) send.id,
    ];
    final held = slow.held = Completer();
    slow.refuses = 1;
    final drops = [run.sends.drop(one), run.sends.drop(two)];
    slow.held = null;
    held.complete();
    check(await Future.wait(drops)).deepEquals([false, true]);
    check(await run.sends.restore(two)).isTrue();
    check(run.shown()).deepEquals(['Hello', 'Ahoy', 'One!', 'Two!']);
  });

  for (final backwards in [false, true]) {
    test('two that could not be deleted are back in their order, the '
        '${backwards ? 'last' : 'first'} one let go of first', () async {
      final slow = _Slow();
      final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
      addTearDown(device.close);
      final run = start(on: device)..api.answers = fails;
      await run.open();
      for (final words in ['One', 'Two', 'Three']) {
        await run.send(words);
      }
      List<String> words() => [
        for (final send in run.app.read(channelSendsProvider))
          send.message.content,
      ];
      final ids = [
        for (final send in run.app.read(channelSendsProvider).skip(1)) send.id,
      ];
      final held = slow.held = Completer();
      slow.writes = false;
      final drops = [
        for (final id in backwards ? ids.reversed : ids) run.sends.drop(id),
      ];
      check(words()).deepEquals(['One']);
      slow.held = null;
      held.complete();
      check(await Future.wait(drops)).deepEquals([false, false]);
      check(words()).deepEquals(['One', 'Two', 'Three']);
    });
  }

  test('a channel that is left as the app ends is nobody else\'s to clear', () async {
    final slow = _Slow();
    final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
    addTearDown(device.close);
    final run = start(on: device)..api.answers = fails;
    await run.open();
    await run.send('Here');
    final held = slow.held = Completer();
    final forgets = run.sends.forget('c');
    await pumpEventQueue();
    run.end();
    slow
      ..writes = false
      ..held = null;
    held.complete();
    // Nothing is thrown, here or later.
    await forgets;
    await pumpEventQueue();
  });

  for (final (what, row) in [
    ('a later version stored', {'id': 'x', 'v': 9}),
    (
      'somebody else wrote',
      {'id': 'x', 'by': 'bea', 'text': 'Ahoy', 'at': 1},
    ),
  ]) {
    test('what $what in a channel goes with it', () async {
      await database.composerDraftsDao.saveDraft(
        scope: 'channel-unsent',
        chatId: 'c',
        content: jsonEncode([row]),
        updatedAt: 1,
      );
      final run = start();
      await run.app.read(channelsListProvider.future);
      await run.open();
      await run.app.read(channelsListProvider.notifier).leave('c');
      check(await database.select(database.composerDrafts).get()).isEmpty();
    });
  }

  test('one that is let go of as its channel is left does not come back', () =>
      fakeAsync((async) {
        final slow = _Slow();
        final device = AppDatabase(NativeDatabase.memory().interceptWith(slow));
        late _Run run;
        var steps = 0;
        late bool isGone;
        Future<void> both() async {
          run = start(on: device)..api.answers = fails;
          await run.app.read(channelsListProvider.future);
          await run.open();
          await run.send('Here');
          final held = slow.held = Completer();
          final drops = run.sends.drop(
            run.app.read(channelSendsProvider).single.id,
          );
          final leaves = run.app.read(channelsListProvider.notifier).leave('c');
          await pumpEventQueue();
          // Neither can be written.
          slow
            ..writes = false
            ..held = null;
          held.complete();
          isGone = await drops;
          await leaves;
          check(run.app.read(channelSendsProvider)).isEmpty();
          slow.writes = true;
          steps++;
        }

        unawaited(both());
        async.elapse(const Duration(minutes: 2));
        check(steps).equals(1);
        check(isGone).isTrue();
        late List<Object?> left;
        unawaited(
          device
              .select(device.composerDrafts)
              .get()
              .then((rows) => left = [for (final row in rows) row.content]),
        );
        async.flushMicrotasks();
        check(left).isEmpty();
        run.end();
        unawaited(device.close());
        async.elapse(const Duration(minutes: 1));
      }));
}
