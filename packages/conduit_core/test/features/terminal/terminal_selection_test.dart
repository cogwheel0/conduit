import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Api extends Mock implements ApiService {}

/// Saves the choice once told to.
class _Saves extends TerminalService {
  _Saves() : super(_Api());

  final asked = <Completer<void>>[];

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async => [_kiln, _shed];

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

TerminalServerInfo _box(String id) => TerminalServerInfo(
  kind: TerminalServerKind.system,
  selectionId: id,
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
    service.asked[0].complete();
    await on;
    check(shown()).equals('kiln');

    // Pressed twice before either is answered: both refused.
    final off = refused(picks.toggle(_kiln));
    check(shown()).isNull();
    final other = refused(picks.toggle(_shed));
    check(shown()).equals('shed');
    service.asked[1].completeError(StateError('refused'));
    check(await off).isTrue();
    check(shown()).equals('shed');
    service.asked[2].completeError(StateError('refused'));
    check(await other).isTrue();
    check(shown()).equals('kiln');
  });
}
