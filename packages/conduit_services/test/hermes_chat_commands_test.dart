@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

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

/// A Hermes chat's `/` commands, side questions, completions and approval
/// mode, from the window's methods to a Desktop Gateway.
void main() {
  late FakeHermesGateway gateway;
  late ProviderContainer container;
  late EventBus events;
  late HermesCardsService cards;
  late HermesAdminService admin;
  late HermesBackendService current;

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
    admin = HermesAdminService(container);
    addTearDown(admin.dispose);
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

  test("a plan's cost multiplier comes with the model it is against", () async {
    gateway.answers['session.usage'] = (_) => {
      'model': 'synthetic-large',
      'context_used': 1200,
      'context_max': 8000,
    };
    gateway.answers['model.options'] = (_) => {
      'model': 'synthetic-large',
      'provider': 'synthetic',
      'providers': [
        {
          'slug': 'synthetic',
          'name': 'Synthetic',
          'is_current': true,
          'plan_usage': {'kind': 'usage_window', 'plan': 'Harbour'},
          'usage_multipliers': {'synthetic-large': 3},
          'usage_basis': 'synthetic-small',
          'usage_basis_name': 'Synthetic Small',
          'usage_free_models': <String>[],
        },
      ],
    };
    final report = await cards.context(const HermesContextRef(chatId: _chat));
    final plan = report.providerPlan!;
    expect(
      (plan.usageLevel, plan.usageMultiplier, plan.usageBasis),
      (null, 3.0, 'Synthetic Small'),
    );
  });

  test('the / menu lists the commands the gateway offers, with what the '
      'window does for them', () async {
    gateway.answers['commands.catalog'] = (_) => {
      'pairs': [
        ['/btw', 'Ask a side question'],
        ['/clear', 'Clear screen'],
        ['/status', 'Show session status'],
        ['/packing-list', 'Packs a bag'],
      ],
      'commands': {
        '/btw': {'argument_mode': 'text', 'desktop': null},
        '/clear': {'argument_mode': null, 'desktop': 'terminal'},
        '/status': {'argument_mode': null, 'desktop': null},
      },
      'skills': {
        '/packing-list': {'usage': 1, 'origin': 'local'},
      },
    };
    final catalog = await admin.catalog();
    expect(catalog.commands, const <HermesCommandDto>[
      HermesCommandDto(
        name: 'btw',
        description: 'Ask a side question',
        action: 'btw',
        argumentMode: 'text',
      ),
      HermesCommandDto(name: 'status', description: 'Show session status'),
      HermesCommandDto(
        name: 'packing-list',
        description: 'Packs a bag',
        skill: true,
      ),
    ]);
  });

  test(
    'a side question comes with the chat\'s work, then its answer',
    () async {
      gateway.answers['prompt.btw'] = (_) => {'task_id': 'btw_1a2b3c'};
      await cards.watch('w1', const HermesWorkWatch(chatId: _chat));

      final asked = workWhere((work) => work.sideTasks.isNotEmpty);
      final task = await cards.ask(
        const HermesSideTaskStart(
          chatId: _chat,
          kind: 'btw',
          text: 'Which day had the museum?',
        ),
      );
      expect(
        task,
        const HermesSideTaskDto(
          id: 'btw_1a2b3c',
          kind: 'btw',
          prompt: 'Which day had the museum?',
        ),
      );
      expect((await asked).sideTasks, [task]);
      expect(gateway.paramsOf('prompt.btw').single, {
        'profile': 'default',
        'session_id': 'rt-stored-1',
        'text': 'Which day had the museum?',
      });

      final answered = workWhere(
        (work) => work.sideTasks.any((task) => !task.running),
      );
      gateway.event('rt-stored-1', 'btw.complete', {
        'task_id': 'btw_1a2b3c',
        'question': 'Which day had the museum?',
        'text': 'Day one, in the afternoon.',
      });
      expect((await answered).sideTasks, [
        task.copyWith(running: false, text: 'Day one, in the afternoon.'),
      ]);

      final dismissed = workWhere((work) => work.sideTasks.isEmpty);
      expect(
        cards.dismiss(
          const HermesSideTaskRef(chatId: _chat, taskId: 'btw_1a2b3c'),
        ),
        const OkResult(ok: true),
      );
      await dismissed;
    },
  );

  test('a watched chat hears side answers from the connection that '
      'replaced its own', () async {
    gateway.answers['prompt.btw'] = (_) => {'task_id': 'btw_4d5e6f'};
    await cards.watch('w1', const HermesWorkWatch(chatId: _chat));
    current = gatewayService();
    container.invalidate(hermesApiServiceProvider);
    container.read(hermesApiServiceProvider);
    await cards.ask(
      const HermesSideTaskStart(
        chatId: _chat,
        kind: 'btw',
        text: 'Which day had the harbour tour?',
      ),
    );
    final answered = workWhere(
      (work) => work.sideTasks.any((task) => !task.running),
    );
    gateway.event('rt-stored-1', 'btw.complete', {
      'task_id': 'btw_4d5e6f',
      'text': 'Day two.',
    });
    expect((await answered).sideTasks.single.text, 'Day two.');
  });

  test('an @ word is completed in the chat\'s session', () async {
    gateway.answers['complete.path'] = (_) => {
      'items': [
        {'text': '@folder:src/models/', 'display': 'models/', 'meta': 'dir'},
      ],
    };
    final result = await cards.completePath(
      const HermesCompleteRequest(chatId: _chat, text: '@folder:src/mo'),
    );
    expect(result.items, const <HermesCompletionDto>[
      HermesCompletionDto(
        text: '@folder:src/models/',
        display: 'models/',
        meta: 'dir',
      ),
    ]);
    expect(gateway.paramsOf('complete.path').single, {
      'profile': 'default',
      'word': '@folder:src/mo',
      'session_id': 'rt-stored-1',
    });
  });

  test('the approval mode is read and set', () async {
    var mode = 'smart';
    gateway.answers['config.get'] = (_) => {'value': mode};
    gateway.answers['config.set'] = (params) {
      mode = params['value'] as String;
      return {'value': mode};
    };
    expect(
      await admin.approvalMode(),
      const HermesApprovalModeDto(available: true, mode: 'smart'),
    );
    expect(
      await admin.setApprovalMode(const HermesApprovalModeSet(mode: 'manual')),
      const HermesApprovalModeDto(available: true, mode: 'manual'),
    );
    expect(mode, 'manual');
    await expectLater(
      admin.setApprovalMode(const HermesApprovalModeSet(mode: 'always')),
      throwsA(isA<RpcError>()),
    );
  });

  test('the gateway settings carry no secret of the gateway\'s reply, and a '
      'change goes to the connection in use', () async {
    const secret = 'synthetic-deleg-key-7f3a';
    var config = <String, Object?>{
      'timezone': 'Europe/Lisbon',
      'approvals': {'mode': 'smart', 'timeout': 300},
      'delegation': {'api_key': secret},
      'auxiliary': {
        'vision': {'api_key': secret},
      },
    };
    gateway.rest['GET /api/config'] = (_, _) => (200, config);
    gateway.rest['GET /api/config/schema'] = (_, _) => (
      200,
      {
        'fields': {
          'timezone': {
            'options': ['Asia/Tokyo', 'Europe/Lisbon'],
          },
        },
      },
    );
    gateway.rest['PUT /api/config'] = (_, body) {
      final sent = (body! as Map)['config'] as Map;
      config = {
        ...config,
        'approvals': {
          ...config['approvals']! as Map,
          ...sent['approvals'] as Map,
        },
      };
      return (200, {'ok': true});
    };

    final read = await admin.gatewaySettings();
    expect(read.available, isTrue);
    expect(jsonEncode(read.toJson()), isNot(contains(secret)));
    expect(
      read.settings.firstWhere((s) => s.key == 'timezone').value,
      const HermesSettingValueDto(text: 'Europe/Lisbon'),
    );

    final connection = (await admin.connections()).connection;
    final change = await admin.setGatewaySetting(
      HermesSettingSet(
        key: 'approvals.timeout',
        value: const HermesSettingValueDto(number: 60),
        seen: const HermesSettingValueDto(number: 300),
        connection: connection,
      ),
    );
    expect(change.outcome, HermesSettingOutcome.made);
    expect(jsonEncode(change.toJson()), isNot(contains(secret)));
    expect(gateway.restCalls.where((c) => c.$1 == 'PUT').single.$3, {
      'config': {
        'approvals': {'timeout': 60},
      },
    });

    // A read that fails says nothing of what the gateway answered.
    gateway.rest['GET /api/config'] = (_, _) =>
        (500, {'detail': 'config holds $secret'});
    await expectLater(
      admin.gatewaySettings(),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.serverError)
            .having(
              (e) => '${e.args} ${e.debugMessage}',
              'text',
              isNot(contains(secret)),
            ),
      ),
    );
  });

  test('the default model carries no endpoint or key of the gateway\'s '
      'replies, and a change goes to the connection in use', () async {
    const endpoint = 'http://10.9.8.7:8491/v1';
    const secret = 'synthetic-aux-key-41c9';
    var main = {'provider': 'custom', 'model': 'demo-model'};
    gateway.rest['GET /api/model/auxiliary'] = (_, _) => (
      200,
      {
        'tasks': [
          {'task': 'vision', 'base_url': endpoint, 'api_key': secret},
        ],
        'main': main,
      },
    );
    gateway.rest['GET /api/model/info'] = (_, _) =>
        (200, {...main, 'auto_context_length': 131072});
    gateway.answers['model.options'] = (_) => {
      'providers': [
        {
          'slug': 'custom',
          'api_url': endpoint,
          'models': ['demo-model', 'demo-model-2'],
        },
      ],
    };
    gateway.rest['POST /api/model/set'] = (_, body) {
      final sent = body! as Map;
      main = {
        'provider': sent['provider'] as String,
        'model': sent['model'] as String,
      };
      return (200, {'ok': true, ...main, 'base_url': endpoint});
    };

    final read = await admin.gatewayModel();
    expect(read.available, isTrue);
    expect(read.options, hasLength(2));
    expect(read.detectedContextLength, 131072);
    expect(
      jsonEncode(read.toJson()),
      allOf(isNot(contains(endpoint)), isNot(contains(secret))),
    );

    final connection = (await admin.connections()).connection;
    final change = await admin.setGatewayModel(
      HermesGatewayModelSet(
        choice: const HermesGatewayModelChoiceDto(
          provider: 'custom',
          model: 'demo-model-2',
        ),
        seen: read.current,
        connection: connection,
      ),
    );
    expect(change.outcome, HermesModelChangeOutcome.made);
    expect(jsonEncode(change.toJson()), isNot(contains(endpoint)));
    // The endpoint goes to the gateway, from core.
    expect(
      (gateway.restCalls.singleWhere((c) => c.$1 == 'POST').$3!
          as Map)['base_url'],
      endpoint,
    );

    // A read that fails says nothing of what the gateway answered.
    gateway.rest['GET /api/model/auxiliary'] = (_, _) =>
        (500, {'detail': 'holds $secret'});
    await expectLater(
      admin.gatewayModel(),
      throwsA(
        isA<RpcError>().having(
          (e) => '${e.args} ${e.debugMessage}',
          'text',
          isNot(contains(secret)),
        ),
      ),
    );
  });

  test(
    'the background tasks carry no key or endpoint of a task, and a '
    'change and Use Main Model for All go to the connection in use',
    () async {
      const secret = 'synthetic-task-key-5e19';
      const endpoint = 'http://10.9.8.7:8491/vision/v1';
      var aux = <String, Object?>{
        'vision': {
          'provider': 'harbor-labs',
          'model': 'kestrel-pro',
          'base_url': endpoint,
          'api_key': secret,
        },
      };
      final posts = <Object?>[];
      gateway.rest['GET /api/config'] = (uri, _) =>
          uri.queryParameters['include_defaults'] == 'false'
          ? (200, {'auxiliary': aux})
          : (500, {'detail': 'the merged read is never asked for these'});
      gateway.rest['GET /api/model/auxiliary'] = (_, _) => (
        200,
        {
          'tasks': [
            {'task': 'vision', 'base_url': endpoint},
            {'task': 'compression'},
          ],
          'main': {'provider': 'harbor-labs', 'model': 'kestrel-pro'},
        },
      );
      gateway.rest['POST /api/model/set'] = (_, body) {
        posts.add(body);
        final b = body! as Map;
        aux = b['task'] == '__reset__'
            ? {
                'vision': {'provider': 'auto', 'model': ''},
                'compression': {'provider': 'auto', 'model': ''},
              }
            : {
                ...aux,
                b['task'] as String: {
                  'provider': b['provider'],
                  'model': b['model'],
                },
              };
        return (200, {'ok': true});
      };

      final read = await admin.gatewayTasks();
      expect(read.available, isTrue);
      expect(read.tasks.map((t) => t.task), ['vision', 'compression']);
      expect(read.tasks.first.route.choice?.model, 'kestrel-pro');
      expect(
        jsonEncode(read.toJson()),
        allOf(isNot(contains(secret)), isNot(contains(endpoint))),
      );

      final connection = (await admin.connections()).connection;
      final change = await admin.setGatewayTask(
        HermesGatewayTaskSet(
          task: 'compression',
          target: const HermesTaskRouteDto(
            choice: HermesGatewayModelChoiceDto(
              provider: 'lumen-ai',
              model: 'lumen-7b',
            ),
          ),
          seen: read.tasks.last.route,
          connection: connection,
        ),
      );
      expect(change.outcome, HermesModelChangeOutcome.made);
      expect(posts.single, {
        'scope': 'auxiliary',
        'task': 'compression',
        'provider': 'lumen-ai',
        'model': 'lumen-7b',
      });

      final reset = await admin.useMainModelForAllTasks(
        HermesGatewayTasksReset(
          seen: change.current!.tasks,
          connection: connection,
        ),
      );
      expect(reset.outcome, HermesModelChangeOutcome.made);
      expect((posts.last! as Map)['model'], '');
      expect(
        jsonEncode([change.toJson(), reset.toJson()]),
        allOf(isNot(contains(secret)), isNot(contains(endpoint))),
      );
    },
  );

  test('the fallback models carry no hidden key of an entry, and a change '
      'goes to the connection in use, whole, by the place each row was '
      'shown at', () async {
    const secret = 'synthetic-fallback-key-77d1';
    const endpoint = 'http://10.9.8.7:8491/b/v1';
    var written = <Object?>[
      {'provider': 'harbor-labs', 'model': 'kestrel-pro', 'api_key': secret},
      {'provider': 'lumen-ai', 'model': 'lumen-7b', 'base_url': endpoint},
    ];
    gateway.rest['GET /api/config'] = (uri, _) =>
        uri.queryParameters['include_defaults'] == 'false'
        ? (200, {'fallback_providers': written})
        : (500, {'detail': 'the merged read is never asked for these'});
    gateway.rest['PUT /api/config'] = (_, body) {
      written = (((body! as Map)['config'] as Map)['fallback_providers']
          as List<Object?>);
      return (200, {'ok': true});
    };

    final read = await admin.gatewayFallbacks();
    expect(read.available, isTrue);
    expect(read.entries.map((c) => c.model), ['kestrel-pro', 'lumen-7b']);
    expect(
      jsonEncode(read.toJson()),
      allOf(isNot(contains(secret)), isNot(contains(endpoint))),
    );

    final connection = (await admin.connections()).connection;
    final change = await admin.setGatewayFallbacks(
      HermesGatewayFallbacksSet(
        seen: read.entries,
        rows: const [
          HermesFallbackRowDto(from: 1),
          HermesFallbackRowDto(
            added: HermesGatewayModelChoiceDto(
              provider: 'lumen-ai',
              model: 'lumen-reasoner',
            ),
          ),
        ],
        connection: connection,
      ),
    );
    expect(change.outcome, HermesSettingOutcome.made);
    expect(change.current?.entries.map((c) => c.model), [
      'lumen-7b',
      'lumen-reasoner',
    ]);
    expect(
      jsonEncode(change.toJson()),
      allOf(isNot(contains(secret)), isNot(contains(endpoint))),
    );
    expect(written, [
      {'provider': 'lumen-ai', 'model': 'lumen-7b', 'base_url': endpoint},
      {'provider': 'lumen-ai', 'model': 'lumen-reasoner'},
    ]);

    // A row that is neither kept nor added is refused unsent.
    final puts = gateway.restCalls.where((c) => c.$1 == 'PUT').length;
    final odd = await admin.setGatewayFallbacks(
      HermesGatewayFallbacksSet(
        seen: change.current!.entries,
        rows: const [HermesFallbackRowDto()],
        connection: connection,
      ),
    );
    expect(odd.reason, HermesSettingReason.notAllowed);
    expect(gateway.restCalls.where((c) => c.$1 == 'PUT'), hasLength(puts));
  });

  test('a Hermes without a catalog says so, one with every server added '
      'does not', () async {
    var entries = <Object>[];
    gateway.rest['GET /api/mcp/catalog'] = (_, _) => (
      200,
      {'entries': entries, 'diagnostics': <Object>[]},
    );
    expect(await admin.mcpCatalog(), const HermesMcpCatalog(removed: true));

    entries = [
      {'name': 'tide-site', 'transport': 'http', 'installed': true},
    ];
    expect(await admin.mcpCatalog(), const HermesMcpCatalog());
  });

  test('a catalog entry says what adding it runs on Hermes\'s computer', () async {
    gateway.rest['GET /api/mcp/catalog'] = (_, _) => (
      200,
      {
        'entries': [
          {
            'name': 'tide-site',
            'transport': 'http',
            'url': 'https://tides.example/mcp',
            'needs_install': false,
            'installed': false,
          },
          {
            'name': 'tide-tables',
            'transport': 'stdio',
            'command': 'npx',
            'args': ['-y', 'tide-tables-mcp', '--key=\${TIDE_KEY}'],
            'needs_install': false,
            'installed': false,
          },
        ],
      },
    );

    final catalog = await admin.mcpCatalog();
    final byName = {for (final e in catalog.entries) e.name: e};
    expect(byName['tide-site']!.runsOnHost, isFalse);
    expect(byName['tide-site']!.hostCommand, isNull);
    expect(byName['tide-tables']!.runsOnHost, isTrue);
    expect(byName['tide-tables']!.hostSetup, isFalse);
    expect(byName['tide-tables']!.hostCommand, 'npx -y tide-tables-mcp …');
  });
}
