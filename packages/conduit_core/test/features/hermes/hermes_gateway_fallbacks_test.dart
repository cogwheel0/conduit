import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_fallbacks.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_settings.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// Invented values. `${SYNTH_FALLBACK_KEY}` expands to [_expanded] in the
/// merged read only; an inline key and an endpoint are secrets too.
const _reference = r'${SYNTH_FALLBACK_KEY}';
const _expanded = 'synthetic-expanded-value-41aa';
const _inline = 'synthetic-inline-key-9c07';
const _endpointA = 'http://10.9.8.7:8491/a/v1';
const _endpointB = 'http://10.9.8.7:8491/b/v1';

const _harbor = HermesModelChoice(
  provider: 'harbor-labs',
  model: 'kestrel-pro',
);
const _lumen = HermesModelChoice(provider: 'lumen-ai', model: 'lumen-7b');
const _delta = HermesModelChoice(
  provider: 'custom:delta',
  model: 'delta-small',
);
const _added = HermesModelChoice(provider: 'lumen-ai', model: 'lumen-reasoner');

/// A gateway whose `config.yaml` is [config]: GET `/api/config` answers it
/// with each `${NAME}` expanded from [env] (Hermes's `load_config()`), and
/// `?include_defaults=false` as written; PUT merges into it (unless
/// [keeps] is false), the list replaced whole.
final class _Gateway implements HttpClientAdapter {
  _Gateway(this.config);

  Map<String, Object?> config;
  final env = {'SYNTH_FALLBACK_KEY': _expanded};
  bool keeps = true;

  /// What PUT answers; anything but 200 leaves the config as it was (a
  /// request cut off, or refused).
  int putStatus = 200;

  /// The reads as written (counting from 1) that fail.
  final rawReadFails = <int>{};
  var _rawReads = 0;

  /// Changes the stored config just before the next read as written is
  /// answered (a writer elsewhere).
  void Function(Map<String, Object?> config)? beforeRawRead;

  final puts = <Object?>[];
  final queries = <Map<String, String>>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    (int, Object?) answer;
    if (path == '/api/status') {
      answer = (200, {'auth_required': false, 'gateway_running': true});
    } else if (path == '/api/config' && options.method == 'GET') {
      queries.add(options.uri.queryParameters);
      if (options.uri.queryParameters['include_defaults'] == 'false') {
        _rawReads++;
        beforeRawRead?.call(config);
        beforeRawRead = null;
        answer = rawReadFails.contains(_rawReads)
            ? (503, {'detail': 'busy $_inline'})
            : (200, jsonDecode(jsonEncode(config)));
      } else {
        answer = (200, _expand(jsonDecode(jsonEncode(config))));
      }
    } else if (path == '/api/config' && options.method == 'PUT') {
      final body = options.data is String
          ? jsonDecode(options.data as String)
          : options.data;
      puts.add(body);
      if (putStatus != 200) {
        answer = (putStatus, {'detail': 'busy'});
      } else if (keeps) {
        config = {...config, ...((body as Map)['config'] as Map).cast()};
        answer = (200, {'ok': true});
      } else {
        answer = (200, {'ok': true});
      }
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

/// Entries as a hand-written `config.yaml` holds them: a reference, an
/// inline key with its own wire, a `key_env`, and one Hermes skips.
Map<String, Object?> _config() => {
  'command_allowlist': ['ls'],
  'fallback_providers': [
    {'provider': 'harbor-labs', 'model': 'kestrel-pro', 'api_key': _reference},
    {
      'provider': 'lumen-ai',
      'model': 'lumen-7b',
      'api_key': _inline,
      'api_mode': 'chat_completions',
    },
    {
      'provider': 'custom:delta',
      'model': 'delta-small',
      'key_env': 'SYNTH_DELTA_KEY',
    },
    'harbor-labs/legacy-string',
  ],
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

void main() {
  late _Records logs;
  setUp(() {
    logs = _Records();
    DebugLogger.sink = logs;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
  });

  test(
    'a read gives the models Hermes uses, in order, as written, for the '
    'profile; an older entry it still tries is shown unless listed',
    () async {
      final (service, gateway) = _service({
        ..._config(),
        'fallback_model': [
          // The same route as a listed entry: Hermes skips it.
          {'provider': 'HARBOR-LABS', 'model': 'Kestrel-Pro'},
          {'provider': 'lumen-ai', 'model': 'lumen-reasoner'},
        ],
      });

      final fallbacks = await service.gatewayFallbacks();

      check(fallbacks.entries).deepEquals([_harbor, _lumen, _delta]);
      check(fallbacks.legacy).deepEquals([_added]);
      check(gateway.queries).isNotEmpty();
      for (final query in gateway.queries) {
        check(query)
          ..['include_defaults'].equals('false')
          ..['profile'].equals('ops');
      }
      // A single entry written as a map is a list of one.
      check(
        readHermesGatewayFallbacks({
          'fallback_providers': {'provider': 'lumen-ai', 'model': 'lumen-7b'},
        }).entries,
      ).deepEquals([_lumen]);
    },
  );

  test('entries are compared in full, as Hermes reads them back: a map\'s '
      'keys in any order, 1 and 1.0 alike, no key as no list', () {
    final entry = {
      'provider': 'lumen-ai',
      'model': 'lumen-7b',
      'base_url': _endpointA,
      'weight': 1,
      'extra': {
        'a': [1, 2.5],
        'z': true,
      },
    };
    final reordered = {
      'extra': {
        'z': true,
        'a': [1.0, 2.5],
      },
      'weight': 1.0,
      'base_url': _endpointA,
      'model': 'lumen-7b',
      'provider': 'lumen-ai',
    };
    check(hermesFallbackValuesEqual([entry, 'x/y'], [reordered, 'x/y']))
        .isTrue();
    check(hermesFallbackValuesEqual(entry, [reordered])).isTrue();
    check(hermesFallbackValuesEqual(null, const <Object?>[])).isTrue();
    check(
      hermesFallbackValuesEqual(
        [entry],
        [
          {...entry, 'base_url': _endpointB},
        ],
      ),
    ).isFalse();
    check(hermesFallbackValuesEqual([entry, 'x/y'], ['x/y', entry])).isFalse();
  });

  group('a change', () {
    test('keeps each entry exactly as written, by the place it was shown at: '
        'a reference stays a reference after a reorder, a remove and an '
        'add, and no value of the merged read is ever sent', () async {
      final (service, gateway) = _service();

      final change = await service.changeGatewayFallbacks(
        const [
          HermesFallbackKept(2),
          HermesFallbackKept(0),
          HermesFallbackAdded(_added),
        ],
        seen: const [_harbor, _lumen, _delta],
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.made);
      check(change.current?.entries)
          .isNotNull()
          .deepEquals([_delta, _harbor, _added]);
      check(gateway.puts.single as Map<String, Object?>).deepEquals({
        'config': {
          'fallback_providers': [
            {
              'provider': 'custom:delta',
              'model': 'delta-small',
              'key_env': 'SYNTH_DELTA_KEY',
            },
            {
              'provider': 'harbor-labs',
              'model': 'kestrel-pro',
              'api_key': _reference,
            },
            // Hermes resolves an added model's endpoint and key from its
            // provider.
            {'provider': 'lumen-ai', 'model': 'lumen-reasoner'},
            // Hermes skips it; it stays as written.
            'harbor-labs/legacy-string',
          ],
        },
      });
      check(jsonEncode(gateway.puts)).not((it) => it.contains(_expanded));
      // The read after it is the one as written too.
      check(gateway.queries.last)
          .has((q) => q['include_defaults'], 'include_defaults')
          .equals('false');
    });

    test('with none written (most installs) starts from an empty list: a '
        'first model is added, and removing the last is made', () async {
      final (service, gateway) = _service({'command_allowlist': <Object?>[]});

      check((await service.gatewayFallbacks()).entries).isEmpty();
      final first = await service.changeGatewayFallbacks(const [
        HermesFallbackAdded(_added),
      ], seen: const []);
      check(first.outcome).equals(HermesGatewaySettingOutcome.made);
      check(gateway.puts.single as Map<String, Object?>).deepEquals({
        'config': {
          'fallback_providers': [
            {'provider': 'lumen-ai', 'model': 'lumen-reasoner'},
          ],
        },
      });

      final last = await service.changeGatewayFallbacks(
        const [],
        seen: const [_added],
      );
      check(last.outcome).equals(HermesGatewaySettingOutcome.made);
      check(last.current?.entries).isNotNull().isEmpty();
    });

    test('of two entries that share a model under different endpoints '
        'moves each with its own', () async {
      final (service, gateway) = _service({
        'fallback_providers': [
          {'provider': 'lumen-ai', 'model': 'lumen-7b', 'base_url': _endpointA},
          {
            'provider': 'lumen-ai',
            'model': 'lumen-7b',
            'base_url': _endpointB,
            'api_key': _inline,
          },
        ],
      });

      final change = await service.changeGatewayFallbacks(
        const [HermesFallbackKept(1), HermesFallbackKept(0)],
        seen: const [_lumen, _lumen],
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.made);
      check(
        ((gateway.puts.single as Map)['config'] as Map)['fallback_providers'],
      ).isA<List<Object?>>().deepEquals([
        {
          'provider': 'lumen-ai',
          'model': 'lumen-7b',
          'base_url': _endpointB,
          'api_key': _inline,
        },
        {'provider': 'lumen-ai', 'model': 'lumen-7b', 'base_url': _endpointA},
      ]);
    });

    test('swapping two entries that share a model is judged by the entries '
        'themselves: not kept is not stored, cut off is not known, kept is '
        'made', () async {
      Map<String, Object?> two() => {
        'fallback_providers': [
          {'provider': 'lumen-ai', 'model': 'lumen-7b', 'base_url': _endpointA},
          {
            'provider': 'lumen-ai',
            'model': 'lumen-7b',
            'base_url': _endpointB,
            'api_key': _inline,
          },
        ],
      };
      const swap = [HermesFallbackKept(1), HermesFallbackKept(0)];

      final (notKept, notKeptGateway) = _service(two());
      notKeptGateway.keeps = false;
      final lost = await notKept.changeGatewayFallbacks(
        swap,
        seen: const [_lumen, _lumen],
      );
      check(lost.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(lost.reason).equals(HermesGatewaySettingReason.notStored);

      final (cutOff, cutOffGateway) = _service(two());
      cutOffGateway.putStatus = 502;
      final unknown = await cutOff.changeGatewayFallbacks(
        swap,
        seen: const [_lumen, _lumen],
      );
      check(unknown.outcome).equals(HermesGatewaySettingOutcome.unknown);

      final (kept, _) = _service(two());
      final made = await kept.changeGatewayFallbacks(
        swap,
        seen: const [_lumen, _lumen],
      );
      check(made.outcome).equals(HermesGatewaySettingOutcome.made);
      check(made.current?.entries).isNotNull().deepEquals([_lumen, _lumen]);
    });

    test('an added model is taken as Hermes reads it, without outer '
        'spaces: one already listed is refused, another is written '
        'trimmed', () async {
      final (service, gateway) = _service();

      final listed = await service.changeGatewayFallbacks(
        const [
          HermesFallbackKept(0),
          HermesFallbackKept(1),
          HermesFallbackKept(2),
          HermesFallbackAdded(
            HermesModelChoice(provider: ' lumen-ai ', model: 'lumen-7b '),
          ),
        ],
        seen: const [_harbor, _lumen, _delta],
      );
      check(listed.reason).equals(HermesGatewaySettingReason.notAllowed);
      check(gateway.puts).isEmpty();

      final added = await service.changeGatewayFallbacks(
        const [
          HermesFallbackKept(0),
          HermesFallbackAdded(
            HermesModelChoice(provider: ' lumen-ai', model: 'lumen-reasoner\t'),
          ),
        ],
        seen: const [_harbor, _lumen, _delta],
      );
      check(added.outcome).equals(HermesGatewaySettingOutcome.made);
      check(
        (((gateway.puts.single as Map)['config'] as Map)['fallback_providers']
            as List)[1],
      ).isA<Map<Object?, Object?>>().deepEquals({
        'provider': 'lumen-ai',
        'model': 'lumen-reasoner',
      });
    });

    test('is refused, unsent, when the list changed after it was shown: an '
        'entry added elsewhere is never merged', () async {
      final (service, gateway) = _service();
      gateway.beforeRawRead = (config) {
        (config['fallback_providers']! as List).insert(1, {
          'provider': 'lumen-ai',
          'model': 'lumen-reasoner',
        });
      };

      final change = await service.changeGatewayFallbacks(
        const [HermesFallbackKept(1), HermesFallbackKept(0)],
        seen: const [_harbor, _lumen, _delta],
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(change.reason).equals(HermesGatewaySettingReason.changedElsewhere);
      check(change.current?.entries)
          .isNotNull()
          .deepEquals([_harbor, _added, _lumen, _delta]);
      check(gateway.puts).isEmpty();
    });

    test('that the request can not make is refused before anything is '
        'read', () async {
      final ten = [
        for (var i = 0; i < 10; i++)
          HermesModelChoice(provider: 'harbor-labs', model: 'm$i'),
      ];
      final (service, gateway) = _service({
        'fallback_providers': [
          for (final c in ten) {'provider': c.provider, 'model': c.model},
        ],
      });
      final keep = [for (var i = 0; i < 10; i++) HermesFallbackKept(i)];

      for (final (rows, reason) in [
        // An eleventh, once one is added.
        (
          [...keep, const HermesFallbackAdded(_added)],
          HermesGatewaySettingReason.outOfRange,
        ),
        // A place kept twice, one never shown, a model listed again.
        (
          const [HermesFallbackKept(0), HermesFallbackKept(0)],
          HermesGatewaySettingReason.notAllowed,
        ),
        (const [HermesFallbackKept(10)], HermesGatewaySettingReason.notAllowed),
        (
          [
            const HermesFallbackKept(0),
            HermesFallbackAdded(
              HermesModelChoice(provider: 'harbor-labs', model: 'm0'),
            ),
          ],
          HermesGatewaySettingReason.notAllowed,
        ),
      ]) {
        final change = await service.changeGatewayFallbacks(rows, seen: ten);
        check(because: '$reason', change.reason).equals(reason);
      }
      check(gateway.queries).isEmpty();
      check(gateway.puts).isEmpty();
      // A list already past the limit can still be put in order.
      check(
        hermesFallbackRowsProblem(
          [for (var i = 11; i >= 0; i--) HermesFallbackKept(i)],
          [...ten, _lumen, _delta],
        ),
      ).isNull();
    });

    test(
      'whose read as written fails before is refused unsent, never made '
      'from the merged read; one whose read after fails is unverified',
      () async {
        final (service, gateway) = _service();
        gateway.rawReadFails.add(1);

        final before = await service.changeGatewayFallbacks(
          const [HermesFallbackKept(1)],
          seen: const [_harbor, _lumen, _delta],
        );
        check(before.outcome).equals(HermesGatewaySettingOutcome.refused);
        check(before.reason).equals(HermesGatewaySettingReason.failed);
        check(gateway.puts).isEmpty();
        await check(service.gatewayFallbacks()).completes();

        gateway.rawReadFails.add(4);
        final after = await service.changeGatewayFallbacks(
          const [HermesFallbackKept(1)],
          seen: const [_harbor, _lumen, _delta],
        );
        check(after.outcome).equals(HermesGatewaySettingOutcome.unknown);
        check(after.reason).equals(HermesGatewaySettingReason.unverified);
        check(gateway.puts).length.equals(1);
      },
    );

    test('that the gateway answers but does not keep is not stored', () async {
      final (service, gateway) = _service();
      gateway.keeps = false;

      final change = await service.changeGatewayFallbacks(
        const [
          HermesFallbackKept(1),
          HermesFallbackKept(0),
          HermesFallbackKept(2),
        ],
        seen: const [_harbor, _lumen, _delta],
      );

      check(change.outcome).equals(HermesGatewaySettingOutcome.refused);
      check(change.reason).equals(HermesGatewaySettingReason.notStored);
      check(change.current?.entries)
          .isNotNull()
          .deepEquals([_harbor, _lumen, _delta]);
    });

    test('one no longer current right before it goes is withdrawn, '
        'unsent', () async {
      final (service, gateway) = _service();

      final change = await service.changeGatewayFallbacks(
        const [HermesFallbackKept(0)],
        seen: const [_harbor, _lumen, _delta],
        stillCurrent: () => false,
      );

      check(change.reason).equals(HermesGatewaySettingReason.failed);
      check(gateway.puts).isEmpty();
    });
  });

  test('no hidden key reaches a result, an error or a log, on any '
      'ending', () async {
    final (service, gateway) = _service();
    final read = await service.gatewayFallbacks();
    final made = await service.changeGatewayFallbacks(
      const [
        HermesFallbackKept(1),
        HermesFallbackKept(0),
        HermesFallbackKept(2),
      ],
      seen: const [_harbor, _lumen, _delta],
    );
    gateway.rawReadFails.addAll([4, 5]);
    final failed = await service.changeGatewayFallbacks(
      const [HermesFallbackKept(0)],
      seen: const [_lumen, _harbor, _delta],
    );
    await check(service.gatewayFallbacks()).throws<Object>();

    final shown = [
      for (final f in [read, made.current, failed.current]) ...?f?.entries,
      for (final f in [read, made.current, failed.current]) ...?f?.legacy,
    ].map((c) => '${c.provider} ${c.model}').join(' ');
    for (final secret in [_reference, _expanded, _inline, 'SYNTH_DELTA_KEY']) {
      check(because: secret, shown).not((it) => it.contains(secret));
      check(
        because: secret,
        logs.lines.join('\n'),
      ).not((it) => it.contains(secret));
    }
  });
}
