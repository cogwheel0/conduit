import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_read_state.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_seen.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show shownHermesSessionsProvider, shownTemporaryChatsProvider;
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart'
    show AppSettings, appSettingsProvider;
import 'package:fake_async/fake_async.dart';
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

/// The room on screen, read as a test says.
final class _Room extends HermesRoomController {
  _Room() : super('open');

  @override
  HermesRoomView build() => const HermesRoomView();

  void reads(HermesRoom room) => state = HermesRoomView(
    snapshot: HermesRoomState(room: room, context: const HermesRoomContext()),
    loaded: true,
  );
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  const seenKey = 'desktop_hermes_room_seen_v1';
  HermesRoom room(String id, int? latest) =>
      HermesRoom(id: id, name: 'Synthetic $id', latestSeq: latest);

  late NotifierProvider<_InUse, _Gateway> inUse;
  var rooms = <HermesRoom>[];
  setUp(() => rooms = []);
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
        hermesRoomsProvider.overrideWith((ref) async => rooms),
        hermesRoomProvider.overrideWith2((_) => _Room()),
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

    test('reads a session that the person could not mark meanwhile, but '
        'none marked since then', () async {
      for (final again in [false, true]) {
        final gateway = _Gateway({'first': true, 'second': true})
          ..hold = Completer<void>();
        final container = start(gateway);
        await listed(container);
        final running = container
            .read(hermesMarkAllReadProvider.notifier)
            .run();
        await pumpEventQueue();
        final held = gateway.hold!;

        final failing = gateway.hold = Completer<void>();
        gateway.refuses.add('second');
        final failed = check(setUnread(container, 'second', true))
            .throws<StateError>();
        await pumpEventQueue();
        final since = again ? setUnread(container, 'second', true) : null;
        failing.complete();
        await failed;
        gateway.refuses.clear();
        gateway.hold = null;
        await since;
        held.complete();
        check(await running).equals(0);
        check(
          because: 'marked again: $again',
          gateway.unread,
        ).deepEquals({'first': false, 'second': again});
      }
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

    test('reads the rooms first, as far as they were listed', () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({seenKey: '{"dock":4,"pier":9}'}),
      );
      rooms = [room('dock', 7), room('pier', 9), room('new', null)];
      final gateway = _Gateway({'news': true})..hold = Completer<void>();
      final container = start(gateway);
      await container.read(hermesRoomsProvider.future);
      final running = container.read(hermesMarkAllReadProvider.notifier).run();
      await pumpEventQueue();
      check(gateway.marks).length.equals(1);
      check(PreferencesStore.getString(seenKey)).equals('{"dock":7,"pier":9}');
      gateway.hold!.complete();
      check(await running).equals(0);
    });

    test('asks nothing of the gateway when the rooms cannot be kept', () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({seenKey: '{"dock":4}'}),
        writeInterceptor: (_, key, _) async => key == seenKey ? false : null,
      );
      rooms = [room('dock', 7)];
      final gateway = _Gateway({'news': true});
      final container = start(gateway);
      await container.read(hermesRoomsProvider.future);
      await check(container.read(hermesMarkAllReadProvider.notifier).run())
          .throws<HermesRoomMarksNotKept>();
      check(gateway.marks).isEmpty();
      check(container.read(hermesRoomSeenProvider)).deepEquals({'dock': 4});
      check(container.read(hermesMarkAllReadProvider)).isFalse();
    });

    test('marks the chats though nothing can be kept, where no room has '
        'news', () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({seenKey: '{"dock":7}'}),
        writeInterceptor: (_, key, _) async => key == seenKey ? false : null,
      );
      rooms = [room('dock', 7), room('new', null)];
      final gateway = _Gateway({'news': true});
      final container = start(gateway);
      await container.read(hermesRoomsProvider.future);
      check(await container.read(hermesMarkAllReadProvider.notifier).run())
          .equals(0);
      check(gateway.unread).deepEquals({'news': false});
    });

    test('is offered where read state is kept, with something to read', () {
      bool? offer(List<bool?> unread) => hermesMarkAllReadOffer([
        for (final news in unread)
          HermesSessionSummary(id: 'one', title: 'One', unread: news),
      ]);
      check(offer([null, null])).isNull();
      check(offer([null, false])).equals(false);
      check(offer([false, true])).equals(true);

      bool? roomOffer(int latest) => hermesMarkAllReadOffer(
        const [],
        rooms: [room('dock', latest)],
        seen: const {'dock': 4},
      );
      check(roomOffer(4)).equals(false);
      check(roomOffer(5)).equals(true);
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

  group('a mark shows before the gateway has answered', () {
    Map<String, bool?> shown(ProviderContainer container, _Gateway gateway) => {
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
    };

    test('also over a list read meanwhile, and no longer once it is '
        'refused', () async {
      for (final unread in [false, true]) {
        final gateway = _Gateway(
          {'one': !unread, 'old': !unread},
          archived: {'old'},
        )
          ..hold = Completer<void>()
          ..refuses.add('old');
        final container = start(gateway);
        await listed(container);
        var told = 0;
        container.listen(hermesSessionsShownOtherwiseProvider, (_, _) => told++);
        final kept = setUnread(container, 'one', unread);
        final refused = check(setUnread(container, 'old', unread))
            .throws<StateError>();
        await pumpEventQueue();
        check(shown(container, gateway))
            .deepEquals({'one': unread, 'old': unread});
        check(told).equals(2);
        container.invalidate(hermesSessionsProvider);
        await container.read(hermesSessionsProvider.future);
        check(shown(container, gateway))
            .deepEquals({'one': unread, 'old': unread});

        gateway.hold!.complete();
        await kept;
        await refused;
        check(shown(container, gateway))
            .deepEquals({'one': unread, 'old': !unread});
        check(told).equals(3);
      }
    });

    test('the last of several stands, whichever is refused', () async {
      final gateway = _Gateway({'one': false})
        ..hold = Completer<void>()
        ..refuses.add('one');
      final container = start(gateway);
      await listed(container);
      final first = check(setUnread(container, 'one', true))
          .throws<StateError>();
      final second = check(setUnread(container, 'one', false))
          .throws<StateError>();
      final third = setUnread(container, 'one', true);
      await pumpEventQueue();
      check(shown(container, gateway)).deepEquals({'one': true});
      gateway.hold!.complete();
      await first;
      await second;
      gateway.refuses.clear();
      await third;
      check(shown(container, gateway)).deepEquals({'one': true});
      check(gateway.unread).deepEquals({'one': true});
    });

    test('of a session on screen, and it is not read again for that', () async {
      final gateway = _Gateway({'open': false})..hold = Completer<void>();
      final container = start(gateway)
        ..listen(hermesShownSessionsReadProvider, (_, _) {});
      await listed(container);
      container.read(shownHermesSessionsProvider.notifier).show('page', 'open');
      final marking = setUnread(container, 'open', true);
      await pumpEventQueue();
      check(shown(container, gateway)).deepEquals({'open': true});
      gateway.hold!.complete();
      await marking;
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('open', true)]);
      check(shown(container, gateway)).deepEquals({'open': true});
    });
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

    test('shown again while its mark of unread is on its way, is '
        'read', () async {
      final gateway = _Gateway({'open': false});
      final container = start(gateway)
        ..listen(hermesShownSessionsReadProvider, (_, _) {});
      await listed(container);
      final shown = container.read(shownHermesSessionsProvider.notifier)
        ..show('page', 'open');
      final held = gateway.hold = Completer<void>();
      final marking = setUnread(container, 'open', true);
      await pumpEventQueue();
      shown
        ..show('page', null)
        ..show('page', 'open');
      gateway.hold = null;
      held.complete();
      await marking;
      await pumpEventQueue();
      check(gateway.marks).deepEquals([('open', true), ('open', false)]);
      check(await listed(container)).deepEquals({'open': false});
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

  group('what was seen of a room', () {
    bool unread(ProviderContainer container, HermesRoom room) =>
        hermesRoomShowsUnread(
          room,
          container.read(hermesRoomSeenProvider),
          shown: container.read(hermesOpenRoomProvider) == room.id,
        );

    test('is what the Mac app kept before, and stays across a start', () {
      fakeAsync((async) {
        PreferencesStore.debugOverride(
          InMemoryKeyValueStore({seenKey: '{"dock": 4, "pier": 9}'}),
        );
        final first = start(_Gateway({}));
        check(unread(first, room('dock', 7))).isTrue();
        check(unread(first, room('pier', 9))).isFalse();
        first.read(hermesRoomSeenProvider.notifier).shown('dock', 7);
        async.elapse(const Duration(seconds: 1));
        first.dispose();

        final second = start(_Gateway({}));
        check(unread(second, room('dock', 7))).isFalse();
        check(unread(second, room('dock', 8))).isTrue();
      });
    });

    test('comes by itself while the rooms are on screen, with the app in '
        'front', () {
      fakeAsync((async) {
        final lifecycle = FakeAppLifecycle();
        var reads = 0;
        final container = ProviderContainer(
          overrides: [
            appLifecycleProvider.overrideWithValue(lifecycle),
            hermesRoomsProvider.overrideWith((ref) async {
              reads++;
              return [room('dock', reads)];
            }),
          ],
        );
        int after(Duration time) {
          final before = reads;
          async.elapse(time);
          return reads - before;
        }

        final screen = container.listen(hermesRoomsOnScreenProvider, (_, _) {});
        check(because: 'no rooms are asked for', after(kHermesRoomListInterval))
            .equals(0);
        container.listen(hermesRoomsProvider, (_, _) {});
        check(after(kHermesRoomListInterval * 2)).equals(2);

        lifecycle.emit(AppLifecyclePhase.paused);
        check(because: 'in the background', after(kHermesRoomListInterval * 3))
            .equals(0);
        lifecycle.emit(AppLifecyclePhase.resumed);
        check(because: 'at once in front', after(Duration.zero)).equals(1);

        screen.close();
        async.flushMicrotasks();
        check(because: 'not on screen', after(kHermesRoomListInterval * 3))
            .equals(0);
        container.listen(hermesRoomsOnScreenProvider, (_, _) {});
        check(because: 'on screen again', after(Duration.zero)).equals(1);
        container.dispose();
        async.flushMicrotasks();
      });
    });

    test('begins where a room is first listed, and follows the one on '
        'screen', () async {
      rooms = [room('open', 4), room('dock', 2)];
      final container = start(_Gateway({}))
        ..listen(hermesOnScreenReadProvider, (_, _) {})
        ..listen(hermesRoomsProvider, (_, _) {});
      Future<void> list(List<HermesRoom> now) async {
        rooms = now;
        container.invalidate(hermesRoomsProvider);
        await container.read(hermesRoomsProvider.future);
        await pumpEventQueue();
      }

      await list(rooms);
      check(unread(container, room('open', 4))).isFalse();
      await list([room('open', 6), room('dock', 3)]);
      check([for (final it in rooms) unread(container, it)])
          .deepEquals([true, true]);

      container.read(hermesOpenRoomProvider.notifier).set('open');
      await pumpEventQueue();
      (container.read(hermesRoomProvider('open').notifier) as _Room).reads(
        room('open', 6),
      );
      await pumpEventQueue();
      container.read(hermesOpenRoomProvider.notifier).clear('open');
      check([for (final it in rooms) unread(container, it)])
          .deepEquals([false, true]);
    });
  });
}
