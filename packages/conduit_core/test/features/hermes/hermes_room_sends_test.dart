import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/socket_gateway.dart';

/// A gateway with one room, whose answers to a message are the test's.
final class _Hermes {
  _Hermes() {
    service = socketHermes(
      SocketGateway(
        (method, params) => switch (method) {
          'groups.state' => {
            'room': {
              'room_id': 'standup',
              'name': 'Standup',
              'authority_epoch': 1,
              'latest_seq': log.length,
              'members': [
                {'member_id': 'scout', 'profile': 'scout', 'handle': 'scout'},
              ],
            },
          },
          'groups.log' => {
            'events': log.skip(params['since_seq'] as int).toList(),
            'cursor': log.length,
            'has_more': false,
          },
          'groups.send' => _asked(params),
          _ => null,
        },
      ),
    );
  }

  late final HermesDesktopApiService service;
  final log = <Map<String, Object?>>[];

  /// The messages that came, in order, each with what answers it.
  final asked = <({String id, String text, Completer<Object?> answer})>[];

  Iterable<String> get texts => asked.map((one) => one.text);

  Future<Object?> _asked(Map params) {
    final answer = Completer<Object?>();
    asked.add((
      id: params['event_id'] as String,
      text: (params['payload'] as Map)['text'] as String,
      answer: answer,
    ));
    return answer.future;
  }

  void say(String text) => _log('message.member', 'other-${log.length}', text, {
    'kind': 'member',
    'id': 'scout',
  });

  void _log(String kind, String id, String text, Map<String, Object?> actor) {
    if (log.any((event) => event['event_id'] == id)) return;
    log.add({
      'seq': log.length + 1,
      'kind': kind,
      'event_id': id,
      'actor': actor,
      'payload': {'text': text},
    });
  }

  /// Hermes posts message [n], once.
  void post(int n) => _log(
    'message.user',
    'user:${sha256.convert(utf8.encode(asked[n].id))}',
    asked[n].text,
    {'kind': 'user', 'id': 'desktop'},
  );

  void take(int n) =>
      asked[n].answer.complete({'client_event_id': asked[n].id, 'accepted': true});

  void fail(int n, [Object? data]) => asked[n].answer.complete({
    'error': {'code': 5112, 'message': 'driver busy', 'data': ?data},
  });
}

/// Fails the next reads of what is stored, as many as [failing].
final class _Reads extends QueryInterceptor {
  int failing = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (failing > 0 && statement.contains('composer_drafts')) {
      failing--;
      throw StateError('busy');
    }
    return super.runSelect(executor, statement, args);
  }
}

void main() {
  late _Reads reads;
  late AppDatabase database;
  late _Hermes hermes;
  setUp(() {
    reads = _Reads();
    database = AppDatabase(NativeDatabase.memory().interceptWith(reads));
    addTearDown(database.close);
    hermes = _Hermes();
  });

  /// The app, and the room open in it.
  (HermesRoomController, List<String> Function(), ProviderContainer) opens({
    String owner = 'home',
  }) {
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(hermes.service),
        hermesDraftOwnerProvider.overrideWithValue(owner),
        directLocalDatabaseProvider.overrideWithValue(database),
      ],
    );
    addTearDown(container.dispose);
    final room = container.listen(hermesRoomProvider('standup'), (_, _) {});
    // Each message as the room shows it: "~" on its way, "!" not sent.
    List<String> shown() {
      final view = room.read();
      return [
        for (final item in projectHermesRoomTimeline(
          view.events,
          view.room!,
          unsent: view.unsent,
        ).cast<HermesRoomMessageItem>())
          switch (item.unsent) {
            null => item.text,
            final one when one.failed => '!${item.text}',
            final one when one.state.name == 'taken' => '=${item.text}',
            _ => '~${item.text}',
          },
      ];
    }

    return (
      container.read(hermesRoomProvider('standup').notifier),
      shown,
      container,
    );
  }

  test('messages stand in the room at the press, and reach Hermes in the order '
      'written', () async {
    hermes.say('Morning');
    final (room, shown, _) = opens();
    await room.refresh();
    final sent = [room.send('one'), room.send('two')];
    check(shown()).deepEquals(['Morning', '~one', '~two']);
    await pumpEventQueue();
    check(hermes.texts).deepEquals(['one']);
    hermes.say('Meanwhile');
    await room.refresh();
    check(shown()).deepEquals(['Morning', 'Meanwhile', '~one', '~two']);

    hermes.take(0);
    await sent[0];
    check(shown().last).equals('~two');
    check(shown()).contains('=one');
    await pumpEventQueue();
    check(hermes.texts).deepEquals(['one', 'two']);
    hermes.post(0);
    hermes.post(1);
    hermes.take(1);
    await sent[1];
    await room.refresh();
    check(shown()).deepEquals(['Morning', 'Meanwhile', 'one', 'two']);
  });

  test('the row keeps its key as the log takes its place, once, whichever comes '
      'first', () async {
    for (final logFirst in [true, false]) {
      hermes = _Hermes()..say('Morning');
      final (room, shown, container) = opens();
      await room.refresh();
      String key() {
        final view = container.read(hermesRoomProvider('standup'));
        return projectHermesRoomTimeline(
          view.events,
          view.room!,
          unsent: view.unsent,
        ).last.key;
      }

      final sent = room.send('one');
      final before = key();
      await pumpEventQueue();
      hermes.post(0);
      if (logFirst) await room.refresh();
      logFirst ? hermes.fail(0) : hermes.take(0);
      await sent;
      await room.refresh();
      check(shown()).deepEquals(['Morning', 'one']);
      check(key()).equals(before);
    }
  });

  test('one that is refused or gets no answer keeps its place, holds up no '
      'other, and goes again under its id', () async {
    hermes.say('Morning');
    var (room, shown, container) = opens();
    await room.refresh();
    final first = room.send('one');
    final second = room.send('two');
    await pumpEventQueue();
    hermes.fail(0, {'admitted': false, 'detail': 'The room is full.'});
    await check(first).throws<HermesDesktopRpcException>();
    await pumpEventQueue();
    hermes.post(1);
    hermes.take(1);
    await second;
    await room.refresh();
    check(shown()).deepEquals(['Morning', '!one', 'two']);
    check(container.read(hermesRoomProvider('standup')).unsent.single.reason)
        .equals('The room is full.');

    await pumpEventQueue();
    container.dispose();
    (room, shown, container) = opens();
    await pumpEventQueue();
    await room.refresh();
    check(shown()).deepEquals(['Morning', '!one', 'two']);
    final one = container.read(hermesRoomProvider('standup')).unsent.single;
    check(one.reason).equals('The room is full.');

    final again = room.sendAgain(one.id);
    check(shown()).deepEquals(['Morning', 'two', '~one']);
    await pumpEventQueue();
    // No answer: Hermes can have it, and the log says so later.
    hermes.fail(2);
    await check(again).throws<HermesDesktopRpcException>();
    check(shown().where((text) => text == '!one').length).equals(1);
    check(hermes.asked[2].id).equals(hermes.asked[0].id);
    hermes.post(2);
    await room.refresh();
    check(shown()).deepEquals(['Morning', 'two', 'one']);
  });

  test('what was not sent outlasts the page and the app, on its connection '
      'alone, until it is sent or deleted', () async {
    hermes.say('Morning');
    var (room, shown, container) = opens();
    await room.refresh();
    for (final text in ['one', 'two', 'three']) {
      unawaited(room.send(text).then<void>((_) {}, onError: (_) {}));
    }
    await pumpEventQueue();
    // Hermes has the first, but the app ends before it hears of it.
    hermes.post(0);
    container.dispose();

    (room, shown, container) = opens(owner: 'work');
    await room.refresh();
    await pumpEventQueue();
    check(shown()).deepEquals(['Morning', 'one']);
    container.dispose();

    (room, shown, container) = opens();
    await pumpEventQueue();
    await room.refresh();
    check(shown()).deepEquals(['Morning', '!two', '!three', 'one']);
    final [two, three] = container.read(hermesRoomProvider('standup')).unsent;
    await room.dropUnsent(two.id);
    final sent = room.sendAgain(three.id);
    await pumpEventQueue();
    hermes.post(hermes.asked.length - 1);
    hermes.take(hermes.asked.length - 1);
    await sent;
    await room.refresh();
    check(shown()).deepEquals(['Morning', 'one', 'three']);
    await pumpEventQueue();
    container.dispose();

    (room, shown, container) = opens();
    await room.refresh();
    await pumpEventQueue();
    check(shown()).deepEquals(['Morning', 'one', 'three']);
    check(
      jsonEncode(
        (await database.select(database.composerDrafts).get())
            .map((row) => row.content)
            .toList(),
      ),
    ).equals('[]');
  });

  test('one written while another is on its way outlasts the app, too', () async {
    var (room, shown, container) = opens();
    await room.refresh();
    unawaited(room.send('one').then<void>((_) {}, onError: (_) {}));
    await pumpEventQueue();
    check(hermes.texts).deepEquals(['one']);
    unawaited(room.send('two').then<void>((_) {}, onError: (_) {}));
    await pumpEventQueue();
    // Still behind the first, whose answer never came.
    check(hermes.texts).deepEquals(['one']);
    container.dispose();

    (room, shown, container) = opens();
    await pumpEventQueue();
    await room.refresh();
    check(shown()).deepEquals(['!one', '!two']);
  });

  test('what could not be read at first comes with the next read of the '
      'room', () async {
    var (room, shown, container) = opens();
    await room.refresh();
    unawaited(room.send('one').then<void>((_) {}, onError: (_) {}));
    await pumpEventQueue();
    container.dispose();

    reads.failing = 1;
    (room, shown, container) = opens();
    await pumpEventQueue();
    check(reads.failing).equals(0);
    await room.refresh();
    check(shown()).deepEquals(['!one']);
  });

  test('what could not be read is not written over, and is there once it can '
      'be', () async {
    var (room, shown, container) = opens();
    await room.refresh();
    unawaited(room.send('one').then<void>((_) {}, onError: (_) {}));
    await pumpEventQueue();
    container.dispose();

    // As the room opens, as its log is read, and as the next is stored.
    reads.failing = 3;
    (room, shown, container) = opens();
    await pumpEventQueue();
    await room.refresh();
    check(shown()).isEmpty();
    unawaited(room.send('two').then<void>((_) {}, onError: (_) {}));
    await pumpEventQueue();
    check(reads.failing).equals(0);
    check(shown()).deepEquals(['~two']);
    await room.refresh();
    await pumpEventQueue();
    check(shown()).deepEquals(['!one', '~two']);
    container.dispose();

    (room, shown, container) = opens();
    await pumpEventQueue();
    await room.refresh();
    check(shown()).deepEquals(['!one', '!two']);
  });

  test('one stored that makes no sense costs no other', () async {
    var (room, shown, container) = opens();
    await room.refresh();
    for (final text in ['one', 'two']) {
      unawaited(room.send(text).then<void>((_) {}, onError: (_) {}));
    }
    await pumpEventQueue();
    container.dispose();
    final row = await database.select(database.composerDrafts).getSingle();
    final [one, two] = jsonDecode(row.content) as List;
    await (database.update(database.composerDrafts)).write(
      ComposerDraftsCompanion(
        content: Value(
          jsonEncode([
            {...one as Map, 'at': 1 << 62},
            'nothing of ours',
            {...two as Map, 'reason': 7},
          ]),
        ),
      ),
    );

    (room, shown, container) = opens();
    await pumpEventQueue();
    await room.refresh();
    check(shown()).deepEquals(['!two']);
    check(container.read(hermesRoomProvider('standup')).unsent.single.reason)
        .isNull();
  });

  for (final first in [<String>[], ['Morning']]) {
    for (final refusedLate in [false, true]) {
      test('one written before the room was read, which has $first, '
          '${refusedLate ? 'and refused after the next message ' : ''}'
          'stands before what is written later', () async {
        first.forEach(hermes.say);
        final (room, shown, _) = opens();
        final refused = check(room.send('one')).throws<Object>();
        await pumpEventQueue();
        if (!refusedLate) hermes.fail(0);
        await room.refresh();
        hermes.say('Later');
        await room.refresh();
        if (refusedLate) hermes.fail(0);
        await refused;
        check(shown()).deepEquals([...first, '!one', 'Later']);
      });
    }
  }
}
