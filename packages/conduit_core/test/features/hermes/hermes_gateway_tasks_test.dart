import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_tasks.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// Invented values. `${SYNTH_TASK_KEY}` expands to [_expanded] in the
/// merged read only; an inline key and an endpoint are secrets too.
const _reference = r'${SYNTH_TASK_KEY}';
const _expanded = 'synthetic-expanded-task-value-7d21';
const _inline = 'synthetic-inline-task-key-0b3e';
const _endpoint = 'http://10.9.8.7:8491/vision/v1';

const _kestrel = HermesModelChoice(provider: 'harbor-labs', model: 'kestrel');
const _lumen = HermesModelChoice(provider: 'lumen-ai', model: 'lumen-7b');

/// A gateway whose `config.yaml` is [config], with one plugin task. GET
/// `/api/config` answers it expanded (Hermes's `load_config()`), and
/// `?include_defaults=false` as written. GET `/api/model/auxiliary` lists
/// the tasks with their routes from the merged read, as Hermes does. POST
/// `/api/model/set` (scope `auxiliary`) writes as Hermes's
/// `_apply_aux_assignment_sync` does, unless [keeps] is false (a managed
/// install answers ok and saves nothing).
final class _Gateway implements HttpClientAdapter {
  _Gateway(this.config);

  Map<String, Object?> config;
  final env = {'SYNTH_TASK_KEY': _expanded};
  bool keeps = true;

  /// Models the gateway holds for a confirmation, and those it holds again
  /// when the request is confirmed.
  final holds = <String>{};
  final holdsAgain = <String>{};

  /// What POST answers instead of writing, when set.
  int? setStatus;
  String setDetail = 'refused';

  /// The reads as written (counting from 1) that fail.
  final rawReadFails = <int>{};
  var _rawReads = 0;

  /// Changes the stored config just before the next read as written.
  void Function(Map<String, Object?> config)? beforeRawRead;

  /// Changes the stored config right after a write (another writer, or
  /// an administrator's layer winning on the next read).
  void Function(Map<String, Object?> config)? afterSet;

  final sets = <Map<String, Object?>>[];
  final queries = <(String, Map<String, String>)>[];

  static const _plugin = 'synthetic_digest';

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    if (path != '/api/status') {
      queries.add((path, options.uri.queryParameters));
    }
    final (int, Object?) answer = switch ((path, options.method)) {
      ('/api/status', _) => (
        200,
        {'auth_required': false, 'gateway_running': true},
      ),
      ('/api/config', 'GET') => _configRead(options.uri.queryParameters),
      ('/api/model/auxiliary', 'GET') => (200, _listed()),
      ('/api/model/set', 'POST') => _set(
        (options.data is String
                ? jsonDecode(options.data as String)
                : options.data)
            as Map<String, Object?>,
      ),
      _ => (404, {'detail': 'Not Found'}),
    };
    return ResponseBody.fromString(
      jsonEncode(answer.$2),
      answer.$1,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  (int, Object?) _configRead(Map<String, String> query) {
    if (query['include_defaults'] != 'false') {
      return (200, _expand(jsonDecode(jsonEncode(config))));
    }
    _rawReads++;
    beforeRawRead?.call(config);
    beforeRawRead = null;
    return rawReadFails.contains(_rawReads)
        ? (503, {'detail': 'busy $_inline'})
        : (200, jsonDecode(jsonEncode(config)));
  }

  Map<String, Object?> get _aux =>
      (config['auxiliary'] as Map?)?.cast<String, Object?>() ?? {};

  Object? _listed() {
    final merged = _expand(jsonDecode(jsonEncode(_aux))) as Map;
    Map<String, Object?> row(String task) {
      final slot = (merged[task] as Map?) ?? const {};
      return {
        'task': task,
        'provider': slot['provider'] ?? 'auto',
        'model': slot['model'] ?? '',
        'base_url': slot['base_url'] ?? '',
        'reasoning_effort': slot['reasoning_effort'],
      };
    }

    return {
      'tasks': [
        for (final task in kHermesBuiltInTasks) row(task),
        {
          ...row(_plugin),
          'label': 'Daily\ndigest \u0007${'x' * 120}',
          'plugin': 'synthetic-plugin',
          'inherit_from': 'compression',
        },
      ],
      'main': {'provider': 'harbor-labs', 'model': 'kestrel-pro'},
    };
  }

  (int, Object?) _set(Map<String, Object?> body) {
    sets.add(body);
    if (setStatus case final status?) return (status, {'detail': setDetail});
    final model = body['model'] as String? ?? '';
    if (model.isNotEmpty &&
        ((holds.contains(model) && body['confirm_expensive_model'] != true) ||
            holdsAgain.contains(model))) {
      return (
        200,
        {
          'ok': false,
          'confirm_required': true,
          'confirm_message': '!!! EXPENSIVE MODEL WARNING !!!\u0007\nInput',
        },
      );
    }
    if (!keeps) return (200, {'ok': true});
    final aux = {
      for (final MapEntry(:key, :value) in _aux.entries)
        key: (value as Map).cast<String, Object?>(),
    };
    final slots = [...kHermesBuiltInTasks, _plugin];
    final task = body['task'] as String;
    if (task == kHermesResetAllTasks) {
      for (final slot in slots) {
        final s = {...?aux[slot]}
          ..['provider'] = 'auto'
          ..['model'] = ''
          ..remove('reasoning_effort')
          ..remove('base_url')
          ..remove('api_key');
        aux[slot] = s;
      }
    } else {
      final s = {...?aux[task]};
      final provider = body['provider'] as String;
      if (provider != s['provider']) {
        s
          ..remove('base_url')
          ..remove('api_key');
      }
      s
        ..['provider'] = provider
        ..['model'] = model;
      if (body.containsKey('reasoning_effort')) {
        final effort = body['reasoning_effort'];
        if (effort == null) {
          if (task == 'voice_chat') {
            s['reasoning_effort'] = '';
          } else {
            s.remove('reasoning_effort');
          }
        } else {
          s['reasoning_effort'] = effort;
        }
      }
      aux[task] = s;
    }
    config = {...config, 'auxiliary': aux};
    afterSet?.call(config);
    afterSet = null;
    return (200, {'ok': true, 'scope': 'auxiliary'});
  }

  Object? _expand(Object? value) => switch (value) {
    final String text => text.replaceAllMapped(
      RegExp(r'\$\{([^}]+)\}'),
      (m) => env[m[1]] ?? m[0]!,
    ),
    final Map<String, Object?> map => {
      for (final MapEntry(:key, :value) in map.entries) key: _expand(value),
    },
    final List<Object?> list => [for (final item in list) _expand(item)],
    _ => value,
  };
}

/// Slots as a hand-written `config.yaml` holds them: a pin with its own
/// endpoint and a referenced key, a pin with an inline key and an effort,
/// and voice chat with its effort cleared.
Map<String, Object?> _config() => {
  'auxiliary': {
    'vision': {
      'provider': 'harbor-labs',
      'model': 'kestrel',
      'base_url': _endpoint,
      'api_key': _reference,
    },
    'compression': {
      'provider': 'lumen-ai',
      'model': 'lumen-7b',
      'api_key': _inline,
      'reasoning_effort': 'high',
    },
    'voice_chat': {'reasoning_effort': ''},
  },
};

(HermesDesktopApiService, _Gateway) _service([Map<String, Object?>? config]) {
  final gateway = _Gateway(config ?? _config());
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopProfile: 'ops',
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = gateway,
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) =>
          throw StateError('No gateway socket in this test.'),
    ),
  );
  addTearDown(service.close);
  return (service, gateway);
}

final class _Records implements LogSink {
  final lines = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add('$level $scope $message $error');
}

HermesTaskRoute _shown(HermesGatewayTasks tasks, String task) =>
    tasks.tasks.firstWhere((t) => t.key == task).route;

List<({String task, HermesTaskRoute route})> _seen(HermesGatewayTasks t) => [
  for (final task in t.tasks) (task: task.key, route: task.route),
];

void main() {
  late _Records logs;
  setUp(() {
    logs = _Records();
    DebugLogger.sink = logs;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
  });

  test('a read lists the tasks in order, each with the route the config as '
      'written gives it, for the profile; a plugin\'s label is cleaned and '
      'bounded', () async {
    final (service, gateway) = _service({
      'auxiliary': {
        ..._config()['auxiliary']! as Map<String, Object?>,
        // As written: a reference stays text.
        'review': {'provider': 'lumen-ai', 'model': _reference},
        // A level in any case is the level; anything else as written.
        'approval': {
          'provider': 'lumen-ai',
          'model': 'lumen-7b',
          'reasoning_effort': 'FutureMode',
        },
        'mcp': {
          'provider': 'lumen-ai',
          'model': 'lumen-7b',
          'reasoning_effort': 'HIGH',
        },
        'curator': {'provider': 'AUTO', 'model': ''},
        // An effort of its own and no model.
        'kanban_decomposer': {'reasoning_effort': 'high'},
      },
    });

    final tasks = await service.gatewayTasks();

    check(tasks.tasks.map((t) => t.key))
        .deepEquals([...kHermesBuiltInTasks, 'synthetic_digest']);
    check(_shown(tasks, 'vision'))
        .equals(const HermesTaskRoute(choice: _kestrel));
    check(_shown(tasks, 'compression'))
        .equals(const HermesTaskRoute(choice: _lumen, effort: 'high'));
    check(_shown(tasks, 'review')).equals(
      const HermesTaskRoute(
        choice: HermesModelChoice(provider: 'lumen-ai', model: _reference),
      ),
    );
    check(_shown(tasks, 'curator')).equals(const HermesTaskRoute());
    check(_shown(tasks, 'approval').effort).equals('FutureMode');
    check(_shown(tasks, 'mcp').effort).equals('high');
    // Voice chat ships effort none; written blank, it is the main model's.
    check(_shown(tasks, 'voice_chat')).equals(const HermesTaskRoute());
    check(
      readHermesGatewayTasks(
        gateway._listed(),
        const {},
      ).tasks.firstWhere((t) => t.key == 'voice_chat').route,
    ).equals(const HermesTaskRoute(effort: 'none'));
    // On its main route: a model of its own, or an effort other than the
    // one Hermes ships, is not.
    bool onMain(HermesGatewayTasks t, String key) =>
        t.tasks.firstWhere((t) => t.key == key).onMainRoute;
    check(onMain(tasks, 'vision')).isFalse();
    check(onMain(tasks, 'kanban_decomposer')).isFalse();
    check(onMain(tasks, 'curator')).isTrue();
    // Voice chat written blank is the main model's effort, not the none
    // Hermes ships for it.
    check(onMain(tasks, 'voice_chat')).isFalse();
    check(
      onMain(readHermesGatewayTasks(gateway._listed(), const {}), 'voice_chat'),
    ).isTrue();
    final plugin = tasks.tasks.last;
    check(plugin)
      ..has((t) => t.plugin, 'plugin').isTrue()
      ..has((t) => t.inheritsFrom, 'inheritsFrom').equals('compression');
    check(plugin.label!)
      ..startsWith('Daily digest  x')
      ..has((l) => l.runes.length, 'length').equals(kHermesTaskLabelLimit);
    check(tasks.tasks.first.label).isNull();
    // Only the config as written, never the merged read, for the profile.
    for (final (path, query) in gateway.queries) {
      check(query['profile']).equals('ops');
      if (path == '/api/config') {
        check(query['include_defaults']).equals('false');
      }
    }
  });

  test('a reply naming more tasks than Conduit takes is refused whole, never '
      'cut short; repeats and rows that name no task don\'t count', () {
    Map<String, Object?> listed(int count, {List<Object?> extra = const []}) =>
        {
          'tasks': [
            for (var i = 0; i < count; i++) {'task': 'synthetic_task_$i'},
            ...extra,
          ],
        };
    check(readHermesGatewayTasks(listed(kHermesTaskLimit), const {}).tasks)
        .length
        .equals(kHermesTaskLimit);
    check(() => readHermesGatewayTasks(listed(kHermesTaskLimit + 1), const {}))
        .throws<FormatException>();
    check(
      readHermesGatewayTasks(
        listed(
          kHermesTaskLimit,
          extra: [
            {'task': 'synthetic_task_0'},
            {'task': ''},
            'not a task',
            {'label': 'no name'},
          ],
        ),
        const {},
      ).tasks,
    ).length.equals(kHermesTaskLimit);
  });

  group('a change', () {
    test('is sent as Hermes reads it: the main model clears model, endpoint '
        'and effort with an empty model; a model goes as its provider and '
        'model only; an effort only when it changes', () {
      const seen = HermesTaskRoute(choice: _lumen, effort: 'high');
      final table = <(HermesTaskRoute, Map<String, Object?>)>[
        (
          const HermesTaskRoute(),
          {'provider': 'auto', 'model': '', 'reasoning_effort': null},
        ),
        (
          const HermesTaskRoute(choice: _kestrel, effort: 'high'),
          {'provider': 'harbor-labs', 'model': 'kestrel'},
        ),
        (
          const HermesTaskRoute(choice: _lumen, effort: 'low'),
          {
            'provider': 'lumen-ai',
            'model': 'lumen-7b',
            'reasoning_effort': 'low',
          },
        ),
        (
          const HermesTaskRoute(choice: _lumen),
          {
            'provider': 'lumen-ai',
            'model': 'lumen-7b',
            'reasoning_effort': null,
          },
        ),
      ];
      for (final (target, want) in table) {
        check(
          hermesTaskChangeBody('compression', target, seen),
          because: '$target',
        ).deepEquals({'scope': 'auxiliary', 'task': 'compression', ...want});
      }
      check(
        hermesTaskChangeBody(
          'vision',
          const HermesTaskRoute(),
          seen,
          confirmed: true,
        )['confirm_expensive_model'],
      ).equals(true);
      check(kHermesResetTasksBody).deepEquals({
        'scope': 'auxiliary',
        'task': '__reset__',
        'provider': 'auto',
        'model': '',
      });
    });

    test('ends by the read after it, as written', () async {
      // made; not stored (a managed install saves nothing); not known (a
      // 500 cut off); unverified (no read after).
      final (service, gateway) = _service();
      final tasks = await service.gatewayTasks();
      final seen = _shown(tasks, 'vision');

      final made = await service.changeGatewayTask(
        'vision',
        const HermesTaskRoute(choice: _lumen),
        seen: seen,
      );
      check(made.outcome).equals(HermesGatewayModelOutcome.made);
      check(_shown(made.current!, 'vision'))
          .equals(const HermesTaskRoute(choice: _lumen));
      check(gateway.sets.single).deepEquals({
        'scope': 'auxiliary',
        'task': 'vision',
        'provider': 'lumen-ai',
        'model': 'lumen-7b',
      });

      gateway.keeps = false;
      final kept = await service.changeGatewayTask(
        'vision',
        const HermesTaskRoute(),
        seen: const HermesTaskRoute(choice: _lumen),
      );
      check(kept.outcome).equals(HermesGatewayModelOutcome.refused);
      check(kept.reason).equals(HermesGatewayModelReason.notStored);

      gateway.setStatus = 500;
      final cut = await service.changeGatewayTask(
        'vision',
        const HermesTaskRoute(),
        seen: const HermesTaskRoute(choice: _lumen),
      );
      check(cut.outcome).equals(HermesGatewayModelOutcome.unknown);
      check(cut.reason).isNull();

      gateway.setStatus = null;
      gateway.keeps = true;
      gateway.rawReadFails.add(gateway._rawReads + 2);
      final unread = await service.changeGatewayTask(
        'vision',
        const HermesTaskRoute(),
        seen: const HermesTaskRoute(choice: _lumen),
      );
      check(unread.outcome).equals(HermesGatewayModelOutcome.unknown);
      check(unread.reason).equals(HermesGatewayModelReason.unverified);

      // A model asked for with outer spaces is sent trimmed and judged on
      // what was sent.
      final padded = await service.changeGatewayTask(
        'review',
        const HermesTaskRoute(
          choice: HermesModelChoice(
            provider: ' lumen-ai ',
            model: ' lumen-7b ',
          ),
        ),
        seen: _shown(await service.gatewayTasks(), 'review'),
      );
      check(padded.outcome).equals(HermesGatewayModelOutcome.made);

      // Voice chat back on the main model: Hermes writes its effort blank
      // (it ships one), which reads back as the main model's.
      final pinned = await service.changeGatewayTask(
        'voice_chat',
        const HermesTaskRoute(choice: _kestrel),
        seen: _shown(await service.gatewayTasks(), 'voice_chat'),
      );
      check(pinned.outcome).equals(HermesGatewayModelOutcome.made);
      final cleared = await service.changeGatewayTask(
        'voice_chat',
        const HermesTaskRoute(),
        seen: _shown(pinned.current!, 'voice_chat'),
      );
      check(cleared.outcome).equals(HermesGatewayModelOutcome.made);
      check(_shown(cleared.current!, 'voice_chat'))
          .equals(const HermesTaskRoute());

      // An effort as written that Hermes doesn't list stays, and doesn't
      // stop another model; it isn't sent.
      gateway.config = {
        'auxiliary': {
          'triage_specifier': {
            'provider': 'lumen-ai',
            'model': 'lumen-7b',
            'reasoning_effort': 'Turbo',
          },
        },
      };
      final unlisted = await service.changeGatewayTask(
        'triage_specifier',
        const HermesTaskRoute(choice: _kestrel, effort: 'Turbo'),
        seen: const HermesTaskRoute(choice: _lumen, effort: 'Turbo'),
      );
      check(unlisted.outcome).equals(HermesGatewayModelOutcome.made);
      check(gateway.sets.last.containsKey('reasoning_effort')).isFalse();
    });

    test('is refused unsent when the task changed elsewhere, is gone, or '
        'another connection came into use', () async {
      final (service, gateway) = _service();
      final seen = _shown(await service.gatewayTasks(), 'compression');

      gateway.beforeRawRead = (config) {
        ((config['auxiliary']! as Map)['compression']! as Map)['model'] =
            'lumen-8b';
      };
      final elsewhere = await service.changeGatewayTask(
        'compression',
        const HermesTaskRoute(choice: _kestrel, effort: 'high'),
        seen: seen,
      );
      check(elsewhere.reason).equals(HermesGatewayModelReason.changedElsewhere);
      check(elsewhere.current).isNotNull();

      final gone = await service.changeGatewayTask(
        'no_such_task',
        const HermesTaskRoute(choice: _kestrel),
        seen: const HermesTaskRoute(),
      );
      check(gone.reason).equals(HermesGatewayModelReason.changedElsewhere);

      final withdrawn = await service.changeGatewayTask(
        'vision',
        const HermesTaskRoute(),
        seen: const HermesTaskRoute(choice: _kestrel),
        stillCurrent: () => false,
      );
      check(withdrawn.outcome).equals(HermesGatewayModelOutcome.refused);
      check(gateway.sets).isEmpty();
    });

    test('nothing is sent for the main model with an effort, an unknown '
        'effort, a blank or automatic model, or no change', () async {
      final (service, gateway) = _service();
      const seen = HermesTaskRoute(choice: _kestrel);
      for (final target in const [
        HermesTaskRoute(effort: 'high'),
        HermesTaskRoute(choice: _kestrel, effort: 'turbo'),
        HermesTaskRoute(
          choice: HermesModelChoice(provider: 'x', model: ' '),
        ),
        HermesTaskRoute(
          choice: HermesModelChoice(provider: 'auto', model: 'm'),
        ),
        seen,
      ]) {
        final change = await service.changeGatewayTask(
          'vision',
          target,
          seen: seen,
        );
        check(
          change.outcome,
          because: '$target',
        ).equals(HermesGatewayModelOutcome.refused);
      }
      check(gateway.sets).isEmpty();
      check(gateway.queries).isEmpty();
    });

    test('held for a confirmation writes nothing and says why; sent again '
        'confirmed, a second hold is refused', () async {
      final (service, gateway) = _service();
      gateway.holds.add('kestrel-contributor');
      const pick = HermesTaskRoute(
        choice: HermesModelChoice(
          provider: 'harbor-labs',
          model: 'kestrel-contributor',
        ),
      );
      final seen = _shown(await service.gatewayTasks(), 'title_generation');

      final held = await service.changeGatewayTask(
        'title_generation',
        pick,
        seen: seen,
      );
      check(held.outcome).equals(HermesGatewayModelOutcome.confirm);
      check(held.warning).equals('!!! EXPENSIVE MODEL WARNING !!! \nInput');
      check(gateway.sets).length.equals(1);

      final again = await service.changeGatewayTask(
        'title_generation',
        pick,
        seen: seen,
        confirmed: true,
      );
      check(again.outcome).equals(HermesGatewayModelOutcome.made);
      check(gateway.sets.last['confirm_expensive_model']).equals(true);

      gateway.holdsAgain.add('kestrel-other');
      final second = await service.changeGatewayTask(
        'review',
        const HermesTaskRoute(
          choice: HermesModelChoice(
            provider: 'harbor-labs',
            model: 'kestrel-other',
          ),
        ),
        seen: const HermesTaskRoute(),
        confirmed: true,
      );
      // A confirmed pick the gateway holds again is refused, never asked
      // a third time.
      check(second.outcome).equals(HermesGatewayModelOutcome.refused);
      check(second.reason).equals(HermesGatewayModelReason.rejected);
      check(gateway.sets).length.equals(3);
    });

    test(
      'the gateway\'s refusals are told apart and its words not kept',
      () async {
        final (service, gateway) = _service();
        final table = <(int, String, HermesGatewayModelReason)>[
          (
            503,
            'Restart required: abc',
            HermesGatewayModelReason.restartRequired,
          ),
          (
            400,
            'unknown auxiliary task $_inline',
            HermesGatewayModelReason.rejected,
          ),
          (
            403,
            'auxiliary.vision is locked by the system level',
            HermesGatewayModelReason.locked,
          ),
          (409, 'race', HermesGatewayModelReason.failed),
        ];
        for (final (status, detail, reason) in table) {
          gateway
            ..setStatus = status
            ..setDetail = detail;
          final change = await service.changeGatewayTask(
            'vision',
            const HermesTaskRoute(),
            seen: const HermesTaskRoute(choice: _kestrel),
          );
          check(change.reason, because: '$status').equals(reason);
        }
        check(logs.lines.join('\n'))
          ..not((s) => s.contains(_inline))
          ..not((s) => s.contains('locked by'));
      },
    );

    test('a key, an endpoint or an expanded value never reaches a result, a '
        'request or a log', () async {
      final (service, gateway) = _service();
      gateway.rawReadFails.add(3);
      final tasks = await service.gatewayTasks();
      final changes = [
        await service.changeGatewayTask(
          'vision',
          const HermesTaskRoute(choice: _lumen),
          seen: _shown(tasks, 'vision'),
        ),
        await service.changeGatewayTask(
          'compression',
          const HermesTaskRoute(choice: _lumen, effort: 'low'),
          seen: _shown(tasks, 'compression'),
        ),
      ];
      final said = [
        for (final t in tasks.tasks) '${t.key} ${t.label} ${t.route}',
        for (final c in changes) ...[
          '${c.outcome} ${c.reason} ${c.warning}',
          for (final t in c.current?.tasks ?? const <HermesGatewayTask>[])
            '${t.key} ${t.label} ${t.route}',
        ],
        ...gateway.sets.map(jsonEncode),
        ...logs.lines,
      ].join('\n');
      for (final secret in [_expanded, _inline, _endpoint, _reference]) {
        check(said, because: secret).not((s) => s.contains(secret));
      }
    });
  });

  group('Use Main Model for All', () {
    test(
      'clears a task with only an effort of its own, and ends made',
      () async {
        final (service, gateway) = _service({
          'auxiliary': {
            'review': {'reasoning_effort': 'high'},
          },
        });
        final tasks = await service.gatewayTasks();
        check(tasks.tasks.where((t) => !t.onMainRoute).map((t) => t.key))
            .deepEquals(['review']);

        final change = await service.useMainModelForAllTasks(
          seen: _seen(tasks),
        );

        check(change.outcome).equals(HermesGatewayModelOutcome.made);
        check(change.current!.tasks.every((t) => t.onMainRoute)).isTrue();
        check(gateway.sets.single).deepEquals(kHermesResetTasksBody);
      },
    );

    test('sends the reset once, with an empty model, even where the main '
        'model is held for a confirmation; made when every task reads back '
        'on the main model', () async {
      final (service, gateway) = _service();
      gateway.holds.add('kestrel-pro');
      final tasks = await service.gatewayTasks();

      final change = await service.useMainModelForAllTasks(seen: _seen(tasks));

      check(change.outcome).equals(HermesGatewayModelOutcome.made);
      check(gateway.sets.single).deepEquals(kHermesResetTasksBody);
      for (final task in change.current!.tasks) {
        check(
          task.route,
          because: task.key,
        ).equals(hermesMainTaskRoute(task.key));
      }
      // Voice chat is back on the effort it ships.
      check(_shown(change.current!, 'voice_chat'))
          .equals(const HermesTaskRoute(effort: 'none'));
    });

    test('is refused unsent when a task changed elsewhere; not stored when '
        'nothing was kept; not known when only some were', () async {
      final (service, gateway) = _service();
      var tasks = await service.gatewayTasks();
      gateway.beforeRawRead = (config) {
        ((config['auxiliary']! as Map)['vision']! as Map)['model'] = 'other';
      };
      final elsewhere = await service.useMainModelForAllTasks(
        seen: _seen(tasks),
      );
      check(elsewhere.reason).equals(HermesGatewayModelReason.changedElsewhere);
      check(gateway.sets).isEmpty();

      tasks = elsewhere.current!;
      gateway.keeps = false;
      final kept = await service.useMainModelForAllTasks(seen: _seen(tasks));
      check(kept.reason).equals(HermesGatewayModelReason.notStored);

      // The reset lands, then a task reads pinned again (another writer):
      // neither made nor as before.
      gateway
        ..keeps = true
        ..afterSet = (config) {
          ((config['auxiliary']! as Map)['curator']! as Map)
            ..['provider'] = 'harbor-labs'
            ..['model'] = 'kestrel';
        };
      final partly = await service.useMainModelForAllTasks(seen: _seen(tasks));
      check(partly.outcome).equals(HermesGatewayModelOutcome.unknown);
      check(partly.reason).isNull();
      check(gateway.sets).length.equals(2);
    });
  });
}
