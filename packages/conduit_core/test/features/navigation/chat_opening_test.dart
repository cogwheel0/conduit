import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _config = HermesConfig(
  enabled: true,
  connectionId: 'conn-home',
  baseUrl: 'https://gateway.example',
  apiKey: 'test-key',
);

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => _config;
}

final class _Online extends Notifier<bool> {
  @override
  bool build() => false;

  void back() => state = true;
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

/// The Open WebUI account in charge.
final class _InCharge extends Notifier<String> {
  @override
  String build() => 'home';

  void set(String account) => state = account;
}

final _inCharge = NotifierProvider<_InCharge, String>(_InCharge.new);

void main() {
  late ProviderContainer container;
  late List<Completer<ChatOpenTry>> tries;
  late List<bool Function()> wanted;

  ChatOpening? page() => container.read(chatOpeningProvider);

  Future<ChatOpenTry> open() => container
      .read(chatOpeningProvider.notifier)
      .open(
        const ChatOpening(
          kind: ChatOpeningKind.hermes,
          id: 's-1',
          title: 'Ferry times',
        ),
        atOnce: true,
        onShown: () {},
        attempt: (attempt) async {
          wanted.add(() => attempt.stillWanted);
          tries.add(Completer());
          final outcome = await tries.last.future;
          return outcome == ChatOpenTry.overtaken
              ? attempt.overtaken()
              : outcome;
        },
      );

  setUp(() {
    tries = [];
    wanted = [];
    container = ProviderContainer(
      overrides: [
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
        primaryAccountProvider.overrideWith(
          (ref) => PrimaryAccountRef(
            PrimaryAccountKind.openWebUi,
            ref.watch(_inCharge),
          ),
        ),
        personInChargeProvider.overrideWith((ref) => ref.watch(_inCharge)),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        hermesConfigProvider.overrideWith(_Hermes.new),
        hermesActiveConnectionIdProvider.overrideWithValue('conn-home'),
        hermesApiServiceProvider.overrideWith((ref) {
          final client = HermesApiService(config: _config);
          ref.onDispose(client.close);
          return client;
        }),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesApiServiceProvider);
  });

  for (final (what, came, outcome) in <(String, void Function(), ChatOpenTry)>[
    (
      'the network comes back while it is read, and that read fails',
      () => container.read(_online.notifier).back(),
      ChatOpenTry.failed,
    ),
    (
      'its connection\'s client is made anew, which overtakes the read',
      () {
        container.invalidate(hermesApiServiceProvider);
        container.read(hermesApiServiceProvider);
      },
      ChatOpenTry.overtaken,
    ),
  ]) {
    test('$what: it is read once more, and opens', () async {
      final opened = open();
      came();
      await pumpEventQueue();
      check(tries).length.equals(1);
      tries.single.complete(outcome);
      await pumpEventQueue();
      check(tries).length.equals(2);
      check(page()).isNotNull().has((it) => it.failure, 'failure').isNull();

      tries.last.complete(ChatOpenTry.opened);
      check(await opened).equals(ChatOpenTry.opened);
      check(page()).isNull();
    });
  }

  for (final outcome in [ChatOpenTry.failed, ChatOpenTry.overtaken]) {
    test('${outcome.name} with nothing new told, it waits for Retry, and is '
        'over once left', () async {
      final opened = open();
      tries.single.complete(outcome);
      await pumpEventQueue();
      check(tries).length.equals(1);
      check(page()).isNotNull().has((it) => it.failure, 'failure').isNotNull();

      container.read(chatOpeningProvider.notifier).readAgain();
      await pumpEventQueue();
      check(tries).length.equals(2);
      container.read(chatOpeningProvider.notifier).leave();
      check(wanted.last()).isFalse();
      tries.last.complete(ChatOpenTry.overtaken);
      check(await opened).equals(ChatOpenTry.overtaken);
      check(tries).length.equals(2);
      check(page()).isNull();
    });
  }

  test('Retry opens it though something else was asked for since', () async {
    var newest = true;
    var reads = 0;
    final opened = container
        .read(chatOpeningProvider.notifier)
        .open(
          const ChatOpening(
            kind: ChatOpeningKind.hermes,
            id: 's-1',
            title: 'Ferry times',
          ),
          atOnce: true,
          onShown: () {},
          wanted: () => newest,
          attempt: (attempt) async => ++reads == 1
              ? ChatOpenTry.failed
              : attempt.stillWanted
              ? ChatOpenTry.opened
              : ChatOpenTry.overtaken,
        );
    await pumpEventQueue();
    check(page()).isNotNull().has((it) => it.failure, 'failure').isNotNull();

    newest = false;
    container.read(chatOpeningProvider.notifier).readAgain();
    check(await opened).equals(ChatOpenTry.opened);
  });

  test('a chat of the same id in another account is another chat', () async {
    final asked = <String>[];
    Future<ChatOpenTry> of(String account) => container
        .read(chatOpeningProvider.notifier)
        .open(
          const ChatOpening(
            kind: ChatOpeningKind.openWebUi,
            id: 'c-1',
            title: 'Ferry times',
          ),
          account: PrimaryAccountRef(PrimaryAccountKind.openWebUi, account),
          onShown: () {},
          attempt: (attempt) async {
            asked.add(account);
            await attempt.over;
            return ChatOpenTry.overtaken;
          },
        );
    final home = of('home');
    unawaited(of('home'));
    check(asked).deepEquals(['home']);
    unawaited(of('work'));
    check(asked).deepEquals(['home', 'work']);
    check(await home).equals(ChatOpenTry.overtaken);
  });

  test('a switch of account that comes back after another chat was opened does '
      'not make that one the new account\'s', () async {
    Future<ChatOpenTry> of(
      String id,
      String account,
      Future<ChatOpenTry> Function(ChatOpenAttempt attempt) attempt,
    ) => container
        .read(chatOpeningProvider.notifier)
        .open(
          ChatOpening(kind: ChatOpeningKind.openWebUi, id: id, title: id),
          account: PrimaryAccountRef(PrimaryAccountKind.openWebUi, account),
          atOnce: true,
          onShown: () {},
          attempt: attempt,
        );
    final openings = container.read(chatOpeningProvider.notifier);
    final switched = Completer<bool>();
    final notified = of('tides', 'work', (attempt) async {
      check(await attempt.entering(() => switched.future)).isFalse();
      return ChatOpenTry.overtaken;
    });
    check(openings.entersAccount).isTrue();

    final read = Completer<ChatOpenTry>();
    final chosen = of('ferry', 'home', (_) => read.future);
    check(openings.entersAccount).isFalse();
    container.read(_inCharge.notifier).set('work');
    switched.complete(true);
    check(await notified).equals(ChatOpenTry.overtaken);

    read.complete(ChatOpenTry.failed);
    await pumpEventQueue();
    check(page()).isNull();
    check(await chosen).equals(ChatOpenTry.overtaken);
  });
}
