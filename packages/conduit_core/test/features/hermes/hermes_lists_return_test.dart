import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_lists_return.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDashboardSignInExpired;
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The lists of a gateway whose answers the test gives, each read by hand.
class _Lists {
  _Lists() {
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesSessionsProvider.overrideWith(() => _Sessions(this)),
        hermesArchivedSessionsProvider.overrideWith(
          (ref) => _read<List<HermesSessionSummary>>('archived', const []),
        ),
        hermesBotsProvider.overrideWith((ref) => _read('bots', const [])),
        hermesRoomCapabilitiesProvider.overrideWith(
          (ref) => _read<HermesRoomCapabilities?>('capabilities', null),
        ),
        hermesRoomsProvider.overrideWith(
          (ref) => _read<List<HermesRoom>>('rooms', const []),
        ),
      ],
    );
    drawn();
  }

  final _drawn = <ProviderSubscription<Object?>>[];

  /// The tab draws them from here on.
  void drawn() => _drawn.addAll([
    container.listen(hermesListsReturningProvider, (_, _) {}),
    for (final list in _named.values) container.listen(list, (_, _) => _note()),
  ]);

  /// Another tab is open, or the sidebar is closed.
  void left() {
    for (final one in _drawn) {
      one.close();
    }
    _drawn.clear();
  }

  static final _named = <String, HermesListProvider>{
    'sessions': hermesSessionsProvider,
    'archived': hermesArchivedSessionsProvider,
    'bots': hermesBotsProvider,
    'capabilities': hermesRoomCapabilitiesProvider,
    'rooms': hermesRoomsProvider,
  };

  late final ProviderContainer container;
  final out = <String, Completer<void>>{};
  final reads = <String>[];

  /// Each failure told since it was last emptied.
  final everTold = <String>{};

  Future<T> _read<T>(String name, T value) async {
    reads.add(name);
    await (out[name] = Completer<void>()).future;
    return value;
  }

  Set<String> get told => {
    for (final MapEntry(key: name, value: list) in _named.entries)
      if (container.read(list).hasError &&
          !container.read(hermesListsReturningProvider).contains(list))
        name,
  };

  /// What a frame after this would show.
  void _note() => scheduleMicrotask(() => everTold.addAll(told));

  void again(String name) => container.invalidate(_named[name]!);

  void fail(String name, FakeAsync async, [Object? error]) {
    out.remove(name)!.completeError(error ?? Exception('away'));
    async.flushMicrotasks();
    async.elapse(Duration.zero);
  }

  void answer(String name, FakeAsync async) {
    out.remove(name)!.complete();
    async.flushMicrotasks();
    async.elapse(Duration.zero);
  }

  /// The gateway is away: nothing could be read.
  void away(FakeAsync async) {
    async.elapse(Duration.zero);
    for (final name in _named.keys) {
      fail(name, async);
    }
    check(told).deepEquals(_named.keys.toSet());
    reads.clear();
    everTold.clear();
  }
}

class _Sessions extends HermesSessionsController {
  _Sessions(this.lists);

  final _Lists lists;

  @override
  Future<List<HermesSessionSummary>> build() =>
      lists._read('sessions', const []);
}

void main() {
  void inTime(String name, void Function(FakeAsync async, _Lists lists) body) =>
      test(name, () {
        fakeAsync((async) {
          final lists = _Lists();
          body(async, lists);
          lists.container.dispose();
          async.flushMicrotasks();
        });
      });

  for (final first in ['sessions', 'rooms']) {
    inTime('with $first read again after an outage, the others are read at '
        'once and their old failure is not told', (async, lists) {
      lists.away(async);
      final others = {..._Lists._named.keys}..remove(first);

      lists.again(first);
      async.elapse(Duration.zero);
      lists.everTold.clear();
      lists.answer(first, async);
      check(lists.reads).unorderedEquals([first, ...others]);
      check(lists.told).isEmpty();
      for (final name in others) {
        lists.answer(name, async);
      }
      check(lists.everTold).isEmpty();
      check(lists.reads.length).equals(_Lists._named.length);
    });
  }

  inTime('a list whose read was out as the gateway came back has another one', (
    async,
    lists,
  ) {
    lists.away(async);
    lists
      ..again('rooms')
      ..again('sessions');
    async.elapse(Duration.zero);
    lists.answer('sessions', async);
    check(lists.reads.where((name) => name == 'rooms').length).equals(1);
    lists.everTold.clear();
    lists.fail('rooms', async);
    check(lists.reads.where((name) => name == 'rooms').length).equals(2);
    lists.answer('rooms', async);
    check(lists.everTold).isEmpty();
  });

  inTime('a list that goes on failing is told, and read no more by itself', (
    async,
    lists,
  ) {
    lists.away(async);
    lists.again('sessions');
    async.elapse(Duration.zero);
    lists
      ..answer('sessions', async)
      ..fail('rooms', async);
    check(lists.told).isEmpty();
    lists.fail('rooms', async);
    check(lists.told).deepEquals({'rooms'});
    check(lists.out).not((it) => it.containsKey('rooms'));
    // Read later, it is told until it has been read.
    lists.again('rooms');
    async.elapse(Duration.zero);
    check(lists.told).deepEquals({'rooms'});
    lists.fail('rooms', async);
    check(lists.told).deepEquals({'rooms'});
  });

  inTime('an ended sign-in is told at once', (async, lists) {
    lists.away(async);
    lists.again('sessions');
    async.elapse(Duration.zero);
    lists
      ..answer('sessions', async)
      ..fail(
        'rooms',
        async,
        HermesDashboardSignInExpired(401, signedOut: true),
      );
    check(lists.told).deepEquals({'rooms'});
  });

  inTime('a sign-in that had ended before the gateway came back stays told '
      'while it is read again', (async, lists) {
    lists.away(async);
    lists.again('rooms');
    async.elapse(Duration.zero);
    lists.fail(
      'rooms',
      async,
      HermesDashboardSignInExpired(401, signedOut: true),
    );
    lists.again('sessions');
    async.elapse(Duration.zero);
    lists.answer('sessions', async);
    check(lists.told).deepEquals({'rooms'});
    check(lists.out.keys).contains('rooms');
    lists.answer('rooms', async);
    check(lists.told).isEmpty();
  });

  inTime('a gateway that came back while the lists were not drawn has what '
      'failed read without a word as they are', (async, lists) {
    lists
      ..away(async)
      ..left();
    async.elapse(const Duration(minutes: 1));
    // Something else asks for the conversations.
    lists.again('sessions');
    final sessions = lists.container.listen(hermesSessionsProvider, (_, _) {});
    async.elapse(Duration.zero);
    lists.answer('sessions', async);
    sessions.close();
    async.elapse(const Duration(minutes: 1));
    lists.reads.clear();
    lists.everTold.clear();

    lists.drawn();
    check(lists.told).isEmpty();
    async.elapse(Duration.zero);
    check(lists.told).isEmpty();
    check(
      lists.reads,
    ).unorderedEquals({..._Lists._named.keys}..remove('sessions'));
    for (final name in {...lists.out.keys}) {
      lists.answer(name, async);
    }
    check(lists.everTold).isEmpty();
  });

  for (final first in ['rooms', 'bots', 'archived', 'capabilities']) {
    for (final away in [true, false]) {
      inTime('$first failing first has the chats read at once, and is told '
          '${away ? 'by them alone, as the gateway is away' : 'where they can be read'}',
          (async, lists) {
        async.elapse(Duration.zero);
        for (final name in _Lists._named.keys) {
          lists.answer(name, async);
        }
        lists.reads.clear();
        lists.again(first);
        async.elapse(Duration.zero);
        lists.fail(first, async);
        check(lists.reads).deepEquals([first, 'sessions']);
        check(lists.told).isEmpty();
        // Read again meanwhile, as the rooms are on a timer.
        lists.again(first);
        async.elapse(const Duration(seconds: 20));
        lists.fail(first, async);
        check(lists.everTold).isEmpty();
        lists.reads.removeLast();
        if (!away) {
          lists.answer('sessions', async);
          check(lists.told).deepEquals({first});
          // It goes on failing: the chats aren't asked for that again.
          lists.again(first);
          async.elapse(Duration.zero);
          lists.fail(first, async);
          check(lists.told).deepEquals({first});
          check(lists.reads).deepEquals([first, 'sessions', first]);
          return;
        }
        lists.fail('sessions', async);
        check(lists.told).deepEquals({first, 'sessions'});
        // Each is read at once as the gateway is back.
        lists
          ..again('sessions')
          ..everTold.clear();
        async.elapse(Duration.zero);
        lists
          ..everTold.clear()
          ..answer('sessions', async)
          ..answer(first, async);
        check(lists.everTold).isEmpty();
      });
    }
  }

  inTime('a sign-in that ends is told without asking the chats', (
    async,
    lists,
  ) {
    async.elapse(Duration.zero);
    for (final name in _Lists._named.keys) {
      lists.answer(name, async);
    }
    lists.reads.clear();
    lists.again('rooms');
    async.elapse(Duration.zero);
    lists.fail(
      'rooms',
      async,
      HermesDashboardSignInExpired(401, signedOut: true),
    );
    check(lists.told).deepEquals({'rooms'});
    check(lists.reads).deepEquals(['rooms']);
  });
}
