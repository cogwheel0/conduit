@TestOn('vm')
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/subscribe_replay.dart';
import 'package:conduit_services/src/window_ports.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Account extends Notifier<String> {
  @override
  String build() => 'server-a';

  void use(String id) => state = id;
}

final _account = NotifierProvider<_Account, String>(_Account.new);

/// A change of a chat its server refused: the windows are told, once.
void main() {
  late ProviderContainer container;
  late EventBus events;
  late WindowPorts window;
  late List<(ChatRefusalKind, String)> said;

  setUp(() async {
    window = await WindowPorts.open();
    container = ProviderContainer(
      overrides: [
        ...window.overrides(),
        primaryAccountProvider.overrideWith(
          (ref) => PrimaryAccountRef(
            PrimaryAccountKind.openWebUi,
            ref.watch(_account),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    events = EventBus();
    said = [];
  });

  void refuse(ChatRefusal refusal, String title) =>
      container.read(hostChatChangeRefusedProvider)(refusal, title);

  void attach() => window.chatRefusals.attach(
    events,
    inCharge: () => container.read(primaryAccountProvider),
  );

  void open(String id, {List<String> wanted = const <String>[]}) {
    events.attach(id, (envelope) {
      if (envelope.event != ConduitEvents.chatsChangeRefused) return;
      final refused = ChatChangeRefused.fromJson(envelope.payload);
      said.add((refused.refusal, refused.title));
    });
    events.subscribe(id, EventSubscription(events: wanted));
    sendStillOpen(events, id, chatRefusals: window.chatRefusals);
  }

  test('a refusal waits for the first window that listens to it, and is '
      'said once', () {
    refuse(ChatRefusal.moved, 'Tide tables');
    attach();
    refuse(ChatRefusal.gone, 'Bread starter');
    open('other', wanted: [ConduitEvents.syncStatus]);
    check(said).isEmpty();
    open('one', wanted: [ConduitEvents.chatsChangeRefused]);
    final both = [
      (ChatRefusalKind.moved, 'Tide tables'),
      (ChatRefusalKind.gone, 'Bread starter'),
    ];
    check(said).deepEquals(both);
    open('two');
    check(said).deepEquals(both);
  });

  for (final early in [false, true]) {
    test('one that waited is not said to the next account'
        '${early ? ', nor one from before the services were there' : ''}', () {
      if (!early) attach();
      refuse(ChatRefusal.changed, 'Tide tables');
      container.read(_account.notifier).use('server-b');
      if (early) attach();
      open('one');
      check(said).isEmpty();
    });
  }
}
