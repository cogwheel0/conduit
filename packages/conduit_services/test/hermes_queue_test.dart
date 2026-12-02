@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_gateway.dart';

const _chat = 'local:hermes_stored-1';

/// A `PendingAdmission` row as a session authority lists it.
Map<String, Object?> _row(
  String id,
  int sequence,
  String text, {
  String status = 'queued',
  List<String> controls = const ['steer', 'replace'],
}) => {
  'admission_id': id,
  'sequence': sequence,
  'status': status,
  'outcome': null,
  'input_id': 'sub-$id',
  'text': text,
  'controls': controls,
  'steering': false,
};

/// A Hermes chat's queue, from the window's `hermes.work.*` methods to a
/// Desktop Gateway's session authority: listed with the chat's work as the
/// gateway lists it, edited and removed there.
void main() {
  late FakeHermesGateway gateway;
  late ProviderContainer container;
  late EventBus events;
  late HermesCardsService cards;
  late HermesBackendService current;
  late List<Map<String, Object?>> pending;

  HermesDesktopApiService gatewayService() {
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
    return service;
  }

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.ready = {'session_authority': true};
    pending = [
      _row('adm-run', 1, 'Plan the weekend', status: 'started'),
      _row('adm-2', 2, 'Then list the ferry times'),
      _row('adm-3', 3, 'And the parking', controls: const []),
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
    current = gatewayService();
    container = ProviderContainer(
      overrides: [hermesApiServiceProvider.overrideWith((ref) => current)],
    );
    addTearDown(container.dispose);
    events = EventBus();
    cards = HermesCardsService(
      container,
      events,
      hold: (_) async => container,
      release: (_) {},
    );
  });

  /// The next `hermes.work.changed` for [_chat] that [test] accepts.
  Future<HermesWork> workWhere(bool Function(HermesWork work) test) {
    final found = Completer<HermesWork>();
    events.tap((event, scope, payload) {
      if (event != ConduitEvents.hermesWorkChanged || scope != _chat) return;
      final work = HermesWork.fromJson(payload);
      if (test(work) && !found.isCompleted) found.complete(work);
    });
    return found.future;
  }

  void switchConnection() {
    current = gatewayService();
    container.invalidate(hermesApiServiceProvider);
    container.read(hermesApiServiceProvider);
  }

  test('a watched chat lists what the gateway queued, and follows the '
      'gateway when another client changes it', () async {
    final listed = workWhere((work) => work.queueListed);
    await cards.watch('w1', const HermesWorkWatch(chatId: _chat));

    final work = await listed;
    expect(work.queue, const [
      HermesQueuedTurnDto(
        id: 'adm-2',
        text: 'Then list the ferry times',
        editable: true,
      ),
      HermesQueuedTurnDto(id: 'adm-3', text: 'And the parking'),
    ]);
    expect(work.connection, isNotNull);

    final followed = workWhere((work) => work.queue.length == 1);
    gateway.event('rt-stored-1', 'session.info', {
      'running': true,
      'pending': [_row('adm-3', 3, 'And the parking', controls: const [])],
    });
    expect((await followed).queue.single.id, 'adm-3');
  });

  test('a gateway without a session authority lists no queue, and is not '
      'asked again', () async {
    gateway.ready = <String, Object?>{};
    gateway.answers['prompt.btw'] = (_) => {'task_id': 'btw_1'};
    // The chat is open on this socket already (a send, a transcript read).
    expect(
      await (current as HermesDesktopApiService).readQueue('stored-1'),
      isNull,
    );
    final work = await cards.watch('w1', const HermesWorkWatch(chatId: _chat));
    expect(work.queueListed, isFalse);
    expect(work.connection, isNull);

    // A second window, then a round trip the watch's own read is done
    // before: each change reads the work again, never the queue.
    await cards.watch('w2', const HermesWorkWatch(chatId: _chat));
    final asked = workWhere((work) => work.sideTasks.isNotEmpty);
    await cards.ask(
      const HermesSideTaskStart(chatId: _chat, kind: 'btw', text: 'Which?'),
    );
    expect((await asked).queueListed, isFalse);
    expect(gateway.paramsOf('session.resume'), hasLength(2));
  });

  test('an edit goes to the gateway and says what it did', () async {
    gateway.answers['prompt.replace_queued'] = (_) => {
      'admission_id': 'adm-4',
      'status': 'queued',
    };

    final result = await cards.editQueued(
      const HermesQueuedTurnEdit(
        chatId: _chat,
        turnId: 'adm-2',
        text: '  Evening ferry times ',
      ),
    );

    expect(result.outcome, HermesQueueOutcome.done);
    expect(gateway.paramsOf('prompt.replace_queued').single, {
      'profile': 'default',
      'session_id': 'rt-stored-1',
      'admission_id': 'adm-2',
      'submission_id': result.editId,
      'text': 'Evening ferry times',
    });
  });

  test('an edit of a turn that started first says so', () async {
    gateway.answers['prompt.replace_queued'] = (_) => const FakeRpcRefusal(
      4009,
      'admission_started',
      {'reason': 'admission_started'},
    );
    gateway.answers['prompt.receipt'] = (_) => {'status': 'started'};

    final result = await cards.editQueued(
      const HermesQueuedTurnEdit(chatId: _chat, turnId: 'adm-2', text: 'x'),
    );

    expect(result.outcome, HermesQueueOutcome.started);
  });

  test('an edit answered after the connection changed is refused', () async {
    final answer = Completer<Object?>();
    final arrived = Completer<void>();
    gateway.answers['prompt.replace_queued'] = (_) {
      arrived.complete();
      return answer.future;
    };

    final edit = cards.editQueued(
      const HermesQueuedTurnEdit(chatId: _chat, turnId: 'adm-2', text: 'x'),
    );
    await arrived.future;
    switchConnection();
    answer.complete({'admission_id': 'adm-4', 'status': 'queued'});

    await expectLater(
      edit,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
  });

  test(
    'an edit or a removal read under another connection is not sent',
    () async {
      final listed = workWhere((work) => work.queueListed);
      await cards.watch('w1', const HermesWorkWatch(chatId: _chat));
      final connection = (await listed).connection;
      final relisted = workWhere(
        (work) => work.queueListed && work.connection != connection,
      );
      switchConnection();

      await expectLater(
        cards.editQueued(
          HermesQueuedTurnEdit(
            chatId: _chat,
            turnId: 'adm-2',
            text: 'x',
            connection: connection,
          ),
        ),
        throwsA(isA<RpcError>()),
      );
      await expectLater(
        cards.removeQueued(
          HermesQueuedTurnRef(
            chatId: _chat,
            turnId: 'adm-2',
            connection: connection,
          ),
        ),
        throwsA(isA<RpcError>()),
      );
      expect(gateway.paramsOf('prompt.replace_queued'), isEmpty);
      expect(gateway.paramsOf('prompt.cancel'), isEmpty);
      // The new connection's queue is read from its gateway.
      expect((await relisted).queue, hasLength(2));
    },
  );

  test('a removal takes the turn out at the gateway', () async {
    gateway.answers['prompt.cancel'] = (_) => {
      'admission_id': 'adm-2',
      'status': 'terminal',
      'outcome': 'cancelled',
    };

    final result = await cards.removeQueued(
      const HermesQueuedTurnRef(chatId: _chat, turnId: 'adm-2'),
    );

    expect(result.outcome, HermesQueueOutcome.done);
    expect(gateway.paramsOf('prompt.cancel').single, {
      'profile': 'default',
      'session_id': 'rt-stored-1',
      'admission_id': 'adm-2',
    });
  });
}
