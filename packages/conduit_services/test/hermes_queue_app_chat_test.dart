@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix, markNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

/// A `PendingAdmission` row as a session authority lists it.
Map<String, Object?> _row(String id, int sequence, String text) => {
  'admission_id': id,
  'sequence': sequence,
  'status': 'queued',
  'outcome': null,
  'input_id': 'sub-$id',
  'text': text,
  'controls': const ['steer', 'replace'],
  'steering': false,
};

/// The gateway's queue of the Hermes chat the phone app has open, as the
/// native page reads it: the app's chat is served over the root, which no
/// window may hold, so its watch reads the root and ends with the chat.
void main() {
  test('the app\'s open Hermes chat is watched over the root, and the watch '
      'ends when the app opens another chat', () async {
    final temporary = Directory.systemTemp.createTempSync('hermes-app-queue');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.ready = {'session_authority': true};
    var pending = [
      _row('adm-2', 2, 'Then list the ferry times'),
      _row('adm-3', 3, 'And the parking near the harbour'),
    ];
    gateway.answers['session.resume'] = (params) => {
      'session_id': 'rt-${params['session_id']}',
      'stored_session_id': params['session_id'],
      'running': true,
      'replay_epoch': 'epoch-1',
      'last_sequence': 0,
      'subscription_id': 'sub-1',
      'revision': 1,
      'execution_generation': 1,
      'pending': pending,
      'prompts': const <Object?>[],
      'info': {'desktop_protocol': 'hermes-gateway-v1'},
    };
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
    );
    addTearDown(service.close);
    final runtime = await startTestCore(
      temporary,
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => service),
        hermesConfigProvider.overrideWith(_DesktopConfig.new),
      ],
    );
    addTearDown(runtime.dispose);
    final events = EventBus();
    final heard = <HermesWork>[];
    final waiting = <(bool Function(HermesWork), Completer<HermesWork>)>[];
    events.tap((event, scope, payload) {
      if (event != ConduitEvents.hermesWorkChanged) return;
      final work = HermesWork.fromJson(payload);
      heard.add(work);
      waiting.removeWhere((waiter) {
        if (!waiter.$1(work)) return false;
        waiter.$2.complete(work);
        return true;
      });
    });
    Future<HermesWork> workWhere(bool Function(HermesWork) test) {
      final done = Completer<HermesWork>();
      waiting.add((test, done));
      return done.future;
    }

    // The phone host's wiring (`ProtocolServices` over the app's container).
    final turns = TurnsService(runtime.container, events, followsAppChat: true);
    addTearDown(turns.dispose);
    final cards = HermesCardsService(
      runtime.container,
      events,
      hold: turns.holdScope,
      release: turns.releaseScope,
    );
    addTearDown(cards.dispose);
    final now = DateTime.utc(2026, 12, 11);
    final chat = markNativeHermesConversation(
      Conversation(
        id: '${kHermesSessionConversationIdPrefix}stored-1',
        title: 'Weekend ferry plan',
        createdAt: now,
        updatedAt: now,
        metadata: const <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': 'stored-1',
        },
      ),
    );
    runtime.container.read(activeConversationProvider.notifier).set(chat);

    final listed = workWhere((work) => work.queueListed);
    await cards.watch('page', HermesWorkWatch(chatId: chat.id));
    final work = await listed;
    check(work.chatId).equals(chat.id);
    check(work.queue.map((turn) => turn.id)).deepEquals(['adm-2', 'adm-3']);
    check(work.connection).isNotNull();

    final followed = workWhere((work) => work.queue.length == 1);
    gateway.event('rt-stored-1', 'session.info', {
      'running': true,
      'pending': [_row('adm-3', 3, 'And the parking near the harbour')],
    });
    check((await followed).queue.single.id).equals('adm-3');

    gateway.answers['prompt.replace_queued'] = (_) => {
      'admission_id': 'adm-4',
      'status': 'queued',
    };
    final edited = await cards.editQueued(
      HermesQueuedTurnEdit(
        chatId: chat.id,
        turnId: 'adm-3',
        text: 'Parking by the ferry',
        connection: work.connection,
      ),
    );
    check(edited.outcome).equals(HermesQueueOutcome.done);
    gateway.answers['prompt.cancel'] = (_) => {
      'status': 'terminal',
      'outcome': 'cancelled',
    };
    final removed = await cards.removeQueued(
      HermesQueuedTurnRef(
        chatId: chat.id,
        turnId: 'adm-4',
        connection: work.connection,
      ),
    );
    check(removed.outcome).equals(HermesQueueOutcome.done);

    // The app opens another chat: the watch of the last one ends with it,
    // and the root, still the app's, is neither held nor told of it.
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'chat-kiln',
            title: 'Kiln schedule',
            createdAt: now,
            updatedAt: now,
          ),
        );
    check(cards.unwatch('page', chat.id).ok).isFalse();
    check(turns.hasScope(chat.id)).isFalse();
    heard.clear();
    pending = const [];
    gateway.event('rt-stored-1', 'session.info', {
      'running': true,
      'pending': const <Object?>[],
    });
    // A round trip on the same socket: the event above came before it.
    await service.readQueue('stored-1');
    check(heard).isEmpty();
    // The root is the app's still: never disposed with the watch.
    check(runtime.container.read(hermesApiServiceProvider))
        .identicalTo(service);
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
