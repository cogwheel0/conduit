import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_controller_gateways.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_coordinator.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'fake_events_channel.dart';
import 'fake_terminal_screen.dart';

void main() {
  final box = TerminalServerInfo(
    kind: TerminalServerKind.system,
    selectionId: 'system:box',
    baseUrl: Uri.parse('https://example.test'),
  );

  /// The terminal's service with one version of the server's settings.
  _Service service(String host) {
    final service = _Service();
    when(service.getAvailableServers).thenAnswer((_) async => [box]);
    when(
      () => service.getFeatures(
        box,
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((_) async => const TerminalServerFeatures(events: true));
    when(
      () => service.getCwd(box, sessionScopeId: any(named: 'sessionScopeId')),
    ).thenAnswer((_) async => '/work');
    when(
      () => service.listFiles(
        box,
        any(),
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((_) async => const []);
    when(
      () => service.getListeningPorts(
        box,
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((_) async => const []);
    when(() => service.authTokenForServer(box)).thenReturn('token of $host');
    when(() => service.buildEventsWebSocketUri(box))
        .thenReturn(Uri.parse('wss://$host/events'));
    return service;
  }

  late _Service before;
  late _Service after;
  late List<(Uri, TerminalService, FakeEventsChannel)> opened;

  /// The terminal open with the settings of [before].
  ProviderContainer openTerminal() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    before = service('before.test');
    after = service('after.test');
    opened = [];
    final container = ProviderContainer(
      overrides: [
        terminalServiceProvider.overrideWith((ref) => ref.watch(_current)),
        _current.overrideWith(() => _Current(before)),
        selectedTerminalIdProvider.overrideWith(_Box.new),
        systemTerminalLiveFeaturesProvider.overrideWithValue(true),
        systemTerminalBrowserFramesProvider.overrideWithValue(false),
        terminalAutoConnectProvider.overrideWithValue(false),
        terminalChannelConnectorProvider.overrideWithValue((
          uri, {
          required kind,
          required service,
        }) {
          final channel = FakeEventsChannel();
          opened.add((uri, service, channel));
          return channel;
        }),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    final coordinator = TerminalCoordinator<FakeTerminalScreen>(
      read: container.read,
      listen: container.listen,
      screen: FakeTerminalScreen(),
      isActive: () => true,
      disconnectedLabel: () => 'Disconnected',
      onBrowserFailure: (_) {},
      onContextFailure: (_) {},
      platformGateway: _Platform(),
    )..start();
    addTearDown(coordinator.dispose);
    return container;
  }

  test(
    'live updates go on with the server\'s settings as they are now',
    () async {
      final container = openTerminal();
      await pumpEventQueue();
      check(opened.map((o) => o.$1.host))
          .deepEquals(['before.test', 'before.test']);

      // The new settings are refused at first: nothing goes on with the old.
      when(after.getAvailableServers).thenThrow(StateError('refused'));
      container.read(_current.notifier).set(after);
      await pumpEventQueue();
      check(opened).length.equals(2);
      check(opened.map((o) => o.$3.sinkClosed)).deepEquals([true, true]);

      when(after.getAvailableServers).thenAnswer((_) async => [box]);
      container.invalidate(terminalAvailableServersProvider);
      await pumpEventQueue();
      check(opened).length.equals(4);
      for (final (uri, service, channel) in opened.skip(2)) {
        check(uri.host).equals('after.test');
        check(service).identicalTo(after);
        check(channel.sinkClosed).isFalse();
        check((channel.decodedSent.first! as Map)['token'])
            .equals('token of after.test');
      }
    },
  );

  for (final (what, listing) in [
    ('are being listed', () => Completer<List<TerminalServerInfo>>().future),
    ('can\'t be listed', () => throw StateError('refused')),
  ]) {
    test('a terminal still loading as the settings change starts none with the '
        'old ones while the terminals $what', () async {
      final container = openTerminal();
      final ports = Completer<List<TerminalListeningPort>>();
      when(
        () => before.getListeningPorts(
          box,
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).thenAnswer((_) => ports.future);
      await pumpEventQueue();
      verify(
        () => before.getListeningPorts(
          box,
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).called(1);

      when(after.getAvailableServers).thenAnswer((_) => listing());
      container.read(_current.notifier).set(after);
      await pumpEventQueue();
      ports.complete(const []);
      await pumpEventQueue();
      check(opened).isEmpty();
    });
  }
}

final class _Service extends Mock implements TerminalService {}

final class _Platform extends Mock implements TerminalBrowserPlatformGateway {}

final class _Box extends SelectedTerminalId {
  @override
  String? build() => 'system:box';
}

final _current = NotifierProvider<_Current, TerminalService?>(
  () => _Current(null),
);

final class _Current extends Notifier<TerminalService?> {
  _Current(this.initial);

  final TerminalService? initial;

  @override
  TerminalService? build() => initial;

  void set(TerminalService? service) => state = service;
}
