@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _chat = 'local:hermes_stored-1';

/// `hermes.work.unwatch` that reaches the services while the chat's watch is
/// still opening (its scope being held): the window it names is not left
/// watching once the opening ends, and a newer watch of the same chat from
/// the same window is kept.
void main() {
  late ProviderContainer container;
  late HermesCardsService cards;
  late Completer<ProviderContainer> opening;
  late int holds;
  late int releases;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    container = ProviderContainer(
      overrides: [hermesApiServiceProvider.overrideWith((ref) => null)],
    );
    addTearDown(container.dispose);
    holds = 0;
    releases = 0;
    opening = Completer<ProviderContainer>();
    cards = HermesCardsService(
      container,
      EventBus(),
      hold: (_) {
        holds++;
        return opening.future;
      },
      release: (_) => releases++,
    );
    addTearDown(cards.dispose);
  });

  test(
    'a watch unwatched while it opens is let go once it has opened',
    () async {
      final watching = cards.watch(
        'page',
        const HermesWorkWatch(chatId: _chat),
      );
      expect(cards.unwatch('page', _chat).ok, isFalse);
      opening.complete(container);
      await watching;

      expect(releases, holds, reason: 'the scope the opening held is let go');
      expect(
        cards.unwatch('page', _chat).ok,
        isFalse,
        reason: 'the window is not left watching',
      );
    },
  );

  test(
    'a newer watch of the same chat survives an older one\'s cleanup',
    () async {
      final first = cards.watch('page', const HermesWorkWatch(chatId: _chat));
      cards.unwatch('page', _chat);
      final second = cards.watch('page', const HermesWorkWatch(chatId: _chat));
      opening.complete(container);
      await first;
      await second;

      expect(releases, 0, reason: 'the newer watch holds the scope');
      expect(cards.unwatch('page', _chat).ok, isTrue);
      expect(releases, holds);
    },
  );

  test(
    'a window that went while its watch opened is not left watching',
    () async {
      final watching = cards.watch(
        'page',
        const HermesWorkWatch(chatId: _chat),
      );
      cards.forgetWindow('page');
      opening.complete(container);
      await watching;

      expect(releases, holds);
      expect(cards.unwatch('page', _chat).ok, isFalse);
    },
  );
}
