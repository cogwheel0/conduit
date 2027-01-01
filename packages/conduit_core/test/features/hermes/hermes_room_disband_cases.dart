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

  for (final early in [true, false]) {
    test('a purpose refused once its room was left is there when the room is opened '
        'again ${early ? 'before' : 'after'} that, in this connection', () async {
      final answer = Completer<void>();
      final gateway = SocketGateway(
        (method, params) => switch (method) {
          'groups.state' => {
            'room': _roomJson(),
            'context': {'purpose': 'Old', 'notes': ''},
          },
          'groups.log' => {'events': const [], 'latest_seq': 0, 'has_more': false},
          'groups.list' => {
            'rooms': [_roomJson()],
          },
          'groups.context' => answer.future.then(
            (_) => {
              'error': {'code': 5000, 'message': 'not now'},
            },
          ),
          _ => null,
        },
      );
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((_) => socketHermes(gateway)),
        ],
      );
      addTearDown(container.dispose);
      final provider = hermesRoomProvider('standup');
      var open = container.listen(provider, (_, _) {});
      await container.read(provider.notifier).refresh();
      final saved = container
          .read(provider.notifier)
          .saveContext(const HermesRoomContext(purpose: 'New'));
      saved.ignore();
      open.close();
      await container.pump();
      check(container.read(provider.exists)).isFalse();
      if (early) {
        open = container.listen(provider, (_, _) {});
        await container.read(provider.notifier).refresh();
        check(open.read().unsaved).isNull();
      }
      answer.complete();
      await check(saved).throws<Object>();
      await container.pump();

      if (!early) {
        open = container.listen(provider, (_, _) {});
        await container.read(provider.notifier).refresh();
      }
      check(open.read().context?.purpose).equals('Old');
      check(open.read().unsaved?.context.purpose).equals('New');
      open.close();
      await container.pump();
      container.invalidate(hermesApiServiceProvider);
      open = container.listen(provider, (_, _) {});
      check(open.read().unsaved).isNull();
    });
  }
}
