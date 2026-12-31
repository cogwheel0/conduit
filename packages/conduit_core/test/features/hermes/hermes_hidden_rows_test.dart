import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/testing.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The chats of Settings > Hidden Chats, from the press on Show on.
void main() {
  const rows = [
    HermesSessionSummary(id: 'one', title: 'Kelp', hidden: true),
    HermesSessionSummary(id: 'two', title: 'Moss', hidden: true),
    HermesSessionSummary(id: 'three', title: 'Reed', hidden: true),
  ];
  late HidingHermesGateway gateway;
  late HermesSessionsController sessions;
  late ProviderContainer container;

  /// The gateway's word on each change, in the order they are asked for.
  late List<Completer<bool>> words;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    gateway = HidingHermesGateway('home');
    for (final row in rows) {
      await gateway.hides(row);
    }
    words = [for (var i = 0; i < 2; i++) Completer<bool>()];
    var asked = 0;
    gateway.takes = (_) => words[asked++].future;
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(gateway)],
    );
    addTearDown(container.dispose);
    sessions = container.read(hermesSessionsProvider.notifier);
  });

  List<String> hidden([List<HermesSessionSummary> read = rows]) => [
    for (final row in hermesHiddenRowsAsAsked(gateway, read)) row.id,
  ];

  for (final archived in [false, true]) {
    test('one ${archived ? 'that is archived as well ' : ''}leaves with the '
        'press, and is back in its place if refused', () async {
      final read = [
        for (final row in rows)
          row.copyWith(archived: archived && row.id == 'two'),
      ];
      if (archived) await gateway.hides(read[1]);
      check(hidden(read)).deepEquals(['one', 'two', 'three']);
      final shown = sessions.setHidden(read[1], false);
      check(hidden(read)).deepEquals(['one', 'three']);
      words[0].complete(false);
      await check(shown).throws<StateError>();
      check(hidden(read)).deepEquals(['one', 'two', 'three']);
      // Also for the page opened again, which reads them anew.
      final anew = await container.read(hermesHiddenSessionsProvider.future);
      check(anew.map((row) => row.id)).unorderedEquals(['one', 'two', 'three']);
    });
  }

  test('one that is taken stays gone before the list is read again', () async {
    final shown = sessions.setHidden(rows[1], false);
    words[0].complete(true);
    await shown;
    check(hidden()).deepEquals(['one', 'three']);
  });

  test('a rename still on its way brings no shown one back', () async {
    final renaming = gateway.renaming = Completer<void>();
    final renamed = sessions.rename('two', 'Peat');
    final shown = sessions.setHidden(rows[1], false);
    words[0].complete(true);
    await shown;
    check(hidden()).deepEquals(['one', 'three']);
    renaming.complete();
    await renamed;
    check(hidden()).deepEquals(['one', 'three']);
  });

  test(
    'of two presses the newest counts, whatever is said of the first',
    () async {
      final shown = sessions.setHidden(rows[1], false);
      final again = sessions.setHidden(rows[1], true);
      check(hidden()).deepEquals(['one', 'two', 'three']);
      words[0].complete(true);
      await shown;
      check(hidden()).deepEquals(['one', 'two', 'three']);
      words[1].complete(true);
      await again;
      check(hidden()).deepEquals(['one', 'two', 'three']);
      check(gateway.changes)
          .deepEquals([(id: 'two', hidden: false), (id: 'two', hidden: true)]);
    },
  );
}
