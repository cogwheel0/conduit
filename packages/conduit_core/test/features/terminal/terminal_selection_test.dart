import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Api extends Mock implements ApiService {}

/// Saves the choice once told to.
class _Saves extends TerminalService {
  _Saves() : super(_Api());

  final asked = <Completer<void>>[];
  List<TerminalServerInfo> servers = [_kiln, _shed];

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async => servers;

  @override
  Future<Map<String, dynamic>> updateDirectTerminalSelection(
    String? selectedSelectionId,
  ) async {
    final answer = Completer<void>();
    asked.add(answer);
    await answer.future;
    return {};
  }
}

TerminalServerInfo _box(
  String id, {
  TerminalServerKind kind = TerminalServerKind.system,
  bool enabled = false,
}) => TerminalServerInfo(
  kind: kind,
  selectionId: id,
  selectedEnabled: enabled,
  systemServerId: id,
  baseUrl: Uri.parse('https://terminals.example.test'),
  name: id,
);
final _kiln = _box('kiln');
final _shed = _box('shed');

void main() {
  test('a picked terminal shows with the press, and as the server last took it '
      'when the last pick is refused', () async {
    final service = _Saves();
    final container = ProviderContainer(
      overrides: [terminalServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    final picks = container.read(terminalSelectionControllerProvider);
    String? shown() => container.read(selectedTerminalIdProvider);
    Future<bool> refused(Future<void> pick) =>
        pick.then((_) => false, onError: (_) => true);

    final on = picks.toggle(_kiln);
    check(shown()).equals('kiln');
    await pumpEventQueue();
    service.asked[0].complete();
    await on;
    check(shown()).equals('kiln');

    // Pressed twice before either is answered: both refused.
    final off = refused(picks.toggle(_kiln));
    check(shown()).isNull();
    final other = refused(picks.toggle(_shed));
    check(shown()).equals('shed');
    await pumpEventQueue();
    check(service.asked).length.equals(2);
    service.asked[1].completeError(StateError('refused'));
    check(await off).isTrue();
    check(shown()).equals('shed');
    await pumpEventQueue();
    service.asked[2].completeError(StateError('refused'));
    check(await other).isTrue();
    check(shown()).equals('kiln');
  });

  test('a refused pick changes nothing in a chat opened since', () async {
    final service = _Saves();
    final container = ProviderContainer(
      overrides: [terminalServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    String? shown() => container.read(selectedTerminalIdProvider);
    final pick = container
        .read(terminalSelectionControllerProvider)
        .toggle(_kiln)
        .then((_) => false, onError: (_) => true);
    await pumpEventQueue();
    // The next chat's model has the same terminal by default.
    container.read(chatPicksSessionProvider.notifier).newConversation();
    service.asked.single.completeError(StateError('refused'));
    check(await pick).isTrue();
    check(shown()).equals('kiln');
  });

  test('a direct terminal let go of is not picked again by the settings read '
      'before that is saved', () async {
    final pier = _box('pier', kind: TerminalServerKind.direct, enabled: true);
    final service = _Saves()..servers = [pier];
    final container = ProviderContainer(
      overrides: [terminalServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    container.listen(terminalSelectedServerProvider, (_, _) {});
    final picks = container.read(terminalSelectionControllerProvider);
    Future<String?> picked() async {
      await pumpEventQueue();
      final server = await container.read(terminalSelectedServerProvider.future);
      return server?.selectionId;
    }

    check(await picked()).equals('pier');
    final refused = picks.select(null).then((_) => false, onError: (_) => true);
    picks.refreshAvailableServers();
    check(await picked()).isNull();
    service.asked[0].completeError(StateError('refused'));
    check(await refused).isTrue();
    check(await picked()).equals('pier');

    final off = picks.select(null);
    check(await picked()).isNull();
    service
      ..servers = [_box('pier', kind: TerminalServerKind.direct)]
      ..asked[1].complete();
    await off;
    check(await picked()).isNull();
    // Turned on by another client, the settings count again.
    service.servers = [pier];
    picks.refreshAvailableServers();
    check(await picked()).equals('pier');
  });
}
