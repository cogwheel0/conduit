import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_read_state.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show shownHermesSessionsProvider;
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
        ),
      );

  final Map<String, bool?> unread;
  final Set<String> archived;
  final refuses = <String>{};

  /// Each mark asked for.
  final marks = <(String, bool)>[];

  /// While set, a mark waits for it.
  Completer<void>? hold;

  List<Map<String, dynamic>> _rows(bool Function(String id) which) => [
    for (final MapEntry(key: id, value: news) in unread.entries)
      if (which(id))
        {
          'id': id,
          'title': 'Synthetic $id',
          'archived': archived.contains(id),
          'unread': ?news,
        },
  ];

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => _rows((id) => !archived.contains(id));

  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() async =>
      _rows(archived.contains);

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
  ProviderContainer start(_Gateway gateway) {
    inUse = NotifierProvider(() => _InUse(gateway));
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(inUse)),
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

  group('Mark All as Read', () {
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
