import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_read_state.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show shownHermesSessionsProvider, shownTemporaryChatsProvider;
import 'package:conduit_core/services/settings_service.dart'
    show AppSettings, appSettingsProvider;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A gateway that keeps read state: [unread] by session id. The archived
/// ones are in [archived].
final class _Gateway extends HermesApiService {
  _Gateway(this.unread, {this.archived = const {}})
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'synthetic-key',
          connectionId: 'synthetic-connection',
        ),
      );

  final Map<String, bool?> unread;
  final Set<String> archived;

  /// Runs of scheduled jobs, which this gateway lists whatever is asked.
  final scheduled = <String>{};

  /// Sessions that no list has any more.
  final unlisted = <String>{};

  bool listsFail = false;
  final refuses = <String>{};

  /// Each mark asked for.
  final marks = <(String, bool)>[];

  /// While set, a mark waits for it.
  Completer<void>? hold;

  List<Map<String, dynamic>> _rows(bool Function(String id) which) => [
    for (final MapEntry(key: id, value: news) in unread.entries)
      if (which(id) && !unlisted.contains(id)) _row(id, news),
  ];

  Map<String, dynamic> _row(String id, bool? news) => {
    'id': id,
    'title': 'Synthetic $id',
    'archived': archived.contains(id),
    if (scheduled.contains(id)) 'source': 'cron',
    'unread': ?news,
  };

  @override
  Future<Map<String, dynamic>?> getSession(String id) async =>
      unread.containsKey(id) ? _row(id, unread[id]) : null;

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => listsFail
      ? throw StateError('synthetic failure')
      : _rows((id) => !archived.contains(id));

  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() async => listsFail
      ? throw StateError('synthetic failure')
      : _rows(archived.contains);

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async {
    marks.add((id, unread!));
    await hold?.future;
    if (refuses.contains(id)) throw StateError('synthetic refusal');
    this.unread[id] = unread;
  }
}

final class _InUse extends Notifier<_Gateway> {
  _InUse(this.first);

  final _Gateway first;

  @override
  _Gateway build() => first;

  void use(_Gateway gateway) => state = gateway;
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  late NotifierProvider<_InUse, _Gateway> inUse;
  ProviderContainer start(
    _Gateway gateway, {
    bool showScheduled = true,
    ({String chatId, String sessionId})? asking,
  }) {
    inUse = NotifierProvider(() => _InUse(gateway));
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(inUse)),
        if (asking != null)
          openTemporaryChatHermesSessionProvider.overrideWithValue(asking),
        appSettingsProvider.overrideWithValue(
          AppSettings(hermesShowScheduledSessions: showScheduled),
        ),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(hermesSessionsProvider, (_, _) {})
      ..listen(hermesArchivedSessionsProvider, (_, _) {});
    return container;
  }

  Future<Map<String, bool?>> listed(ProviderContainer container) async => {
    for (final session in [
      ...await container.read(hermesSessionsProvider.future),
      ...await container.read(hermesArchivedSessionsProvider.future),
    ])
      session.id: session.unread,
  };

  Future<void> setUnread(
    ProviderContainer container,
    String id,
    bool unread,
  ) async {
    final session = [
      ...await container.read(hermesSessionsProvider.future),
      ...await container.read(hermesArchivedSessionsProvider.future),
    ].singleWhere((session) => session.id == id);
    await container
        .read(hermesSessionsProvider.notifier)
        .setUnread(session, unread);
  }

  group('Mark All as Read', () {
    test('leaves a session as the person marked it meanwhile', () async {
      final gateway = _Gateway({'first': true, 'second': true})
        ..hold = Completer<void>();
      final container = start(gateway);
      await listed(container);
      final running = container.read(hermesMarkAllReadProvider.notifier).run();
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('first', false)]);

      final held = gateway.hold!;
      gateway.hold = null;
      await setUnread(container, 'second', false);
      await setUnread(container, 'second', true);
      held.complete();
      check(await running).equals(0);
      check(gateway.marks)
          .deepEquals([('first', false), ('second', false), ('second', true)]);
      check(await listed(container))
          .deepEquals({'first': false, 'second': true});
    });

    test('reads a session whose mark of unread was still on its way', () async {
      final gateway = _Gateway({'one': false})..hold = Completer<void>();
      final container = start(gateway);
      await listed(container);
      final marking = setUnread(container, 'one', true);
      await pumpEventQueue();
      final running = container.read(hermesMarkAllReadProvider.notifier).run();
      await pumpEventQueue();
      gateway.hold!.complete();
      await marking;
      check(await running).equals(0);
      check(gateway.marks).deepEquals([('one', true), ('one', false)]);
    });

    test('ends also when it may not go on', () async {
      final gateway = _Gateway({'one': true, 'two': true})
        ..hold = Completer<void>();
      final container = start(gateway);
      await listed(container);
      final marking = container.read(hermesMarkAllReadProvider.notifier);
      final running = marking.run();
      await pumpEventQueue();
      final config = container.read(hermesConfigProvider.notifier);
      await config.blockMutationsForAppDataClear();
      final stopped = check(running).throws<StateError>();
      gateway.hold!.complete();
      await stopped;
      config.resumeMutationsAfterAppDataClearAbort();

      check(container.read(hermesMarkAllReadProvider)).isFalse();
      check(await marking.run()).equals(0);
      check(gateway.unread).deepEquals({'one': false, 'two': false});
    });

    for (final showScheduled in [false, true]) {
      test('${showScheduled ? 'reads' : 'leaves'} scheduled runs where the '
          'lists ${showScheduled ? 'show' : 'hide'} them', () async {
        final gateway = _Gateway(
          {'chat': true, 'run': true, 'old-run': true},
          archived: {'old-run'},
        )..scheduled.addAll({'run', 'old-run'});
        final container = start(gateway, showScheduled: showScheduled);
        await listed(container);
        check(await container.read(hermesMarkAllReadProvider.notifier).run())
            .equals(0);
        check(gateway.unread).deepEquals({
          'chat': false,
          'run': !showScheduled,
          'old-run': !showScheduled,
        });
      });
    }

    test('what it marked stays marked where the lists cannot be read '
        'again', () async {
      final gateway = _Gateway({'one': true, 'old': true}, archived: {'old'})
        ..hold = Completer<void>();
      final container = start(gateway);
      await listed(container);
      final running = container.read(hermesMarkAllReadProvider.notifier).run();
      await pumpEventQueue();
      gateway
        ..listsFail = true
        ..hold!.complete();
      check(await running).equals(0);
      check({
        for (final (provider, archived) in [
          (hermesSessionsProvider, false),
          (hermesArchivedSessionsProvider, true),
        ])
          for (final row in hermesSessionRowsOf(
            gateway,
            container.read(provider),
            archived: archived,
          ))
            row.id: row.unread,
      }).deepEquals({'one': false, 'old': false});
    });

    test('reads every session with news, archived ones too, and says how '
        'many the gateway would not', () async {
      final gateway = _Gateway(
        {'news': true, 'read': false, 'kept': true, 'old': true},
        archived: {'old'},
      )..refuses.add('kept');
      final container = start(gateway);
      await listed(container);

      check(await container.read(hermesMarkAllReadProvider.notifier).run())
          .equals(1);
      check(gateway.marks.toSet())
          .deepEquals({('news', false), ('kept', false), ('old', false)});
      check(
        await listed(container),
      ).deepEquals({'news': false, 'read': false, 'kept': true, 'old': false});
      check(container.read(hermesMarkAllReadProvider)).isFalse();
    });

    test('runs one at a time, and stops when another connection comes into '
        'use', () async {
      final gateway = _Gateway({'one': true, 'two': true})
        ..hold = Completer<void>();
      final container = start(gateway);
      await listed(container);
      final marking = container.read(hermesMarkAllReadProvider.notifier);
      final running = marking.run();
      await pumpEventQueue();
      check(container.read(hermesMarkAllReadProvider)).isTrue();
      check(await marking.run()).equals(0);
      check(gateway.marks).length.equals(1);

      final other = _Gateway({'one': true, 'two': true});
      container.read(inUse.notifier).use(other);
      gateway.hold!.complete();
      await check(running).throws<StateError>();
      check(gateway.marks).length.equals(1);
      check(other.marks).isEmpty();
      check(container.read(hermesMarkAllReadProvider)).isFalse();
    });

    test('is offered where read state is kept, with something to read', () {
      bool? offer(List<bool?> unread) => hermesMarkAllReadOffer([
        for (final news in unread)
          HermesSessionSummary(id: 'one', title: 'One', unread: news),
      ]);
      check(offer([null, null])).isNull();
      check(offer([null, false])).equals(false);
      check(offer([false, true])).equals(true);
    });
  });

  test('marks made while the list is read again are kept, on it '
      'too', () async {
    final gateway = _Gateway({'one': false})..hold = Completer<void>();
    final container = start(gateway);
    await listed(container);
    final marks = [
      setUnread(container, 'one', true),
      setUnread(container, 'one', false),
      setUnread(container, 'one', true),
    ];
    await pumpEventQueue();
    container.invalidate(hermesSessionsProvider);
    await listed(container);
    gateway.hold!.complete();
    await Future.wait(marks);
    check(gateway.marks)
        .deepEquals([('one', true), ('one', false), ('one', true)]);
    check(container.read(hermesSessionsProvider).value!.single.unread)
        .equals(true);
  });

  test('a mark that lands as another connection comes into use is '
      'made', () async {
    final gateway = _Gateway({'one': true})..hold = Completer<void>();
    final container = start(gateway);
    await listed(container);
    final marking = setUnread(container, 'one', false);
    await pumpEventQueue();
    container.read(inUse.notifier).use(_Gateway({'one': true}));
    check(await listed(container)).deepEquals({'one': true});
    container.read(hermesReadMarksProvider);
    gateway.hold!.complete();
    await marking;
    check(gateway.unread).deepEquals({'one': false});
    check(await listed(container)).deepEquals({'one': true});
  });

  group('a session on screen', () {
    test('is read as it is shown, and as a reply lands in it', () async {
      final gateway = _Gateway({'open': true, 'other': true});
      final container = start(gateway)
        ..listen(hermesShownSessionsReadProvider, (_, _) {});
      await listed(container);
      await pumpEventQueue();
      check(gateway.marks).isEmpty();

      container.read(shownHermesSessionsProvider.notifier).show('page', 'open');
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('open', false)]);

      // A reply landed, and the list is read again.
      gateway.unread['open'] = true;
      container.invalidate(hermesSessionsProvider);
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('open', false), ('open', false)]);
      check(await listed(container)).deepEquals({'open': false, 'other': true});
    });

    test('is read in the temporary chat that asks in it, too', () async {
      final gateway = _Gateway({'asked': true, 'other': true});
      final container = start(
        gateway,
        asking: (chatId: 'local:tides', sessionId: 'asked'),
      )..listen(hermesShownSessionsReadProvider, (_, _) {});
      final shown = container.read(shownTemporaryChatsProvider.notifier)
        ..show('page', 'local:kiln');
      await listed(container);
      await pumpEventQueue();
      check(gateway.marks).isEmpty();
      shown.show('page', 'local:tides');
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('asked', false)]);
    });

    test('keeps a mark of unread until it is shown again', () async {
      final gateway = _Gateway({'open': false});
      final container = start(gateway)
        ..listen(hermesShownSessionsReadProvider, (_, _) {});
      final shown = container.read(shownHermesSessionsProvider.notifier)
        ..show('page', 'open');
      final session = (await container.read(hermesSessionsProvider.future))
          .single;
      await container
          .read(hermesSessionsProvider.notifier)
          .setUnread(session, true);
      container.invalidate(hermesSessionsProvider);
      await pumpEventQueue();
      check(await listed(container)).deepEquals({'open': true});

      shown
        ..show('page', null)
        ..show('page', 'open');
      await pumpEventQueue();
      check(await listed(container)).deepEquals({'open': false});
    });

    test('marked unread while its reading is on its way, stays '
        'unread', () async {
      final gateway = _Gateway({'open': true})..hold = Completer<void>();
      final container = start(gateway)
        ..listen(hermesShownSessionsReadProvider, (_, _) {});
      await listed(container);
      container.read(shownHermesSessionsProvider.notifier).show('page', 'open');
      await pumpEventQueue();
      final marking = setUnread(container, 'open', true);
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('open', false)]);
      gateway.hold!.complete();
      await marking;
      container.invalidate(hermesSessionsProvider);
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('open', false), ('open', true)]);
      check(await listed(container)).deepEquals({'open': true});
    });

    test('is read again on a reply once the person marked it read, or could '
        'not mark it unread', () async {
      for (final refused in [false, true]) {
        final gateway = _Gateway({'open': false});
        final container = start(gateway)
          ..listen(hermesShownSessionsReadProvider, (_, _) {});
        await listed(container);
        container
            .read(shownHermesSessionsProvider.notifier)
            .show('page', 'open');
        if (refused) {
          gateway.refuses.add('open');
          await check(setUnread(container, 'open', true)).throws<StateError>();
          gateway.refuses.clear();
        } else {
          await setUnread(container, 'open', true);
          await setUnread(container, 'open', false);
        }
        gateway.unread['open'] = true;
        container.invalidate(hermesSessionsProvider);
        await pumpEventQueue();
        check(
          because: 'refused: $refused',
          gateway.unread['open'],
        ).equals(false);
      }
    });

    test('is read as the archived list brings the reply', () async {
      final gateway = _Gateway({'old': false}, archived: {'old'});
      final container = start(gateway)
        ..listen(hermesShownSessionsReadProvider, (_, _) {});
      await listed(container);
      container.read(shownHermesSessionsProvider.notifier).show('page', 'old');
      await pumpEventQueue();
      check(gateway.marks).isEmpty();
      gateway.unread['old'] = true;
      container.invalidate(hermesArchivedSessionsProvider);
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('old', false)]);
    });

    test('is read though no list has it', () async {
      final gateway = _Gateway({'found': true, 'read': false})
        ..unlisted.addAll({'found', 'read'});
      final container = start(gateway)
        ..listen(hermesShownSessionsReadProvider, (_, _) {});
      await listed(container);
      container.read(shownHermesSessionsProvider.notifier)
        ..show('page', 'found')
        ..show('other', 'read')
        ..show('gone', 'gone');
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('found', false)]);
    });

    test('is not asked for ever where the gateway will not mark it', () async {
      final gateway = _Gateway({'open': true})..refuses.add('open');
      final container = start(gateway)
        ..listen(hermesShownSessionsReadProvider, (_, _) {});
      await listed(container);
      container.read(shownHermesSessionsProvider.notifier).show('page', 'open');
      for (var read = 0; read < 3; read++) {
        container.invalidate(hermesSessionsProvider);
        await pumpEventQueue();
      }
      check(gateway.marks).length.equals(1);
    });
  });
}
