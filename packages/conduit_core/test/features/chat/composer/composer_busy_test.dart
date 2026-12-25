import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider, isOwnChatStreamingProvider;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show chatDraftQueueOfferProvider;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show selectedModelProvider;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Runs `test/fixtures/chat_page/busy_composer.json`, which every UI's
/// message box is held to, and the facts it starts from.
void main() {
  group('busy composer cases', () {
    final cases =
        ((jsonDecode(
                  File('test/fixtures/chat_page/busy_composer.json')
                      .readAsStringSync(),
                ) as Map<String, dynamic>)['cases']
                as List<dynamic>)
            .cast<Map<String, dynamic>>();
    for (final testCase in cases) {
      test(testCase['name'] as String, () {
        final facts = testCase['facts'] as Map<String, dynamic>;
        final inputs = testCase['inputs'] as Map<String, dynamic>;
        final expected = testCase['expected'] as Map<String, dynamic>;
        bool flag(Map<String, dynamic> map, String key) =>
            map[key] as bool? ?? false;
        final actions = composerBusyActions(
          (
            answering: flag(facts, 'answering'),
            stop: flag(facts, 'stop'),
            queue: flag(facts, 'queue'),
            hermes: ComposerBusyHermes.values.byName(
              facts['hermes'] as String? ?? 'none',
            ),
          ),
          typed: flag(inputs, 'typed'),
          files: flag(inputs, 'files'),
          uploading: flag(inputs, 'uploading'),
          sendingDraft: flag(inputs, 'sendingDraft'),
          voiceCall: flag(inputs, 'voiceCall'),
          ownModels: flag(inputs, 'ownModels'),
        );
        check(actions).equals((
          stop: expected['stop'] as bool,
          queue: expected['queue'] as bool,
          steer: expected['steer'] as bool,
          returnKey: ComposerBusyReturn.values.byName(
            expected['returnKey'] as String,
          ),
          voiceCall: expected['voiceCall'] as bool,
        ));
      });
    }
  });

  group('facts', () {
    test('a reply streaming here is answering; Stop only for its own', () {
      check(
        composerBusyFactsOf(
          streaming: true,
          ownStreaming: false,
          queueOffer: true,
          hermesDesktop: false,
        ),
      ).equals((
        answering: true,
        stop: false,
        queue: true,
        hermes: ComposerBusyHermes.none,
      ));
    });

    test('a Hermes Desktop turn the gateway runs answers and stops, with no '
        'stream here (a recovered turn)', () {
      check(
        composerBusyFactsOf(
          streaming: false,
          ownStreaming: false,
          queueOffer: false,
          hermesDesktop: true,
          turnState: HermesDesktopTurnState.running,
        ),
      ).equals((
        answering: true,
        stop: true,
        queue: false,
        hermes: ComposerBusyHermes.steer,
      ));
    });

    test('a Hermes Desktop stream the gateway does not report running sends '
        'next only', () {
      for (final state in [
        null,
        HermesDesktopTurnState.unsupportedGateway,
        HermesDesktopTurnState.reconnecting,
      ]) {
        check(
          composerBusyFactsOf(
            streaming: true,
            ownStreaming: true,
            queueOffer: false,
            hermesDesktop: true,
            turnState: state,
          ).hermes,
        ).equals(ComposerBusyHermes.nextOnly);
      }
    });

    test(
      'a running turn state means nothing outside a Hermes Desktop chat',
      () {
        check(
          composerBusyFactsOf(
            streaming: false,
            ownStreaming: false,
            queueOffer: false,
            hermesDesktop: false,
            turnState: HermesDesktopTurnState.running,
          ),
        ).equals((
          answering: false,
          stop: false,
          queue: false,
          hermes: ComposerBusyHermes.none,
        ));
      },
    );

    test(
      'the provider follows the gateway reporting the turn running',
      () async {
        final states = StreamController<HermesDesktopTurnState>();
        addTearDown(states.close);
        final container = ProviderContainer(
          overrides: [
            selectedModelProvider.overrideWithValue(hermesSyntheticModel()),
            hermesConfigProvider.overrideWith(_DesktopConfig.new),
            hermesDesktopTurnStateProvider.overrideWith((_) => states.stream),
            isChatStreamingProvider.overrideWithValue(false),
            isOwnChatStreamingProvider.overrideWithValue(false),
            chatDraftQueueOfferProvider.overrideWithValue(false),
          ],
        );
        addTearDown(container.dispose);
        final seen = <ComposerBusyFacts>[];
        container.listen<ComposerBusyFacts>(
          composerBusyFactsProvider,
          (_, next) => seen.add(next),
          fireImmediately: true,
        );
        check(seen.single.hermes).equals(ComposerBusyHermes.none);

        states.add(HermesDesktopTurnState.running);
        await container.read(hermesDesktopTurnStateProvider.future);
        check(container.read(composerBusyFactsProvider)).equals((
          answering: true,
          stop: true,
          queue: false,
          hermes: ComposerBusyHermes.steer,
        ));
      },
    );
  });
}

final class _DesktopConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
  );
}
