@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart'
    as core;
import 'package:conduit_core/features/hermes/providers/hermes_chat_queue_providers.dart';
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
      // Model-facing input (a goal control) that no client shows.
      {..._row('adm-h', 4, 'Goal check-in'), 'display_kind': 'hidden'},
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
    // Before the container goes: a read still out ends with nothing to show.
    addTearDown(() {
      cards.forgetWindow('w1');
      cards.forgetWindow('w2');
    });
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

  test('a window that opens the chat again reads its queue again', () async {
    final listed = workWhere((work) => work.queueListed);
    await cards.watch('w1', const HermesWorkWatch(chatId: _chat));
    await listed;
    cards.unwatch('w1', _chat);
    final resumes = gateway.paramsOf('session.resume').length;

    final again = workWhere((work) => work.queue.length == 1);
    pending = [_row('adm-3', 3, 'And the parking', controls: const [])];
    await cards.watch('w1', const HermesWorkWatch(chatId: _chat));

    expect((await again).queue.single.id, 'adm-3');
    expect(gateway.paramsOf('session.resume'), hasLength(resumes + 1));
  });

  test('a socket that drops while the queue is read again is read once '
      'more', () async {
    final listed = workWhere((work) => work.queueListed);
    await cards.watch('w1', const HermesWorkWatch(chatId: _chat));
    await listed;
    final normal = gateway.answers['session.resume']!;
    final arrived = Completer<void>();
    gateway.answers['session.resume'] = (params) {
      gateway.answers['session.resume'] = normal;
      arrived.complete();
      return Completer<Object?>().future;
    };

    final back = workWhere((work) => work.queueListed);
    await gateway.dropSockets();
    await arrived.future;
    pending = [_row('adm-3', 3, 'And the parking', controls: const [])];
    await gateway.dropSockets();

    expect((await back).queue.single.id, 'adm-3');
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

  test("an edit or a removal while Hermes is out of reach says that it didn't "
      'answer', () async {
    final listed = workWhere((work) => work.queueListed);
    await cards.watch('w1', const HermesWorkWatch(chatId: _chat));
    await listed;
    gateway.refuseSockets = true;
    await gateway.dropSockets();

    final removed = await cards.removeQueued(
      const HermesQueuedTurnRef(chatId: _chat, turnId: 'adm-2'),
    );
    expect(removed.outcome, HermesQueueOutcome.unknown);
    final edited = await cards.editQueued(
      const HermesQueuedTurnEdit(
        chatId: _chat,
        turnId: 'adm-2',
        text: 'Evening ferry times',
        editId: 'edit-1',
      ),
    );
    expect(edited.outcome, HermesQueueOutcome.unknown);
    expect(edited.editId, 'edit-1');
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

  test(
    'a chat whose queue could not be read is read on the next socket',
    () async {
      final listed = workWhere((work) => work.queueListed);
      await cards.watch('w1', const HermesWorkWatch(chatId: _chat));
      await listed;

      // The gateway goes down: the read the drop starts finds no socket, and the
      // queue stays as it was listed.
      gateway.refuseSockets = true;
      await gateway.dropSockets();
      await expectLater(
        (current as HermesDesktopApiService).readQueue('stored-2'),
        throwsA(anything),
      );
      final away = await cards.watch('w1', const HermesWorkWatch(chatId: _chat));
      expect(away.queueListed, isTrue);
      expect(away.queue.map((turn) => turn.id), ['adm-2', 'adm-3']);

      // Back up: another chat's read opens a socket, and this chat is read.
      pending.removeWhere((row) => row['admission_id'] == 'adm-3');
      final back = workWhere((work) => work.queue.length == 1);
      gateway.refuseSockets = false;
      await gateway.onceBack(
        () => (current as HermesDesktopApiService).readQueue('stored-2'),
      );

      expect((await back).queue.single.id, 'adm-2');
    },
  );

  group("the core's chat queue (Flutter's page)", () {
    /// The next queue [test] accepts, of the provider for `stored-1`.
    Future<List<core.HermesQueuedTurn>?> queueWhere(
      bool Function(List<core.HermesQueuedTurn>? turns) test,
    ) {
      final found = Completer<List<core.HermesQueuedTurn>?>();
      final subscription = container.listen(
        hermesChatQueueProvider('stored-1'),
        (_, next) {
          if (test(next) && !found.isCompleted) found.complete(next);
        },
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      return found.future;
    }

    test('lists what the gateway queued, and follows the gateway', () async {
      final listed = await queueWhere((turns) => turns != null);
      expect(listed, const [
        core.HermesQueuedTurn(
          id: 'adm-2',
          text: 'Then list the ferry times',
          submissionId: 'sub-adm-2',
          editable: true,
        ),
        core.HermesQueuedTurn(
          id: 'adm-3',
          text: 'And the parking',
          submissionId: 'sub-adm-3',
        ),
      ]);

      final followed = queueWhere((turns) => turns?.length == 1);
      gateway.event('rt-stored-1', 'session.info', {
        'running': true,
        'pending': [_row('adm-3', 3, 'And the parking', controls: const [])],
      });
      expect((await followed)!.single.id, 'adm-3');
    });

    test('is read again on the next socket', () async {
      await queueWhere((turns) => turns?.length == 2);

      final back = queueWhere((turns) => turns?.length == 1);
      pending = [_row('adm-3', 3, 'And the parking', controls: const [])];
      await gateway.dropSockets();

      expect((await back)!.single.id, 'adm-3');
    });

    test('a read that fails after the gateway listed the queue on the new '
        'socket keeps that listing', () async {
      await queueWhere((turns) => turns?.length == 2);
      final normal = gateway.answers['session.resume']!;
      final answer = Completer<Object?>();
      final arrived = Completer<void>();
      gateway.answers['session.resume'] = (params) {
        gateway.answers['session.resume'] = normal;
        arrived.complete();
        return answer.future;
      };

      // The socket drops: the provider reads the queue again on the next
      // one, and the gateway lists it there before the read answers.
      await gateway.dropSockets();
      await arrived.future;
      final listed = queueWhere((turns) => turns?.length == 1);
      gateway.event('rt-stored-1', 'session.info', {
        'running': true,
        'pending': [_row('adm-3', 3, 'And the parking', controls: const [])],
      });
      await listed;

      answer.complete(
        const FakeRpcRefusal(4001, 'storage_unavailable', {
          'reason': 'storage_unavailable',
        }),
      );
      // A later round trip on the same socket: by its answer, the failed
      // read has been answered and handled.
      await (current as HermesDesktopApiService).readQueue('stored-2');

      expect(
        container
            .read(hermesChatQueueProvider('stored-1'))
            ?.map((turn) => turn.id),
        ['adm-3'],
      );
    });

    test('lists nothing on a gateway without a session authority', () async {
      gateway.ready = <String, Object?>{};
      final subscription = container.listen(
        hermesChatQueueProvider('stored-1'),
        (_, _) {},
      );
      addTearDown(subscription.close);
      // The provider's own read went out first, on the same socket.
      await (current as HermesDesktopApiService).readQueue('stored-1');

      expect(subscription.read(), isNull);
      expect(gateway.paramsOf('session.resume'), hasLength(2));
    });

    test('an edit that fails without saying how answers unknown, under the '
        'id it went out with, and saving again reuses it', () async {
      await queueWhere((turns) => turns != null);
      gateway.answers['prompt.replace_queued'] = (_) =>
          const FakeRpcRefusal(4009, 'queue_full', {'reason': 'queue_full'});
      final queue = container.read(
        hermesChatQueueProvider('stored-1').notifier,
      );

      final first = await queue.edit('adm-2', ' Evening ferry times ');
      expect(first?.outcome, core.HermesQueueOutcome.unknown);
      final sent = gateway.paramsOf('prompt.replace_queued').single;
      expect(sent['submission_id'], first!.submissionId);
      expect(sent['text'], 'Evening ferry times');

      gateway.answers['prompt.replace_queued'] = (_) => {
        'admission_id': 'adm-4',
        'status': 'queued',
      };
      final again = await queue.edit(
        'adm-2',
        'Evening ferry times',
        submissionId: first.submissionId,
      );
      expect(again?.outcome, core.HermesQueueOutcome.done);
      expect(
        gateway.paramsOf('prompt.replace_queued').last['submission_id'],
        first.submissionId,
      );
    });

    test('an edit or a removal answered once another connection is in use '
        'answers nothing', () async {
      await queueWhere((turns) => turns != null);
      final queue = container.read(
        hermesChatQueueProvider('stored-1').notifier,
      );
      final answer = Completer<Object?>();
      final arrived = Completer<void>();
      gateway.answers['prompt.replace_queued'] = (_) {
        arrived.complete();
        return answer.future;
      };
      final edit = queue.edit('adm-2', 'Evening ferry times');
      await arrived.future;

      switchConnection();
      answer.complete({'admission_id': 'adm-4', 'status': 'queued'});
      expect(await edit, isNull);

      // The new connection's list, then a removal it loses the same way.
      await queueWhere((turns) => turns != null);
      final cancelled = Completer<Object?>();
      final asked = Completer<void>();
      gateway.answers['prompt.cancel'] = (_) {
        asked.complete();
        return cancelled.future;
      };
      final removal = queue.remove('adm-3');
      await asked.future;
      switchConnection();
      cancelled.complete({'status': 'terminal', 'outcome': 'cancelled'});
      expect(await removal, isNull);
    });
  });
}
