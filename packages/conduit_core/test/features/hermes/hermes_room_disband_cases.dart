part of 'hermes_rooms_test.dart';

void _disbandTests(
  ProviderContainer Function(HermesDesktopApiService service) containerFor,
) {
  test('a room disbanded is left out with the press, and is in the list again '
      'where that is refused', () async {
    for (final refuses in [true, false]) {
      final answer = Completer<void>();
      final gateway = SocketGateway((method, params) {
        if (method != 'groups.disband') return null;
        return answer.future.then(
          (_) => refuses
              ? {
                  'error': {'code': 5000, 'message': 'not now'},
                }
              : <String, Object?>{},
        );
      });
      final container = containerFor(socketHermes(gateway));
      final sent = container
          .read(hermesRoomsLeavingProvider.notifier)
          .disband('standup');
      sent.ignore();
      check(
        container.read(hermesRoomsLeavingProvider),
      ).deepEquals({'standup'});
      answer.complete();
      refuses ? await check(sent).throws<Object>() : await sent;
      check(
        container.read(hermesRoomsLeavingProvider),
      ).deepEquals({if (!refuses) 'standup'});
    }
  });
}
