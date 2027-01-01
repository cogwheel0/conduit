@TestOn('vm')
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, chatRefusalOwnerProvider, primaryAccountProvider;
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

final class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void end() => state = Object();
}

final _session = NotifierProvider<_Session, Object>(_Session.new);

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
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_session),
        ),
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
      container.read(hostChatChangeRefusedProvider)(refusal, 'c1', title);

  void attach() => window.chatRefusals.attach(
    events,
    inCharge: () => container.read(chatRefusalOwnerProvider),
  );

  void open(String id, {List<String> wanted = const <String>[]}) {
    events.attach(id, (envelope) {
      if (envelope.event != ConduitEvents.chatsChangeRefused) return;
      final refused = ChatChangeRefused.fromJson(envelope.payload);
      check(refused.settingsOf).equals('c1');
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

  test('a refused folder comes with what was written, once', () {
    final heard = <FolderChangeRefused>[];
    container.read(hostFolderChangeRefusedProvider)((
      folderId: 'f1',
      name: 'Trips',
      data: {
        'system_prompt': 'By train.',
        'model_ids': null,
        'files': [
          {'type': 'note', 'id': 'n1', 'name': 'Plan'},
        ],
      },
    ));
    attach();
    for (final id in ['one', 'two']) {
      events.attach(id, (envelope) {
        if (envelope.event != ConduitEvents.foldersChangeRefused) return;
        heard.add(FolderChangeRefused.fromJson(envelope.payload));
      });
      events.subscribe(
        id,
        const EventSubscription(events: [ConduitEvents.foldersChangeRefused]),
      );
      sendStillOpen(events, id, chatRefusals: window.chatRefusals);
    }
    check(heard).deepEquals([
      const FolderChangeRefused(
        name: 'Trips',
        change: FolderUpdate(
          id: 'f1',
          systemPrompt: 'By train.',
          modelIds: [],
          knowledge: [FolderKnowledgeItem(type: 'note', id: 'n1', name: 'Plan')],
        ),
      ),
    ]);
  });

  test('one from before the services were there reaches a window that listens '
      'already', () {
    open('one');
    refuse(ChatRefusal.moved, 'Tide tables');
    check(said).isEmpty();
    attach();
    check(said).deepEquals([(ChatRefusalKind.moved, 'Tide tables')]);
  });

  test('one that waited is not said once its session has ended, the account '
      'still selected', () {
    attach();
    refuse(ChatRefusal.changed, 'Tide tables');
    container.read(_session.notifier).end();
    open('one');
    check(said).isEmpty();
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
