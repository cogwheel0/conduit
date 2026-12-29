import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/held_for_account.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show libreChatActiveAccountIdProvider;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

typedef _Who = ({String? server, String? user, String? session});

const _Who _wren = (server: 'harbour', user: 'wren', session: 'one');

final _who = NotifierProvider<_WhoNow, _Who>(_WhoNow.new);

final class _WhoNow extends Notifier<_Who> {
  @override
  _Who build() => _wren;

  set now(_Who who) => state = who;
}

/// Whether the saved servers are being read, and still give the last one.
final _serversLoad = NotifierProvider<_Flag, bool>(_Flag.new);

final class _Flag extends Notifier<bool> {
  @override
  bool build() => false;

  set now(bool on) => state = on;
}

/// Whether a LibreChat account is the one in use.
final _libreChat = NotifierProvider<_Flag, bool>(_Flag.new);

final _list = AsyncNotifierProvider<_List, List<String>>(
  _List.new,
  retry: (_, _) => null,
);

/// Read anew whenever [_tick] moves, as a list is by what it depends on.
final _tick = NotifierProvider<_Tick, int>(_Tick.new);

final class _Tick extends Notifier<int> {
  @override
  int build() => 0;

  void move() => state++;
}

final class _List extends AsyncNotifier<List<String>>
    with HeldForAccount<List<String>> {
  final asked = <Completer<List<String>>>[];

  @override
  Future<List<String>> build() {
    startForAccount();
    ref.watch(_tick);
    asked.add(Completer());
    return asked.last.future;
  }

  Future<void> readLate(Future<List<String>> answer) async {
    final still = stillHeldForNow();
    final list = await answer;
    if (still()) state = AsyncData(list);
  }
}

void main() {
  late ProviderContainer container;
  late List<AsyncValue<List<String>>> told;

  setUp(() {
    container = ProviderContainer(
      overrides: [
        primaryAccountKindProvider.overrideWith(
          (ref) => ref.watch(_libreChat)
              ? PrimaryAccountKind.libreChat
              : PrimaryAccountKind.openWebUi,
        ),
        libreChatActiveAccountIdProvider.overrideWithValue('reader'),
        currentUserProvider2.overrideWith((ref) {
          final user = ref.watch(_who).user;
          return user == null
              ? null
              : User(
                  id: user,
                  username: user,
                  email: '$user@example.test',
                  role: 'user',
                );
        }),
        authTokenProvider3.overrideWith((ref) => ref.watch(_who).session),
        activeServerProvider.overrideWith((ref) {
          if (ref.watch(_serversLoad)) return Completer<ServerConfig?>().future;
          final id = ref.watch(_who).server;
          return id == null
              ? null
              : ServerConfig(id: id, name: id, url: 'https://$id.example');
        }),
      ],
    );
    addTearDown(container.dispose);
    told = [];
  });

  _List list() => container.read(_list.notifier);
  AsyncValue<List<String>> now() => container.read(_list);
  void use(_Who who) => container.read(_who.notifier).now = who;

  /// Wren's list is there; what is told of it from now on goes to [told].
  Future<void> read({bool watched = true}) async {
    list().asked.last.complete(['Tide table']);
    await container.read(_list.future);
    if (watched) container.listen(_list, (_, now) => told.add(now));
  }

  for (final watched in [true, false]) {
    group(watched ? 'watched:' : 'read now and then:', () {
      test('the same account again keeps what is shown, while it is read and '
          'when that fails', () async {
        await read(watched: watched);
        // Known better, or renewed: nothing is read for that.
        for (final (what, who) in <(String, _Who)>[
          (
            'a sign-in being checked',
            (server: 'harbour', user: null, session: 'one'),
          ),
          ('and checked', _wren),
          (
            'its server not known for a moment',
            (server: null, user: 'wren', session: 'one'),
          ),
          ('and known again', _wren),
          ('signed in anew', (server: 'harbour', user: 'wren', session: 'two')),
        ]) {
          use(who);
          check(
            because: what,
            now().value,
          ).isNotNull().deepEquals(['Tide table']);
          check(because: what, list().asked).length.equals(1);
        }
        for (final (what, again) in <(String, void Function())>[
          ('pulled to refresh', () => container.invalidate(_list)),
          ('rebuilt', () => container.read(_tick.notifier).move()),
        ]) {
          again();
          check(
            because: what,
            now().value,
          ).isNotNull().deepEquals(['Tide table']);
          list().asked.last.completeError(StateError('offline'));
          await pumpEventQueue();
          check(
            because: what,
            now().value,
          ).isNotNull().deepEquals(['Tide table']);
        }
        check(told.where((state) => !state.hasValue)).isEmpty();
      });

      for (final (what, next) in <(String, _Who)>[
        ('another user', (server: 'harbour', user: 'robin', session: 'two')),
        ('another server', (server: 'quay', user: 'wren', session: 'one')),
        (
          'another user of a server not known yet',
          (server: null, user: 'robin', session: 'two'),
        ),
        ('nobody', (server: 'harbour', user: null, session: null)),
        (
          'somebody whose sign-in is being checked',
          (server: 'harbour', user: null, session: 'two'),
        ),
      ]) {
        test('$what starts from nothing, and gets only its own', () async {
          await read(watched: watched);
          use(next);
          check(now())
            ..has((it) => it.isLoading, 'loading').isTrue()
            ..has((it) => it.hasValue, 'holds').isFalse()
            ..has(
              (it) => it.when(
                data: (_) => 'data',
                error: (_, _) => 'error',
                loading: () => 'loading',
              ),
              'shows',
            ).equals('loading');
          list().asked.last.completeError(StateError('offline'));
          await pumpEventQueue();
          check(now())
            ..has((it) => it.hasValue, 'holds').isFalse()
            ..has((it) => it.error, 'error').isA<StateError>();

          container.invalidate(_list);
          check(now().hasValue).isFalse();
          final answer = container.read(_list.future);
          list().asked.last.complete(['Boat log']);
          check(await answer).deepEquals(['Boat log']);
          check(now())
            ..isA<AsyncData<List<String>>>()
            ..has((it) => it.isLoading, 'loading').isFalse()
            ..has((it) => it.hasError, 'failed').isFalse();
          check(
            {for (final state in told) ...?state.value}
                .difference({'Boat log'}),
          ).isEmpty();
        });
      }
    });
  }

  test('a token that is gone leaves the same account, a renewed one is taken '
      'over, and then nobody is another', () async {
    await read();
    for (final (who, stays) in <(_Who, bool)>[
      ((server: 'harbour', user: 'wren', session: 'renewed'), true),
      ((server: 'harbour', user: null, session: 'renewed'), true),
      ((server: 'harbour', user: 'wren', session: null), true),
      ((server: null, user: null, session: null), false),
    ]) {
      use(who);
      check(because: '$who', now().hasValue).equals(stays);
    }
  });

  for (final (what, named) in [
    ('the saved servers still give the last one', false),
    ('the client names the new one', true),
  ]) {
    test('a switch to the same user id on another server, while $what: '
        'nothing of the last one, and one read', () async {
      await read();
      if (named) {
        container
            .read(apiAuthTokenMirrorProvider.notifier)
            .set('two', account: 'quay');
      } else {
        container.read(_serversLoad.notifier).now = true;
        check(now().hasValue).isTrue();
      }
      use((server: 'harbour', user: 'wren', session: 'two'));
      check(now().hasValue).isFalse();
      check(list().asked).length.equals(2);
      container.read(_serversLoad.notifier).now = false;
      use((server: 'quay', user: 'wren', session: 'two'));
      now();
      check(list().asked).length.equals(2);
    });
  }

  test('a start that learns its account bit by bit reads the list once', () {
    use((server: null, user: null, session: 'one'));
    container.listen(_list, (_, _) {});
    for (final who in <_Who>[
      (server: 'harbour', user: null, session: 'one'),
      _wren,
      (server: 'harbour', user: 'wren', session: 'renewed'),
    ]) {
      use(who);
      now();
    }
    check(list().asked).length.equals(1);
  });

  test('an account whose session the client has before it is known who it is '
      'reads the list once, and signed out it is gone', () async {
    const nobody = (server: null, user: null, session: null);
    final client = container.read(apiAuthTokenMirrorProvider.notifier);
    use(nobody);
    client.set('one', account: 'harbour');
    container.listen(_list, (_, _) {});
    use(_wren);
    now();
    check(list().asked).length.equals(1);
    list().asked.last.complete(['Tide table']);
    await container.read(_list.future);

    client.set(null, account: null);
    use(nobody);
    check(now().hasValue).isFalse();
  });

  for (final (what, known, libreChat) in [
    ('before it is known whose it is goes', false, false),
    ('after that stays', true, false),
    (
      'for a LibreChat account stays, whoever signs in at Open WebUI',
      false,
      true,
    ),
  ]) {
    test('what is held $what as the list is read again', () async {
      container.read(_libreChat.notifier).now = libreChat;
      use((server: null, user: null, session: 'one'));
      container.listen(_list, (_, _) {});
      if (known) use(_wren);
      now();
      list().asked.last.complete([if (known || libreChat) 'Tide table']);
      await container.read(_list.future);
      use(_wren);
      container.read(_tick.notifier).move();
      check(now().hasValue).equals(known || libreChat);
    });
  }

  // Riverpod gives no such state by a constructor, so another version of it
  // may no longer take it as it is.
  test(
    'the state a list starts from is loading, and without a value',
    () async {
      await read();
      use((server: 'harbour', user: 'robin', session: 'two'));
      check(now())
        ..isA<AsyncLoading<List<String>>>()
        ..has((it) => it.isLoading, 'loading').isTrue()
        ..has((it) => it.hasValue, 'holds').isFalse()
        ..has((it) => it.value, 'value').isNull()
        ..has((it) => it.asData, 'data').isNull();
      check(
        now().when(
          data: (_) => 'data',
          error: (_, _) => 'error',
          loading: () => 'loading',
        ),
      ).equals('loading');
    },
  );

  test('whoever waits as the account changes gets the next one\'s', () async {
    await read();
    container.invalidate(_list);
    container.read(_list);
    final waiting = container.read(_list.future);
    use((server: 'harbour', user: 'robin', session: 'two'));
    container.read(_list);
    list().asked.last.complete(['Boat log']);
    check(await waiting).deepEquals(['Boat log']);
  });

  test('an answer that comes for the last account is dropped, and one for '
      'the same is taken', () async {
    await read();
    final late = Completer<List<String>>();
    final reading = list().readLate(late.future);
    use((server: 'harbour', user: 'wren', session: 'renewed'));
    late.complete(['Tide table', 'Boat log']);
    await reading;
    check(now().value).isNotNull().length.equals(2);

    final later = Completer<List<String>>();
    final other = list().readLate(later.future);
    use((server: 'harbour', user: 'robin', session: 'two'));
    container.read(_list);
    later.complete(['Tide table']);
    await other;
    check(now().hasValue).isFalse();
  });
}
