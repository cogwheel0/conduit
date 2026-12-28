import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_settings.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

const _secret = 'synthetic-deleg-key-7f3a';

/// A gateway whose `config.yaml` is [config]: GET `/api/config` answers it
/// with each `${NAME}` reference expanded from [env], as Hermes's
/// `load_config()` does, and `?include_defaults=false` answers it as
/// written. PUT `/api/config` merges into it as the gateway does (unless
/// [keeps] is false: a package-managed install that says ok and saves
/// nothing), and [putStatus] / [readFails] / [rawReadFails] break the calls.
final class _Gateway implements HttpClientAdapter {
  _Gateway(this.config);

  Map<String, Object?> config;
  Map<String, String> env = const {};
  bool keeps = true;

  /// Whether the read as written (`include_defaults=false`) fails.
  bool rawReadFails = false;
  int putStatus = 200;

  /// The reads of `/api/config` (counting from 1) that fail.
  final readFails = <int>{};

  /// Changes the stored config just before the next PUT is answered (a
  /// writer elsewhere).
  void Function(Map<String, Object?> config)? beforePut;

  final requests = <String>[];
  final puts = <Object?>[];
  final queries = <Map<String, String>>[];
  var _reads = 0;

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
      requests.add('${options.method} $path');
      queries.add(options.uri.queryParameters);
    }
    (int, Object?) answer;
    if (path == '/api/status') {
      answer = (200, {'auth_required': false, 'gateway_running': true});
    } else if (path == '/api/config/schema') {
      answer = (
        200,
        {
          'fields': {
            'timezone': {
              'type': 'select',
              'options': ['Africa/Accra', 'Asia/Tokyo', 'Europe/Lisbon'],
            },
            'delegation.api_key': {'type': 'string'},
          },
        },
      );
    } else if (path == '/api/config' &&
        options.method == 'GET' &&
        options.uri.queryParameters['include_defaults'] == 'false') {
      answer = rawReadFails
          ? (503, {'detail': 'busy'})
          : (200, jsonDecode(jsonEncode(config)));
    } else if (path == '/api/config' && options.method == 'GET') {
      _reads++;
      answer = readFails.contains(_reads)
          ? (503, {'detail': 'busy'})
          // Merged with Hermes's defaults: an unset list reads as empty.
          : (
              200,
              _expanded({
                'command_allowlist': <Object?>[],
                ...jsonDecode(jsonEncode(config)) as Map<String, Object?>,
              }),
            );
    } else if (path == '/api/config' && options.method == 'PUT') {
      final body = options.data is String
          ? jsonDecode(options.data as String)
          : options.data;
      puts.add(body);
      beforePut?.call(config);
      beforePut = null;
      if (putStatus == 200 && keeps) {
        config = _merge(config, (body as Map)['config'] as Map);
      }
      answer = (putStatus, {'ok': putStatus == 200, 'detail': 'x: $_secret'});
    } else {
      answer = (404, {'detail': 'Not Found'});
    }
    return ResponseBody.fromString(
      jsonEncode(answer.$2),
      answer.$1,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  Object? _expanded(Object? value) => switch (value) {
    final String text => text.replaceAllMapped(
      RegExp(r'\$\{([^}]+)\}'),
      (m) => env[m[1]] ?? m[0]!,
    ),
    final Map<String, Object?> map => {
      for (final MapEntry(:key, :value) in map.entries) key: _expanded(value),
    },
    final List<Object?> list => [for (final item in list) _expanded(item)],
    _ => value,
  };

  static Map<String, Object?> _merge(Map<String, Object?> into, Map from) {
    final out = Map<String, Object?>.of(into);
    for (final MapEntry(:key, :value) in from.entries) {
      final had = out[key];
      out[key as String] = had is Map<String, Object?> && value is Map
          ? _merge(had, value)
          : value;
    }
    return out;
  }
}

/// The gateway's config merged with defaults, as `GET /api/config` gives it,
/// with secrets beside the settings.
Map<String, Object?> _config() => {
  'model': 'demo-model',
  'model_context_length': 0,
  'timezone': 'Europe/Lisbon',
  'display': {'personality': 'helpful', 'show_reasoning': true},
  'agent': {
    'image_input_mode': 'auto',
    'personalities': {'quiet': 'Say little.'},
  },
  'approvals': {'mode': 'smart', 'timeout': 300},
  'command_allowlist': ['ls'],
  'security': {'redact_secrets': true},
  'checkpoints': {'enabled': false},
  'sessions': {'auto_archive': false, 'auto_archive_days': 3},
  'delegation': {'api_key': _secret},
  'auxiliary': {
    'vision': {'api_key': _secret},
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

HermesGatewaySettingValue _of(List<HermesGatewaySetting> all, String key) =>
    all.firstWhere((s) => s.key == key).value;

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
  }) => lines.add('$message $error');
}

/// A dashboard sign-in's bridge over [config]: GET reads it, PUT answers
/// [putStatus] (401: the sign-in was refused) and honours a withdrawal.
final class _DashboardBridge implements HermesDashboardBridge {
  _DashboardBridge(this.config);

  final Map<String, Object?> config;
  int putStatus = 401;
  var puts = 0;
  var reloads = 0;

  @override
  Future<({int status, String body})> request(
    String method,
    Uri url, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async {
    if (beforeSend?.call() == false) {
      throw const HermesDashboardRequestWithdrawn();
    }
    if (method == 'PUT') {
      puts++;
      return (status: putStatus, body: '{"detail":"no"}');
    }
    if (url.path == '/api/config') {
      return (status: 200, body: jsonEncode(config));
    }
    return (status: 200, body: '{"auth_required":true}');
  }

  @override
  Future<void> reload() async => reloads++;

  @override
  Future<void> close() async {}
}

HermesDesktopApiService _dashboardService(_DashboardBridge bridge) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
    ),
    dashboardBridgeFactory: ({required root, required accessHeaders}) => bridge,
  );
  addTearDown(service.close);
  return service;
}

void main() {
  late _Records logs;
  setUp(() {
    logs = _Records();
    DebugLogger.sink = logs;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
  });

  test(
    'a read keeps only the settings, for the connection\'s profile',
    () async {
      final (service, gateway) = _service({
        ..._config(),
        'agent': {
          'image_input_mode': 'auto',
          'max_turns': 'lots',
          'personalities': {'quiet': 'Say little.'},
          'service_tier': 'cold',
        },
        'approvals': {'mode': 'sometimes', 'timeout': 'soon'},
      });

      final settings = await service.gatewaySettings();

      check(settings.map((s) => s.key))
          .deepEquals(hermesGatewaySettings.map((s) => s.key));
      check(_of(settings, 'timezone'))
          .equals(const HermesGatewaySettingValue.text('Europe/Lisbon'));
      check(_of(settings, 'command_allowlist').items)
          .isNotNull()
          .deepEquals(['ls']);
      // What the gateway holds that is not of the setting's kind is shown as
      // such, not coerced.
      check(_of(settings, 'approvals.mode').unreadable).isTrue();
      check(_of(settings, 'approvals.timeout').unreadable).isTrue();
      // The default model's: automatic context, an effort never set (Hermes
      // then uses medium), and a tier Conduit doesn't offer, as stored.
      check(_of(settings, 'model_context_length'))
          .equals(const HermesGatewaySettingValue.number(0));
      check(_of(settings, 'agent.reasoning_effort'))
          .equals(const HermesGatewaySettingValue.text(''));
      check(_of(settings, 'agent.service_tier'))
          .equals(const HermesGatewaySettingValue.text('cold'));
      check(settings.firstWhere((s) => s.key == 'display.personality').choices)
          .contains('quiet');
      check(settings.firstWhere((s) => s.key == 'timezone').choices)
          .deepEquals(['', 'Africa/Accra', 'Asia/Tokyo', 'Europe/Lisbon']);
      // Nothing else of the reply is kept.
      check(settings.toString()).not((it) => it.contains(_secret));
      for (final setting in settings) {
        check('${setting.value.raw} ${setting.choices}')
            .not((it) => it.contains(_secret));
      }
      check(gateway.queries.every((q) => q['profile'] == 'ops')).isTrue();
    },
  );

  group('a change', () {
    test(
      'sends only its key and is made when the read after shows it',
      () async {
        final (service, gateway) = _service();

        final change = await service.changeGatewaySetting(
          'approvals.timeout',
          const HermesGatewaySettingValue.number(120),
          seen: const HermesGatewaySettingValue.number(300),
        );

        // The context length's own name; 0 (automatic) is taken beside
        // its bounds.
        final pinned = await service.changeGatewaySetting(
          'model_context_length',
          const HermesGatewaySettingValue.number(32768),
          seen: const HermesGatewaySettingValue.number(0),
        );
        final automatic = await service.changeGatewaySetting(
          'model_context_length',
          const HermesGatewaySettingValue.number(0),
          seen: const HermesGatewaySettingValue.number(32768),
        );

        check(change.outcome).equals(HermesGatewaySettingOutcome.made);
        check(change.setting?.value)
            .equals(const HermesGatewaySettingValue.number(120));
        check(pinned.outcome).equals(HermesGatewaySettingOutcome.made);
        check(automatic.outcome).equals(HermesGatewaySettingOutcome.made);
        check(gateway.puts).deepEquals([
          {
            'config': {
              'approvals': {'timeout': 120},
            },
          },
          {
            'config': {'model_context_length': 32768},
          },
          {
            'config': {'model_context_length': 0},
          },
        ]);
      },
    );

    test('is refused, unsent, when the gateway holds another value than the '
        'one shown', () async {
      final (service, gateway) = _service();

      final change = await service.changeGatewaySetting(
        'timezone',
        const HermesGatewaySettingValue.text('Asia/Tokyo'),
        seen: const HermesGatewaySettingValue.text('Africa/Accra'),
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(change.reason).equals(HermesGatewaySettingReason.changedElsewhere);
      check(change.setting?.value)
          .equals(const HermesGatewaySettingValue.text('Europe/Lisbon'));
      check(gateway.puts).isEmpty();
    });

    test('a list is sent whole, and refused when the stored one is not the '
        'list shown', () async {
      final (service, gateway) = _service();

      final made = await service.changeGatewaySetting(
        'command_allowlist',
        HermesGatewaySettingValue.items(['ls', 'git status']),
        seen: HermesGatewaySettingValue.items(['ls']),
      );
      check(made.outcome).equals(HermesGatewaySettingOutcome.made);
      check(gateway.puts.single as Map<String, Object?>).deepEquals({
        'config': {
          'command_allowlist': ['ls', 'git status'],
        },
      });

      final stale = await service.changeGatewaySetting(
        'command_allowlist',
        HermesGatewaySettingValue.items(<String>[]),
        seen: HermesGatewaySettingValue.items(['ls']),
      );
      check(stale.reason).equals(HermesGatewaySettingReason.changedElsewhere);
      check(gateway.puts).length.equals(1);
    });

    test('a value the setting does not take is refused before anything is '
        'sent', () async {
      final (service, gateway) = _service();

      final cases =
          <
            (
              String,
              HermesGatewaySettingValue,
              HermesGatewaySettingValue,
              HermesGatewaySettingReason,
            )
          >[
            (
              'timezone',
              const HermesGatewaySettingValue.text('Not/AZone'),
              const HermesGatewaySettingValue.text('Europe/Lisbon'),
              HermesGatewaySettingReason.timeZoneUnknown,
            ),
            (
              'approvals.timeout',
              const HermesGatewaySettingValue.number(0),
              const HermesGatewaySettingValue.number(300),
              HermesGatewaySettingReason.outOfRange,
            ),
            (
              'sessions.auto_archive_days',
              const HermesGatewaySettingValue.number(3651),
              const HermesGatewaySettingValue.number(3),
              HermesGatewaySettingReason.outOfRange,
            ),
            (
              'command_allowlist',
              HermesGatewaySettingValue.items(['ls', 'ls']),
              HermesGatewaySettingValue.items(['ls']),
              HermesGatewaySettingReason.commandInvalid,
            ),
            (
              'command_allowlist',
              HermesGatewaySettingValue.items(['ls', 'rm -rf a\nb']),
              HermesGatewaySettingValue.items(['ls']),
              HermesGatewaySettingReason.commandInvalid,
            ),
            (
              'model_context_length',
              const HermesGatewaySettingValue.number(512),
              const HermesGatewaySettingValue.number(0),
              HermesGatewaySettingReason.outOfRange,
            ),
            (
              'agent.reasoning_effort',
              const HermesGatewaySettingValue.text('hgih'),
              const HermesGatewaySettingValue.text(''),
              HermesGatewaySettingReason.notAllowed,
            ),
            (
              'approvals.mode',
              const HermesGatewaySettingValue.text('sometimes'),
              const HermesGatewaySettingValue.text('smart'),
              HermesGatewaySettingReason.notAllowed,
            ),
            (
              'checkpoints.enabled',
              const HermesGatewaySettingValue.text('yes'),
              const HermesGatewaySettingValue.flag(false),
              HermesGatewaySettingReason.notAllowed,
            ),
          ];
      for (final (key, value, seen, reason) in cases) {
        final change = await service.changeGatewaySetting(
          key,
          value,
          seen: seen,
        );
        check(because: key, change.reason).equals(reason);
        check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      }
      check(gateway.puts).isEmpty();
    });

    test('that the gateway answers ok but does not keep is refused as not '
        'stored', () async {
      final (service, gateway) = _service();
      gateway.keeps = false;

      final change = await service.changeGatewaySetting(
        'security.redact_secrets',
        const HermesGatewaySettingValue.flag(false),
        seen: const HermesGatewaySettingValue.flag(true),
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(change.reason).equals(HermesGatewaySettingReason.notStored);
      check(change.setting?.value)
          .equals(const HermesGatewaySettingValue.flag(true));
      check(gateway.puts).length.equals(1);
    });

    test('that the gateway refuses (4xx) is refused', () async {
      final (service, gateway) = _service();
      gateway.putStatus = 422;

      final change = await service.changeGatewaySetting(
        'checkpoints.enabled',
        const HermesGatewaySettingValue.flag(true),
        seen: const HermesGatewaySettingValue.flag(false),
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(change.reason).equals(HermesGatewaySettingReason.failed);
      check(gateway.puts).length.equals(1);
    });

    test('with no clear answer takes its outcome from the read after it, '
        'and is never sent again', () async {
      // The gateway kept it, then failed to answer.
      final (kept, keptGateway) = _service();
      keptGateway.beforePut = (config) =>
          (config['checkpoints']! as Map)['enabled'] = true;
      keptGateway.keeps = false;
      keptGateway.putStatus = 502;
      final made = await kept.changeGatewaySetting(
        'checkpoints.enabled',
        const HermesGatewaySettingValue.flag(true),
        seen: const HermesGatewaySettingValue.flag(false),
      );
      check(made.outcome).equals(HermesGatewaySettingOutcome.made);

      // It didn't keep it, and failed to answer: not known, not refused.
      final (lost, lostGateway) = _service();
      lostGateway.putStatus = 502;
      final unknown = await lost.changeGatewaySetting(
        'checkpoints.enabled',
        const HermesGatewaySettingValue.flag(true),
        seen: const HermesGatewaySettingValue.flag(false),
      );
      check(unknown.outcome).equals(HermesGatewaySettingOutcome.unknown);
      check(unknown.reason).isNull();
      check(unknown.setting?.value)
          .equals(const HermesGatewaySettingValue.flag(false));

      // Another writer changed it meanwhile: not known.
      final (raced, racedGateway) = _service();
      racedGateway.beforePut = (config) =>
          (config['sessions']! as Map)['auto_archive_days'] = 9;
      racedGateway.keeps = false;
      final other = await raced.changeGatewaySetting(
        'sessions.auto_archive_days',
        const HermesGatewaySettingValue.number(30),
        seen: const HermesGatewaySettingValue.number(3),
      );
      check(other.outcome).equals(HermesGatewaySettingOutcome.unknown);
      check(other.setting?.value)
          .equals(const HermesGatewaySettingValue.number(9));

      for (final gateway in [keptGateway, lostGateway, racedGateway]) {
        check(gateway.puts).length.equals(1);
      }
    });

    test('of Show Reasoning reaches what Hermes reads first', () async {
      Map<String, Object?> display(Map<String, Object?> local) => {
        ..._config(),
        'display': {
          'personality': 'helpful',
          'show_reasoning': true,
          'platforms': {
            'cli': local,
            'telegram': {'show_reasoning': false},
          },
        },
      };
      // Set with `/reasoning hide` in the terminal, and never set there.
      for (final (local, shown) in [
        ({'show_reasoning': false, 'streaming': true}, false),
        ({'streaming': true}, true),
      ]) {
        final (service, gateway) = _service(display(local));
        final seen = HermesGatewaySettingValue.flag(shown);
        final asked = HermesGatewaySettingValue.flag(!shown);
        check(_of(await service.gatewaySettings(), 'display.show_reasoning'))
            .equals(seen);

        final change = await service.changeGatewaySetting(
          'display.show_reasoning',
          asked,
          seen: seen,
        );

        check(change.outcome).equals(HermesGatewaySettingOutcome.made);
        check(change.setting?.value).equals(asked);
        check(gateway.config['display'] as Map).deepEquals({
          'personality': 'helpful',
          'show_reasoning': !shown,
          'platforms': {
            'cli': {'streaming': true, 'show_reasoning': !shown},
            'telegram': {'show_reasoning': false},
          },
        });
      }
    });

    test('whose read after fails is not known and unverified, even after '
        'an ok', () async {
      final (service, gateway) = _service();
      gateway.readFails.add(2);

      final change = await service.changeGatewaySetting(
        'display.show_reasoning',
        const HermesGatewaySettingValue.flag(false),
        seen: const HermesGatewaySettingValue.flag(true),
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.unknown);
      check(change.reason).equals(HermesGatewaySettingReason.unverified);
      check(change.setting).isNull();
      check(gateway.puts).length.equals(1);
    });

    test('whose read before fails is refused unsent', () async {
      final (service, gateway) = _service();
      gateway.readFails.add(1);

      final change = await service.changeGatewaySetting(
        'display.show_reasoning',
        const HermesGatewaySettingValue.flag(false),
        seen: const HermesGatewaySettingValue.flag(true),
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(change.reason).equals(HermesGatewaySettingReason.failed);
      check(gateway.puts).isEmpty();
    });
  });

  group('a change is sent at most once', () {
    test('a 401 on it is its answer: no reload, no second send', () async {
      final bridge = _DashboardBridge(_config());
      final service = _dashboardService(bridge);

      final change = await service.changeGatewaySetting(
        'checkpoints.enabled',
        const HermesGatewaySettingValue.flag(true),
        seen: const HermesGatewaySettingValue.flag(false),
      );

      check(bridge.puts).equals(1);
      check(bridge.reloads).equals(0);
      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
    });

    test('one no longer current right before it goes is withdrawn, '
        'unsent', () async {
      final bridge = _DashboardBridge(_config())..putStatus = 200;
      final service = _dashboardService(bridge);
      var checks = 0;

      // Still current when asked first, not when the request leaves.
      final change = await service.changeGatewaySetting(
        'checkpoints.enabled',
        const HermesGatewaySettingValue.flag(true),
        seen: const HermesGatewaySettingValue.flag(false),
        stillCurrent: () => ++checks == 1,
      );

      check(bridge.puts).equals(0);
      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(change.reason).equals(HermesGatewaySettingReason.failed);
    });
  });

  test('on a token sign-in, one that stops being current while its headers '
      'are made is withdrawn, unsent', () async {
    final (service, gateway) = _service();
    var checks = 0;

    final change = await service.changeGatewaySetting(
      'checkpoints.enabled',
      const HermesGatewaySettingValue.flag(true),
      seen: const HermesGatewaySettingValue.flag(false),
      stillCurrent: () => ++checks == 1,
    );

    check(gateway.puts).isEmpty();
    check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
    check(change.reason).equals(HermesGatewaySettingReason.failed);
  });

  test('an unreadable value is compared exactly: one changed elsewhere is '
      'refused, the one shown can be replaced', () async {
    Map<String, Object?> holding(Object? timeout) => {
      ..._config(),
      'approvals': {'mode': 'smart', 'timeout': timeout},
    };
    final (service, gateway) = _service(holding('soon'));
    final shown = (await service.gatewaySettings())
        .firstWhere((s) => s.key == 'approvals.timeout')
        .value;
    check(shown.unreadable).isTrue();
    check(shown.fingerprint).isNotNull();
    check('${shown.fingerprint}').not((it) => it.contains('soon'));

    gateway.config = holding('later');
    final stale = await service.changeGatewaySetting(
      'approvals.timeout',
      const HermesGatewaySettingValue.number(60),
      seen: shown,
    );
    check(stale.reason).equals(HermesGatewaySettingReason.changedElsewhere);
    check(gateway.puts).isEmpty();

    gateway.config = holding('soon');
    final repaired = await service.changeGatewaySetting(
      'approvals.timeout',
      const HermesGatewaySettingValue.number(60),
      seen: shown,
    );
    check(repaired.outcome).equals(HermesGatewaySettingOutcome.made);
  });

  group('the always-allowed commands are read as written', () {
    const reference = r'echo token=${SYNTH_ALLOW_TOKEN}';
    const value = 'synthetic-allow-value-5e1d';
    (HermesDesktopApiService, _Gateway) referenced() {
      final (service, gateway) = _service({
        ..._config(),
        'command_allowlist': ['ls', 'git status', reference],
      });
      gateway.env = {'SYNTH_ALLOW_TOKEN': value};
      return (service, gateway);
    }

    test('a reference is shown as its text, read for the profile', () async {
      final (service, gateway) = referenced();

      final settings = await service.gatewaySettings();

      check(_of(settings, 'command_allowlist').items)
          .isNotNull()
          .deepEquals(['ls', 'git status', reference]);
      check(settings.toString()).not((it) => it.contains(value));
      check(gateway.queries.where((q) => q['include_defaults'] == 'false'))
          .every((q) => q['profile'].equals('ops'));
    });

    test(
      'a remove that moves a reference sends its text, never its value '
      '(Hermes keeps a reference only where it is unchanged in place)',
      () async {
        final (service, gateway) = referenced();

        final change = await service.changeGatewaySetting(
          'command_allowlist',
          HermesGatewaySettingValue.items(['git status', reference]),
          seen: HermesGatewaySettingValue.items([
            'ls',
            'git status',
            reference,
          ]),
        );

        check(change.outcome).equals(HermesGatewaySettingOutcome.made);
        check(gateway.puts.single as Map<String, Object?>).deepEquals({
          'config': {
            'command_allowlist': ['git status', reference],
          },
        });
        check(jsonEncode(gateway.puts)).not((it) => it.contains(value));
      },
    );

    test('with none written (most installs), the list reads as empty: a '
        'first command is added, and removing the last is made', () async {
      final (service, gateway) = _service(
        {..._config()}..remove('command_allowlist'),
      );

      final shown = _of(await service.gatewaySettings(), 'command_allowlist');
      check(shown.items).isNotNull().isEmpty();

      final first = await service.changeGatewaySetting(
        'command_allowlist',
        HermesGatewaySettingValue.items(['ls']),
        seen: shown,
      );
      check(first.outcome).equals(HermesGatewaySettingOutcome.made);
      check(gateway.puts.single as Map<String, Object?>).deepEquals({
        'config': {
          'command_allowlist': ['ls'],
        },
      });

      final last = await service.changeGatewaySetting(
        'command_allowlist',
        HermesGatewaySettingValue.items(<String>[]),
        seen: HermesGatewaySettingValue.items(['ls']),
      );
      check(last.outcome).equals(HermesGatewaySettingOutcome.made);

      // One written but not as a list stays unreadable.
      final (written, _) = _service({..._config(), 'command_allowlist': 'ls'});
      check(
        _of(await written.gatewaySettings(), 'command_allowlist').unreadable,
      ).isTrue();
    });

    test('a read as written that fails is never made up from the expanded '
        'one', () async {
      final (service, gateway) = referenced();
      gateway.rawReadFails = true;

      await check(service.gatewaySettings()).throws<Object>();
      final change = await service.changeGatewaySetting(
        'command_allowlist',
        HermesGatewaySettingValue.items(['git status', reference]),
        seen: HermesGatewaySettingValue.items(['ls', 'git status', reference]),
      );
      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(change.reason).equals(HermesGatewaySettingReason.failed);
      check(gateway.puts).isEmpty();
    });
  });

  test('no secret of a reply reaches a log, on any ending', () async {
    final (service, gateway) = _service();
    gateway.putStatus = 422;
    await service.changeGatewaySetting(
      'checkpoints.enabled',
      const HermesGatewaySettingValue.flag(true),
      seen: const HermesGatewaySettingValue.flag(false),
    );
    gateway.putStatus = 502;
    gateway.readFails.add(4);
    await service.changeGatewaySetting(
      'checkpoints.enabled',
      const HermesGatewaySettingValue.flag(true),
      seen: const HermesGatewaySettingValue.flag(false),
    );

    check(logs.lines).isNotEmpty();
    check(logs.lines.join('\n')).not((it) => it.contains(_secret));
  });
}
