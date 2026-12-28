@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_background_work.dart';
import 'package:conduit_core/features/hermes/providers/hermes_background_work_providers.dart';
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
      check(cards.unwatch('page', _chat).ok).isFalse();
      opening.complete(container);
      await watching;

      check(
        because: 'the scope the opening held is let go',
        releases,
      ).equals(holds);
      check(
        because: 'the window is not left watching',
        cards.unwatch('page', _chat).ok,
      ).isFalse();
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

      check(because: 'the newer watch holds the scope', releases).equals(0);
      check(cards.unwatch('page', _chat).ok).isTrue();
      check(releases).equals(holds);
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

      check(releases).equals(holds);
      check(cards.unwatch('page', _chat).ok).isFalse();
    },
  );

  test(
    'output that could not be read is read anew when asked for again',
    () async {
      const output = HermesWorkWatch(chatId: _chat, subagentId: 'sa-1');
      final reads = <bool>[];
      container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => null),
          hermesOpenSessionIdProvider.overrideWith((ref) => 'stored-1'),
          hermesSubagentTailProvider.overrideWith2(
            (subagent) => _Tail(subagent, reads),
          ),
        ],
      );
      addTearDown(container.dispose);
      opening.complete(container);

      check((await cards.watch('page', output)).output!.failed).isTrue();
      final again = (await cards.watch('page', output)).output!;
      check(again.failed).isFalse();
      check(again.text).equals('Reading tide tables');

      await cards.watch('page', output);
      check(because: 'output there is not read anew', reads.length).equals(2);
    },
  );
}

/// Output whose first read fails.
class _Tail extends HermesSubagentTailController {
  _Tail(super.subagent, this.reads);

  final List<bool> reads;

  @override
  HermesSubagentTailView build() {
    reads.add(true);
    return reads.length == 1
        ? const HermesSubagentTailView(failed: true)
        : const HermesSubagentTailView(
            tail: HermesSubagentTail(
              available: true,
              text: 'Reading tide tables',
            ),
          );
  }
}
