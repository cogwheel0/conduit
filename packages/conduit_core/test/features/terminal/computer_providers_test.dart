import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/controllers/computer_viewer.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_controller_gateways.dart';
import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/services/computer_service.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/chat_terminals.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Terminal extends Mock implements TerminalService {}

class _Computer extends Mock implements ComputerService {}

final class _Model extends SelectedModel {
  @override
  Model? build() => null;

  void choose(String id) => state = Model(id: id, name: id);
}

TerminalServerInfo _server({String? key, String name = ''}) => TerminalServerInfo(
  kind: TerminalServerKind.direct,
  selectionId: 'terminal',
  baseUrl: Uri.parse('https://terminal.example'),
  apiKey: key,
  name: name,
);

void main() {
  setUpAll(() => registerFallbackValue(_server()));

  test(
    'the chat header entry disappears while its connection scope refreshes',
    () async {
      Completer<ComputerService?>? pending;
      final service = _Computer();
      final container = ProviderContainer.test(
        overrides: [
          computerEnabledProvider.overrideWithValue(true),
          computerServiceProvider.overrideWith(
            (ref) async => pending == null ? service : pending.future,
          ),
          computerCapabilitiesProvider.overrideWith(
            (ref) async => const ComputerCapabilities(desktop: true),
          ),
        ],
      );
      container.listen(computerAvailableProvider, (_, _) {});
      expect(container.read(computerAvailableProvider), isFalse);
      await container.read(computerServiceProvider.future);
      await container.read(computerCapabilitiesProvider.future);
      expect(container.read(computerAvailableProvider), isTrue);
      pending = Completer<ComputerService?>();
      container.invalidate(computerServiceProvider);
      expect(container.read(computerAvailableProvider), isFalse);
      pending.complete(null);
      await container.read(computerServiceProvider.future);
      expect(container.read(computerAvailableProvider), isFalse);
    },
  );

  for (final (found, offers, chat, :shown, :stays) in [
    (_server(), true, 'saved-chat', shown: [true], stays: true),
    (_server(), false, 'saved-chat', shown: [true, false], stays: true),
    (_server(name: 'Workbench'), true, 'saved-chat', shown: [true], stays: true),
    (_server(key: 'new-key'), true, 'saved-chat', shown: [true, false, true], stays: false),
    (_server(), true, 'another-chat', shown: [true, false, true], stays: false),
    (null, true, 'saved-chat', shown: [true, false], stays: false),
  ]) {
    test(
      'the connection comes back: '
      '${found == null
          ? 'the machine is gone'
          : !stays
          ? 'its key is another'
          : found.name.isEmpty
          ? 'the same machine'
          : 'the same machine, renamed'}'
      ', ${offers ? 'with' : 'without'} a screen, in $chat',
      () async {
        final terminal = _Terminal();
        var list = Future.value([_server()]);
        var screen = true;
        var scope = 'saved-chat';
        when(terminal.getAvailableServers).thenAnswer((_) => list);
        when(
          () => terminal.requestComputer(any(), 'api/config', sessionScopeId: any(named: 'sessionScopeId')),
        ).thenAnswer(
          (_) async => Response(
            requestOptions: RequestOptions(),
            data: {
              'features': {'desktop': screen},
            },
          ),
        );
        final container = ProviderContainer.test(
          overrides: [
            computerEnabledProvider.overrideWithValue(true),
            terminalSessionScopeIdProvider.overrideWith((_) => scope),
            terminalServiceProvider.overrideWithValue(terminal),
          ],
        );
        container.read(selectedTerminalIdProvider.notifier).set('terminal');
        final button = <bool>[];
        container.listen(computerAvailableProvider, (_, next) => button.add(next));
        await pumpEventQueue();
        check(button).deepEquals([true]);
        final service = container.read(computerServiceProvider).value;

        final again = Completer<List<TerminalServerInfo>>();
        list = again.future;
        screen = offers;
        scope = chat;
        container.invalidate(terminalSessionScopeIdProvider);
        container.read(terminalsChangedProvider.notifier).changed();
        await pumpEventQueue();
        again.complete([?found]);
        await pumpEventQueue();
        check(button).deepEquals(shown);
        check(identical(container.read(computerServiceProvider).value, service))
            .equals(stays);
      },
    );
  }

  for (final looksAway in [false, true]) {
    test('the Computer is back once the terminals, which could not be read, '
        'name the same machine again'
        '${looksAway ? ', also where nobody looked meanwhile' : ''}', () async {
      final terminal = _Terminal();
      var list = Future.value([_server()]);
      when(terminal.getAvailableServers).thenAnswer((_) => list);
      when(
        () => terminal.requestComputer(
          any(),
          'api/config',
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).thenAnswer(
        (_) async => Response(
          requestOptions: RequestOptions(),
          data: {
            'features': {'desktop': true},
          },
        ),
      );
      final container = ProviderContainer.test(
        retry: (_, _) => null,
        overrides: [
          computerEnabledProvider.overrideWithValue(true),
          terminalSessionScopeIdProvider.overrideWithValue('saved-chat'),
          terminalServiceProvider.overrideWithValue(terminal),
        ],
      );
      container.read(selectedTerminalIdProvider.notifier).set('terminal');
      container.listen(terminalSelectedServerProvider, (_, _) {});
      final button = container.listen(computerAvailableProvider, (_, _) {});
      Future<void> read(Future<List<TerminalServerInfo>> answer) async {
        list = answer..ignore();
        container.read(terminalsChangedProvider.notifier).changed();
        await pumpEventQueue();
      }

      await pumpEventQueue();
      check(button.read()).isTrue();
      if (looksAway) button.pause();
      for (var times = 0; times < 2; times++) {
        await read(Future.error(StateError('unreachable')));
        check(container.read(terminalSelectedServerProvider).hasError).isTrue();
        if (!looksAway) check(button.read()).isFalse();
      }
      await read(Future.value([_server()]));
      if (looksAway) button.resume();
      await pumpEventQueue();
      check(button.read()).isTrue();
      check(container.read(computerServiceProvider).value).isNotNull();
    });
  }

  test('disabled Computer never discovers a terminal', () async {
    var probes = 0;
    final container = ProviderContainer.test(
      overrides: [
        computerEnabledProvider.overrideWithValue(false),
        terminalSelectedServerProvider.overrideWith((ref) async {
          probes++;
          throw StateError('Disabled Computer must not probe');
        }),
      ],
    );
    expect(await container.read(computerServiceProvider.future), isNull);
    expect(probes, 0);
  });

  for (final scenario in [
    (scope: 'sidebar-terminal', selected: 'terminal', moved: false, probes: 0),
    (scope: 'saved-chat', selected: null, moved: false, probes: 0),
    (scope: 'saved-chat', selected: 'terminal', moved: false, probes: 1),
    (scope: 'saved-chat', selected: 'terminal', moved: true, probes: 1),
    // The account's own, where the server takes none of those.
    (scope: 'saved-chat', selected: 'http://a.test', moved: false, probes: 1),
    (scope: 'saved-chat', selected: 'http://a.test', moved: true, probes: 0),
  ]) {
    test(
      'Computer discovery requires a saved chat and selected terminal: $scenario',
      () async {
        var probes = 0;
        final container = ProviderContainer.test(
          overrides: [
            computerEnabledProvider.overrideWithValue(true),
            terminalSessionScopeIdProvider.overrideWithValue(scenario.scope),
            ownConnectionsRemovedProvider.overrideWithValue(scenario.moved),
            terminalServiceProvider.overrideWithValue(_Terminal()),
            terminalSelectedServerProvider.overrideWith((ref) async {
              probes++;
              return TerminalServerInfo(
                kind: TerminalServerKind.direct,
                selectionId: 'terminal',
                baseUrl: Uri.parse('https://terminal.example'),
              );
            }),
          ],
        );
        container
            .read(selectedTerminalIdProvider.notifier)
            .set(scenario.selected);
        final service = await container.read(computerServiceProvider.future);
        expect(probes, scenario.probes);
        expect(service?.scope, scenario.probes == 0 ? null : scenario.scope);
      },
    );
  }

  test("a port's page asks the Computer setting as it is, with nothing "
      "listening to it; the last account's answers off", () {
    var on = false;
    var account = Object();
    final container = ProviderContainer.test(
      overrides: [
        computerEnabledProvider.overrideWith((ref) => on),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
      ],
    );
    final access = container.read(computerPortAccessProvider);
    expect(access.settingOn, isFalse);
    on = true;
    container.invalidate(computerEnabledProvider);
    expect(access.settingOn, isTrue);
    on = false;
    container.invalidate(computerEnabledProvider);
    expect(access.settingOn, isFalse);

    on = true;
    container.invalidate(computerEnabledProvider);
    account = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    final next = container.read(computerPortAccessProvider);
    expect(next, isNot(same(access)));
    expect(next.settingOn, isTrue);
    expect(access.settingOn, isFalse);
  });

  test("a port's page goes on while what its port was listed for is the "
      'same: the account, the scope, the terminal and, for one made per '
      'model, its model', () {
    var account = Object();
    var scope = 'saved-chat';
    final container = ProviderContainer.test(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
        terminalSessionScopeIdProvider.overrideWith((ref) => scope),
        selectedModelProvider.overrideWith(_Model.new),
      ],
    );
    final model = container.read(selectedModelProvider.notifier) as _Model;
    final terminal = container.read(selectedTerminalIdProvider.notifier);
    terminal.set('bench');
    model.choose('model-a');
    final regular = TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'bench',
      systemServerId: 'bench',
      baseUrl: Uri.parse('https://bench.example.invalid'),
    );
    final perModel = TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'bench',
      systemServerId: 'bench',
      baseUrl: Uri.parse('https://bench.example.invalid'),
      requiresModelContext: true,
    ).forModel(' model-a ');
    ComputerViewerPort page(TerminalServerInfo server) => computerViewerPort(
      container,
      TerminalComputerPort(
        service: ComputerService(_Terminal(), server, 'sidebar-terminal'),
        port: 5173,
      ),
    );
    final plain = page(regular);
    final byModel = page(perModel);
    expect(plain.live(), isTrue);
    expect(byModel.live(), isTrue);

    // Another model is another machine only for the terminal made per
    // model; a page made for the model the app has left never starts.
    model.choose('model-b');
    expect(plain.live(), isTrue);
    expect(byModel.live(), isFalse);
    expect(page(perModel).live(), isFalse);
    model.choose('model-a');
    expect(byModel.live(), isTrue);

    for (final (name, change, undo) in [
      ('scope', () => scope = 'other-chat', () => scope = 'saved-chat'),
      ('terminal', () => terminal.set('other'), () => terminal.set('bench')),
    ]) {
      change();
      container.invalidate(terminalSessionScopeIdProvider);
      expect(plain.live(), isFalse, reason: name);
      expect(byModel.live(), isFalse, reason: name);
      undo();
      container.invalidate(terminalSessionScopeIdProvider);
      expect(plain.live(), isTrue, reason: name);
    }

    expect(plain.sameAccount(), isTrue);
    account = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    expect(plain.live(), isFalse);
    expect(byModel.live(), isFalse);
    expect(plain.sameAccount(), isFalse);
  });
}
