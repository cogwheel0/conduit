import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart'
    show kConduitHermesPluginName;
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart'
    show HermesDashboardRequestWithdrawn, HermesDashboardUnavailable;
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart'
    show kMaxHermesJsonResponseBytes, kMaxHermesJsonResponseCharacters;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_json_guard.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/services/push_backend.dart';

export 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart'
    show
        kConduitHermesPluginName,
        hermesDeliverWithConduit,
        hermesDeliverIncludesConduit;

/// The mirror repository the Hermes `conduit` plugin is installed from.
const String kConduitHermesPluginRepo = 'cogwheel0/conduit-hermes-push';

/// The mirror commit Conduit installs: the full 40-character hex SHA of a
/// commit in [kConduitHermesPluginRepo].
///
/// MAINTAINERS: bump it to the mirror commit the publish workflow prints
/// with every plugin release. If it is ever empty, or anything but 40 hex
/// characters, Conduit never installs the plugin in one tap: an unpinned
/// dashboard install would run whatever the mirror's default branch holds on
/// the user's server. The copyable command is offered instead, and says that
/// it installs the latest published version.
///
/// This one is plugin 1.2.0, as of #1848.
const String kConduitHermesPluginRef =
    '9973c4eb0059aabc19e981e47df70b77e2125e7b';

/// The plugin version at [kConduitHermesPluginRef]: what an older installed
/// plugin is updated to. MAINTAINERS: change it with the ref, never apart.
const String kConduitHermesPluginVersion = '1.2.0';

/// Whether [ref] pins one mirror commit: exactly 40 lowercase hex
/// characters.
bool hermesPluginRefIsPinned(String ref) =>
    RegExp(r'^[0-9a-f]{40}$').hasMatch(ref);

/// Whether this build pins the plugin it installs ([kConduitHermesPluginRef]).
/// Without a pin there is no one-tap install.
final bool kConduitHermesPluginPinned = hermesPluginRefIsPinned(
  kConduitHermesPluginRef,
);

/// How long a Hermes reply stays watched after Conduit starts it (the
/// plugin's maximum).
const int kConduitHermesWatchTtlSeconds = 21600;

/// Whether [profile] names the default Hermes profile (`~/.hermes`).
bool isDefaultHermesProfile(String? profile) =>
    profile == null || profile.isEmpty || profile == 'default';

/// The command that installs and enables the plugin for [profile] (null or
/// `default` for the default profile), then restarts the gateway, or null
/// when [profile] is not a Hermes profile name (lowercase letters, digits,
/// `-` and `_`, starting with a letter or digit, at most 64 characters).
///
/// The profile is shell-quoted. The commit is pinned with `--ref` only when
/// [ref] is a full SHA; otherwise the command installs the latest published
/// version.
String? hermesPluginInstallCommand({
  String? profile,
  String ref = kConduitHermesPluginRef,
}) {
  final flag = _hermesProfileFlag(profile);
  if (flag == null) return null;
  final pin = hermesPluginRefIsPinned(ref) ? ' --ref $ref' : '';
  return 'hermes$flag plugins install $kConduitHermesPluginRepo$pin --enable'
      ' && hermes$flag gateway restart';
}

/// The command that moves [profile]'s installed plugin to [ref], or null
/// when [ref] is not a full SHA (Hermes refuses to move a pinned plugin
/// without one) or [profile] is not a Hermes profile name. A running gateway
/// is not restarted: Hermes says itself when it needs one.
String? hermesPluginUpdateCommand({
  String? profile,
  String ref = kConduitHermesPluginRef,
}) {
  final flag = _hermesProfileFlag(profile);
  if (flag == null || !hermesPluginRefIsPinned(ref)) return null;
  return 'hermes$flag plugins install $kConduitHermesPluginRepo'
      ' --force --ref $ref --enable';
}

/// `hermes`'s flag for [profile], shell-quoted: none for the default one,
/// null when [profile] is not a Hermes profile name.
String? _hermesProfileFlag(String? profile) => isDefaultHermesProfile(profile)
    ? ''
    : HermesConfig.isValidDesktopProfile(profile!)
    ? " -p '$profile'"
    : null;

/// The profile in a `/p/<profile>` API server root, or null.
@visibleForTesting
String? hermesApiProfile(String root) {
  final match = RegExp(r'/p/([a-z0-9][a-z0-9_-]{0,63})/*$')
      .firstMatch(Uri.tryParse(root)?.path ?? '');
  return match?.group(1);
}

/// A push endpoint's HTTP status as the delivery categories Open WebUI's
/// function records, so both servers read the same in the UI.
@visibleForTesting
String? pushStatusCategory(int status) {
  if (status >= 200 && status < 300) return null;
  if (status <= 0) return 'network';
  if (status == 404 || status == 410) return 'gone';
  if (status == 413) return 'too_large';
  if (status == 429) return 'rate_limited';
  if (status >= 500) return 'server_error';
  return 'rejected';
}

/// What the Hermes dashboard REST surface needs to look like for push setup.
abstract interface class HermesDashboardClient {
  /// [beforeSend] is asked right before each send, a retry's too: false
  /// withdraws the request with [HermesDashboardRequestWithdrawn].
  Future<HermesDashboardResponse> request(
    String method,
    String path, {
    Object? body,
    Map<String, dynamic>? query,
    bool Function()? beforeSend,
  });

  /// Whether the gateway behind the dashboard is running.
  Future<bool> gatewayRunning();
  void close();
}

/// [HermesDashboardClient] over a [HermesDesktopApiService].
final class HermesDesktopDashboardClient implements HermesDashboardClient {
  HermesDesktopDashboardClient(this._service);

  final HermesDesktopApiService _service;

  @override
  Future<HermesDashboardResponse> request(
    String method,
    String path, {
    Object? body,
    Map<String, dynamic>? query,
    bool Function()? beforeSend,
  }) => _service.dashboardRequest(
    method,
    path,
    body: body,
    query: query,
    beforeSend: beforeSend,
  );

  @override
  Future<bool> gatewayRunning() async {
    final status = await _service.statusProbe(refresh: true);
    return status['gateway_running'] == true;
  }

  @override
  void close() => _service.close();
}

/// Push through the Hermes `conduit` plugin.
sealed class HermesPushBackend implements PushBackend {
  /// How long reading Hermes's own version may take, body included: a
  /// probe runs under its connection's setup lock.
  static const Duration versionReadDeadline = Duration(seconds: 15);

  /// The `hermes plugins install` command for this connection, or null
  /// when its profile is not one a command can name.
  String? get installCommand;

  /// One op; throws [PushBackendException] for an op error.
  Future<Map<String, Object?>> _op(Map<String, Object?> request);

  Future<PushTestDispatch?> _subscribe(
    PushServerSubscription subscription,
    String? testNonce,
  ) async {
    await _op({'op': 'subscribe', 'sub': subscription.toJson()});
    if (testNonce == null) return null;
    final result = await _op({
      'op': 'test',
      'sid': subscription.sid,
      'nonce': testNonce,
    });
    final status = result['push_status'];
    final code = status is num ? status.toInt() : 0;
    return PushTestDispatch(
      diagnostics: PushServerDiagnostics(
        code: code,
        at: DateTime.now(),
        error: pushStatusCategory(code),
        nonce: testNonce,
      ),
    );
  }

  @override
  Future<PushTestDispatch?> subscribe(
    PushServerSubscription subscription, {
    String? testNonce,
  }) => _subscribe(subscription, testNonce);

  @override
  Future<void> unsubscribe(String sid) async {
    await _op({'op': 'unsubscribe', 'sid': sid});
  }

  /// Subscribes again first: the plugin forgets a device whose endpoint
  /// reported it gone, and subscribing is idempotent.
  @override
  Future<PushTestDispatch> requestTest(
    PushServerSubscription subscription,
    String nonce,
  ) async => (await _subscribe(subscription, nonce))!;

  /// Hermes records nothing per device; a test answers synchronously.
  @override
  Future<PushServerDiagnostics?> diagnose(String sid) async => null;

  /// Marks [sessionId] as Conduit's, so the plugin pushes its reply whatever
  /// platform the session runs as (an API server or a `local` one).
  Future<void> watch(
    String sessionId, {
    int ttl = kConduitHermesWatchTtlSeconds,
  }) async {
    await _op({'op': 'watch', 'session_id': sessionId, 'ttl': ttl});
  }

  /// Ends [sessionId]'s watch, and those on the sessions it was compressed
  /// from (plugin 1.2.0 and newer; an older one answers `unknown_op`): a
  /// voice call answers in it now. A `mobile` session, which pushes with no
  /// watch, is left as it is.
  Future<void> unwatch(String sessionId) async {
    await _op({'op': 'unwatch', 'session_id': sessionId});
  }

  /// The sids subscribed on this profile.
  Future<List<String>> listSids() async {
    final sids = (await _op({'op': 'list'}))['sids'];
    return sids is List ? sids.whereType<String>().toList() : const [];
  }

  /// [body] as a JSON object, or empty when it is not one. It is held to
  /// the size and structure limits of every other Hermes response before it
  /// is decoded.
  static Map<String, Object?> _json(String body) {
    if (body.isEmpty || body.length > kMaxHermesJsonResponseCharacters) {
      return const {};
    }
    try {
      validateHermesJsonSource(body);
      final decoded = jsonDecode(body);
      return decoded is Map ? Map<String, Object?>.from(decoded) : const {};
    } on FormatException {
      return const {};
    }
  }

  static Map<String, Object?> _opResult(Map<String, Object?> json) {
    if (json['ok'] == true) return json;
    final error = json['error'];
    throw PushBackendException(
      PushFailure(
        PushFailureReason.serverRejected,
        detail: error is String ? error : 'invalid_response',
      ),
    );
  }
}

/// The plugin through the gateway API server (`responsesApi` connections):
/// `POST <root>/api/platforms/conduit/events` with the API server key.
final class HermesApiPushBackend extends HermesPushBackend {
  HermesApiPushBackend({required String root, required Dio dio})
    : _root = root.endsWith('/') ? root.substring(0, root.length - 1) : root,
      _dio = dio {
    _dio.options
      ..followRedirects = false
      // Read as it arrives, so a body past the size limit stops there.
      ..responseType = ResponseType.stream
      ..validateStatus = ((_) => true);
  }

  final String _root;
  final Dio _dio;

  /// The request root: the configured URL without a trailing `/v1`, which
  /// keeps a `/p/<profile>` prefix.
  static String rootOf(String baseUrl) {
    var root = baseUrl.trim();
    while (root.endsWith('/')) {
      root = root.substring(0, root.length - 1);
    }
    if (root.endsWith('/v1')) root = root.substring(0, root.length - 3);
    return root;
  }

  @override
  String? get installCommand =>
      hermesPluginInstallCommand(profile: hermesApiProfile(_root));

  /// How long an op may take, its answer's body included: setup sends them
  /// under its connection's lock.
  static const Duration opDeadline = Duration(seconds: 30);

  Future<(int, Map<String, Object?>)> _post(Map<String, Object?> body) async {
    // An answer too slow or past the size limit stops downloading.
    final cancel = CancelToken();
    try {
      return await () async {
        final response = await _dio.post<ResponseBody>(
          '$_root/api/platforms/conduit/events',
          data: jsonEncode(body),
          cancelToken: cancel,
          options: Options(contentType: Headers.jsonContentType),
        );
        return (
          response.statusCode ?? 0,
          HermesPushBackend._json(await _readBounded(response.data)),
        );
      }().timeout(opDeadline);
    } on PushBackendException {
      if (!cancel.isCancelled) cancel.cancel();
      rethrow;
    } on Exception {
      if (!cancel.isCancelled) cancel.cancel();
      // Dio's errors, and the connection failing while the body comes in.
      throw const PushBackendException(
        PushFailure(PushFailureReason.serverUnreachable),
      );
    }
  }

  /// [body] as text, read up to [kMaxHermesJsonResponseBytes]: one longer
  /// than that is refused once it gets there, without reading the rest.
  static Future<String> _readBounded(ResponseBody? body) async {
    if (body == null) return '';
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in body.stream) {
      bytes.add(chunk);
      if (bytes.length > kMaxHermesJsonResponseBytes) {
        throw const PushBackendException(
          PushFailure(
            PushFailureReason.serverRejected,
            detail: 'response_too_large',
          ),
        );
      }
    }
    return utf8.decode(bytes.takeBytes(), allowMalformed: true);
  }

  /// The version Hermes reports on `GET /health` (mirrored under a
  /// `/p/<profile>` prefix), or null when it can't be read within
  /// [HermesPushBackend.versionReadDeadline]: a probe runs under its connection's setup lock.
  Future<String?> _hermesVersion() async {
    // A body nobody reads, refused, past the size limit or too slow, stops
    // downloading.
    final cancel = CancelToken();
    try {
      return await () async {
        final response = await _dio.get<ResponseBody>(
          '$_root/health',
          cancelToken: cancel,
        );
        if ((response.statusCode ?? 0) != 200) {
          cancel.cancel();
          return null;
        }
        final json = HermesPushBackend._json(await _readBounded(response.data));
        return json['version']?.toString();
      }().timeout(HermesPushBackend.versionReadDeadline);
    } on Object {
      if (!cancel.isCancelled) cancel.cancel();
      return null;
    }
  }

  @override
  Future<Map<String, Object?>> _op(Map<String, Object?> request) async {
    final (status, json) = await _post(request);
    if (status == 200) return HermesPushBackend._opResult(json);
    throw PushBackendException(_failureFor(status, json));
  }

  static String? _errorCode(Map<String, Object?> json) {
    final error = json['error'];
    if (error is Map && error['code'] is String) return error['code'] as String;
    if (error is String) return error;
    return null;
  }

  static PushFailure _failureFor(int status, Map<String, Object?> json) {
    final code = _errorCode(json);
    if (status == 401 || status == 403) {
      return PushFailure(
        PushFailureReason.hermesAuthFailed,
        detail: code ?? '$status',
      );
    }
    return PushFailure(
      PushFailureReason.serverRejected,
      detail: code ?? '$status',
    );
  }

  @override
  Future<PushProbe> probe() async {
    final int status;
    final Map<String, Object?> json;
    try {
      (status, json) = await _post({'op': 'hello'});
    } on PushBackendException catch (error) {
      return PushProbe(PushProbeOutcome.failed, failure: error.failure);
    }
    final code = _errorCode(json);
    if (status == 200 && json['ok'] == true) {
      final version = json['version']?.toString();
      return PushProbe.ready(
        pluginVersion: version,
        serverVersion: await _hermesVersion(),
        bundledVersion: kConduitHermesPluginVersion,
        hermesUpdateCommand:
            pushPluginOlder(version, kConduitHermesPluginVersion)
            ? hermesPluginUpdateCommand(profile: hermesApiProfile(_root))
            : null,
      );
    }
    if (status == 503) {
      // platform_unavailable: the plugin is missing, not enabled, or the
      // gateway has not restarted since it was enabled.
      return PushProbe(
        PushProbeOutcome.needsHermesPlugin,
        hermesInstallCommand: installCommand,
      );
    }
    if (status == 404 && code == null) {
      // No platform event route at all: Hermes predates it.
      return const PushProbe(PushProbeOutcome.serverTooOld);
    }
    return PushProbe(
      PushProbeOutcome.failed,
      failure: _failureFor(status, json),
    );
  }

  @override
  Future<void> install() => Future.error(
    const PushBackendException(
      PushFailure(PushFailureReason.installFailed, detail: 'use_command'),
    ),
  );

  @override
  void close() => _dio.close();
}

/// The plugin through the Hermes dashboard (`desktopGateway` connections):
/// `/api/plugins/conduit/v1/…`, behind the dashboard's own sign-in.
///
/// Only the plugin's events route takes a `?profile=`; its hello route
/// answers for the dashboard's own process. The dashboard's plugin hub takes
/// one too. Its install and enable routes always act on the profile the
/// dashboard was started with, so a connection to another profile gets the
/// command (with `-p <profile>`) instead of a one-tap install.
final class HermesDashboardPushBackend extends HermesPushBackend
    implements PushPluginUpdatable {
  HermesDashboardPushBackend({
    required HermesDashboardClient client,
    required this.profile,
    String pluginRef = kConduitHermesPluginRef,
  }) : _client = client,
       _pluginRef = pluginRef;

  final HermesDashboardClient _client;

  /// The Hermes profile this connection uses.
  final String profile;

  /// The mirror commit a one-tap install pins ([kConduitHermesPluginRef]).
  final String _pluginRef;

  static const String _hello = '/api/plugins/conduit/v1/hello';
  static const String _events = '/api/plugins/conduit/v1/events';

  @override
  String? get installCommand =>
      hermesPluginInstallCommand(profile: profile, ref: _pluginRef);

  /// Whether [install] may run: the plugin commit is pinned, and the
  /// connection uses the dashboard's own (default) profile.
  bool get canInstallInOneTap =>
      hermesPluginRefIsPinned(_pluginRef) && isDefaultHermesProfile(profile);

  /// The hub's `?profile=` for this connection: none for the default
  /// profile, which is the dashboard's own.
  Map<String, dynamic>? get _hubQuery =>
      isDefaultHermesProfile(profile) ? null : {'profile': profile};

  Future<HermesDashboardResponse> _request(
    String method,
    String path, {
    Object? body,
    Map<String, dynamic>? query,
    bool Function()? beforeSend,
  }) async {
    try {
      return await _client.request(
        method,
        path,
        body: body,
        query: query,
        beforeSend: beforeSend,
      );
    } on HermesDashboardRequestWithdrawn {
      rethrow;
    } on Exception {
      // Dio's errors, and a cookie session's own (a TimeoutException).
      throw const PushBackendException(
        PushFailure(PushFailureReason.serverUnreachable),
      );
    } on HermesDashboardUnavailable {
      // Not a sign-in problem: this device can't send the dashboard's
      // gateway headers, and signing in again would not change that.
      throw const PushBackendException(
        PushFailure(
          PushFailureReason.serverRejected,
          detail: 'dashboard_unavailable',
        ),
      );
    } on StateError {
      // The dashboard client throws this when its sign-in is missing or
      // expired.
      throw const PushBackendException(
        PushFailure(PushFailureReason.hermesAuthFailed),
        signInNeeded: true,
      );
    }
  }

  @override
  Future<Map<String, Object?>> _op(Map<String, Object?> request) async {
    final response = await _request(
      'POST',
      _events,
      body: request,
      query: {'profile': profile},
    );
    if (response.status == 401 || response.status == 403) {
      throw const PushBackendException(
        PushFailure(PushFailureReason.hermesAuthFailed),
        signInNeeded: true,
      );
    }
    final json = HermesPushBackend._json(response.body);
    if (response.ok || json.containsKey('ok')) {
      return HermesPushBackend._opResult(json);
    }
    throw PushBackendException(
      PushFailure(
        PushFailureReason.serverRejected,
        detail: '${response.status}',
      ),
    );
  }

  /// The plugin's row in the dashboard's plugin hub, `{}` when it has none,
  /// or null when the dashboard has no plugin hub.
  Future<Map<String, Object?>?> _hubRow() async {
    final response = await _request(
      'GET',
      '/api/dashboard/plugins/hub',
      query: _hubQuery,
    );
    if (response.status == 404) return null;
    _checkRead(response);
    final plugins = HermesPushBackend._json(response.body)['plugins'];
    if (plugins is List) {
      for (final row in plugins) {
        if (row is Map && row['name'] == kConduitHermesPluginName) {
          return Map<String, Object?>.from(row);
        }
      }
    }
    return const {};
  }

  /// Throws unless [response] answers what was read.
  static void _checkRead(HermesDashboardResponse response) {
    if (response.status == 401 || response.status == 403) {
      throw const PushBackendException(
        PushFailure(PushFailureReason.hermesAuthFailed),
        signInNeeded: true,
      );
    }
    if (!response.ok) {
      throw PushBackendException(
        PushFailure(
          PushFailureReason.serverRejected,
          detail: '${response.status}',
        ),
      );
    }
  }

  /// [_hubRow] for a probe: null when it can't be read in time.
  Future<Map<String, Object?>?> _rowIfRead() async {
    try {
      return await _hubRow().timeout(HermesPushBackend.versionReadDeadline);
    } on Object {
      return null;
    }
  }

  /// The version the dashboard reports on its public `GET /api/status`, or
  /// null when it can't be read within
  /// [HermesPushBackend.versionReadDeadline].
  Future<String?> _hermesVersion() async {
    try {
      final status = await _request(
        'GET',
        '/api/status',
      ).timeout(HermesPushBackend.versionReadDeadline);
      if (!status.ok) return null;
      return HermesPushBackend._json(status.body)['version']?.toString();
    } on Object {
      return null;
    }
  }

  @override
  Future<PushProbe> probe() async {
    try {
      final hello = await _request('GET', _hello);
      final json = HermesPushBackend._json(hello.body);
      if (hello.ok && json['ok'] == true) {
        final loaded = json['version']?.toString();
        // The dashboard keeps the copy it loaded until Hermes restarts, and
        // it is the one this app talks to; an update replaces the copy on
        // disk, which the hub reads.
        final (row, hermes) = await (_rowIfRead(), _hermesVersion()).wait;
        final onDisk = row?['version']?.toString();
        final enabled = row?['runtime_status'] == 'enabled';
        if (!isDefaultHermesProfile(profile)) {
          // The row is this profile's own copy, which sends its pushes and
          // which the dashboard neither runs nor can replace.
          return PushProbe.ready(
            pluginVersion: loaded,
            serverVersion: hermes,
            bundledVersion: kConduitHermesPluginVersion,
            hermesUpdateCommand:
                enabled && pushPluginOlder(onDisk, kConduitHermesPluginVersion)
                ? hermesPluginUpdateCommand(profile: profile, ref: _pluginRef)
                : null,
          );
        }
        // A copy removed or switched off is none a restart would load.
        final gone = row != null && !enabled;
        final installed = gone ? loaded : onDisk;
        return PushProbe.ready(
          pluginVersion: loaded,
          installedPluginVersion: installed,
          serverVersion: hermes,
          bundledVersion: kConduitHermesPluginVersion,
          pluginUpdatable:
              canInstallInOneTap &&
              !gone &&
              pushPluginOlder(installed ?? loaded, kConduitHermesPluginVersion),
        );
      }
      if (hello.status == 401 || hello.status == 403) {
        return const PushProbe(PushProbeOutcome.signInNeeded);
      }
      if (hello.status != 404) {
        return PushProbe(
          PushProbeOutcome.failed,
          failure: PushFailure(
            PushFailureReason.serverRejected,
            detail: '${hello.status}',
          ),
        );
      }
      final detail = json['detail'];
      final row = await _hubRow();
      if (row == null) {
        // A dashboard without a plugin hub predates dashboard plugins.
        return const PushProbe(PushProbeOutcome.serverTooOld);
      }
      final loaded =
          detail is String && detail.startsWith('No such API endpoint');
      if (loaded && row['runtime_status'] == 'enabled') {
        // Installed and enabled, but the dashboard mounts plugin routes only
        // when it starts.
        return PushProbe(
          PushProbeOutcome.restartHermes,
          hermesInstallCommand: installCommand,
          pluginVersion: row['version']?.toString(),
        );
      }
      return PushProbe(
        PushProbeOutcome.needsHermesPlugin,
        hermesInstallCommand: installCommand,
        canInstallHermesPlugin: canInstallInOneTap,
        pluginVersion: row['version']?.toString(),
      );
    } on PushBackendException catch (error) {
      if (error.signInNeeded) {
        return const PushProbe(PushProbeOutcome.signInNeeded);
      }
      return PushProbe(PushProbeOutcome.failed, failure: error.failure);
    }
  }

  /// Installs the pinned plugin and enables it, or enables an installed
  /// one, then restarts a running gateway. Never forces past Hermes' plugin
  /// scan: a "caution" verdict, a consent request, or any answer that does
  /// not say the plugin is in and enabled comes back as
  /// [PushFailureReason.installFailed] with Hermes' message.
  ///
  /// Refused without a pinned commit ([canInstallInOneTap]) or for another
  /// profile than the dashboard's own: those use the command.
  @override
  Future<void> install() async {
    if (!hermesPluginRefIsPinned(_pluginRef)) {
      throw const PushBackendException(
        PushFailure(PushFailureReason.installFailed, detail: 'unpinned'),
      );
    }
    if (!isDefaultHermesProfile(profile)) {
      throw const PushBackendException(
        PushFailure(PushFailureReason.installFailed, detail: 'use_command'),
      );
    }
    final row = await _hubRow();
    if (row == null) {
      throw const PushBackendException(
        PushFailure(PushFailureReason.installFailed, detail: 'no_plugin_hub'),
      );
    }
    if (row.isEmpty) {
      _checkInstalled(
        await _request(
          'POST',
          '/api/dashboard/agent-plugins/install',
          body: {
            'identifier': kConduitHermesPluginRepo,
            'ref': _pluginRef,
            'enable': true,
            'force': false,
          },
        ),
      );
    } else if (row['runtime_status'] != 'enabled') {
      _checkInstalled(
        await _request(
          'POST',
          '/api/dashboard/agent-plugins/$kConduitHermesPluginName/enable',
        ),
      );
    }
    bool running;
    try {
      running = await _client.gatewayRunning();
    } catch (_) {
      running = false;
    }
    if (running) {
      // Best effort: the dashboard itself still has to restart to mount the
      // plugin's routes, which the caller waits for.
      try {
        await _request(
          'POST',
          '/api/gateway/restart',
          query: {'profile': profile},
        );
      } on PushBackendException {
        // The user restarts Hermes instead.
      }
    }
  }

  /// Moves the installed plugin to [kConduitHermesPluginRef], as
  /// `hermes plugins install … --force --ref` does: Hermes clones that
  /// commit from GitHub, keeps the plugin's state (its subscriptions and
  /// watches live outside the plugin), scans it, and swaps it in. Only for
  /// a dashboard serving the default profile, and only if the plugin's row,
  /// read right before, is enabled and strictly older than [carried]:
  /// another client can still install between that read and Hermes's own
  /// lock, since the install route takes no expected version. With `force`,
  /// Hermes accepts a "caution" scan verdict; a "dangerous" one never
  /// installs. A blocked scan or a consent request throws `update_refused`.
  ///
  /// Hermes is never restarted for it: a gateway no service manages comes
  /// back without the address and session token it was started with.
  @override
  Future<String?> updatePlugin(String carried, bool Function() mayWrite) async {
    if (!canInstallInOneTap || carried != kConduitHermesPluginVersion) {
      return null;
    }
    if (await _servedProfile() != 'default') return null;
    final row = await _hubRow();
    if (row == null ||
        row['runtime_status'] != 'enabled' ||
        !pushPluginOlder(row['version']?.toString(), carried)) {
      return null;
    }
    final HermesDashboardResponse response;
    try {
      response = await _request(
        'POST',
        '/api/dashboard/agent-plugins/install',
        body: {
          'identifier': kConduitHermesPluginRepo,
          'ref': _pluginRef,
          'enable': true,
          'force': true,
        },
        beforeSend: mayWrite,
      );
    } on HermesDashboardRequestWithdrawn {
      return null;
    }
    final json = HermesPushBackend._json(response.body);
    final detail = json['detail'];
    if (json['consent_required'] == true ||
        json['scan_blocked'] == true ||
        (response.status == 400 &&
            detail is String &&
            detail.startsWith(_scanBlocked))) {
      throw const PushBackendException(
        PushFailure(PushFailureReason.installFailed, detail: 'update_refused'),
      );
    }
    _checkInstalled(response);
    final installed = (await _rowIfRead())?['version']?.toString();
    if (pushPluginVersionParts(installed) == null ||
        pushPluginOlder(installed, carried)) {
      throw const PushBackendException(
        PushFailure(PushFailureReason.installFailed, detail: 'not_confirmed'),
      );
    }
    return installed;
  }

  /// How Hermes words a blocked scan (`hermes_cli/plugins_cmd.py`,
  /// `_scan_plugin_tree`), which its install route answers with a 400.
  static const String _scanBlocked = 'Security scan blocked plugin install';

  /// The profile the dashboard serves (`current` of `/api/profiles/active`),
  /// or null when it doesn't say.
  Future<String?> _servedProfile() async {
    final response = await _request('GET', '/api/profiles/active');
    if (response.status == 404) return null;
    _checkRead(response);
    final current = HermesPushBackend._json(response.body)['current'];
    return current is String ? current : null;
  }

  /// Throws unless [response] says the plugin was installed (or enabled):
  /// a 2xx whose body has `"ok": true`, asks for no consent, and did not
  /// leave the plugin disabled.
  static void _checkInstalled(HermesDashboardResponse response) {
    final json = HermesPushBackend._json(response.body);
    final verdict = json['scan_verdict'];
    final succeeded =
        response.ok &&
        json['ok'] == true &&
        json['consent_required'] != true &&
        json['scan_blocked'] != true &&
        json['enabled'] != false;
    if (succeeded) return;
    final message = [json['detail'], json['error']]
        .whereType<String>()
        .firstWhere((text) => text.isNotEmpty, orElse: () => '');
    final String detail;
    if (message.isNotEmpty) {
      detail = message;
    } else if (verdict is String && verdict.isNotEmpty) {
      detail = 'scan_$verdict';
    } else if (json['consent_required'] == true) {
      detail = 'consent_required';
    } else if (json['enabled'] == false) {
      detail = 'not_enabled';
    } else {
      detail = response.ok ? 'invalid_response' : '${response.status}';
    }
    throw PushBackendException(
      PushFailure(PushFailureReason.installFailed, detail: detail),
      signInNeeded: response.status == 401 || response.status == 403,
    );
  }

  @override
  void close() => _client.close();
}
