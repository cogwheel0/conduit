import 'dart:convert';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthInterceptor, ApiAuthSnapshot;
import 'package:conduit_core/auth/openwebui_web_sign_in.dart'
    show openWebUiOwnCookieNames;
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/features/integrations/personal_connection_settings.dart';
import 'package:conduit_core/network/conduit_user_agent.dart';
import 'package:conduit_core/services/api_service.dart';

import 'package:conduit_core/utils/binary_text.dart';
import 'package:conduit_core/utils/first_failure.dart';
import 'package:conduit_core/utils/json_normalization.dart';

import '../models/terminal_models.dart';
import 'terminal_list_reads.dart';
import 'terminal_port_preview.dart';

/// The session [server]'s requests name in `X-Session-Id` for
/// [sessionScopeId], empty for none: for Open WebUI's own terminals a saved
/// chat, or outside one a `local:` id Open WebUI reads as no chat
/// ([terminalProxySessionId]); for a direct terminal the scope as it is.
String terminalRequestSessionId(
  TerminalServerInfo server,
  String? sessionScopeId,
) {
  final scope = _stringValue(sessionScopeId);
  if (scope.isEmpty) return '';
  return server.isSystem ? terminalProxySessionId(scope) : scope;
}

/// The first frame on a terminal's socket: the credential, the session the
/// socket belongs to, and for Open WebUI's own terminals the model a
/// terminal made per model is used for.
///
/// The session is the one the terminal's requests name
/// ([terminalRequestSessionId]). Open Terminal 0.19 finds a terminal by its
/// user and that session, from the socket's `X-Session-Id` (which Open
/// WebUI sets from this frame) or else this frame's `chat_id` (a direct
/// terminal's socket has no headers), so a socket naming another reaches
/// none and is closed.
Map<String, dynamic> buildTerminalWebSocketAuthPayload(
  TerminalServerInfo server, {
  required String token,
  required String sessionScopeId,
}) {
  final session = terminalRequestSessionId(server, sessionScopeId);
  return <String, dynamic>{
    'type': 'auth',
    'token': token,
    if (session.isNotEmpty) 'chat_id': session,
    if (server.isSystem) 'model_id': ?server.modelId,
  };
}

/// What a client sends on a terminal's events socket after the auth frame:
/// watch [path] for file changes and, with [ports], report the listening
/// ports. Sending it again replaces the subscription.
Map<String, dynamic> buildTerminalEventsSubscribePayload({
  String? path,
  bool ports = false,
}) => <String, dynamic>{
  'type': 'subscribe',
  'path': ?path,
  if (ports) 'ports': true,
};

/// Reads one frame from a terminal's events socket, or null for a frame that
/// is not an event this app uses.
TerminalEvent? parseTerminalEvent(Object? frame) {
  Object? decoded = frame;
  if (frame is List<int>) {
    decoded = utf8.decode(frame, allowMalformed: true);
  }
  if (decoded is String) {
    try {
      decoded = jsonDecode(decoded);
    } on FormatException {
      return null;
    }
  }
  if (decoded is! Map) return null;
  return switch (decoded['type']) {
    'fs:ready' || 'fs:change' => const TerminalFilesChanged(),
    'ports:change' => TerminalPortsChanged(
      _parseListeningPorts(decoded['ports']),
    ),
    _ => null,
  };
}

List<TerminalListeningPort> _parseListeningPorts(Object? rawPorts) {
  if (rawPorts is! List) {
    return const <TerminalListeningPort>[];
  }

  return rawPorts
      .map((rawPort) {
        final port = _coerceStringKeyedMap(rawPort);
        final parsedPort = int.tryParse(port['port']?.toString() ?? '') ?? 0;
        final parsedPid = int.tryParse(port['pid']?.toString() ?? '');
        return TerminalListeningPort(
          port: parsedPort,
          pid: parsedPid,
          process: _stringValue(port['process']),
        );
      })
      .where((port) => isTerminalPreviewPort(port.port))
      .toList(growable: false);
}

String _trimTrailingSlashes(String value) {
  return value.replaceFirst(RegExp(r'/+$'), '');
}

String _stringValue(dynamic value) => value?.toString().trim() ?? '';

bool _coerceBool(dynamic value, {required bool fallback}) {
  if (value is bool) {
    return value;
  }
  if (value is num) {
    return value != 0;
  }
  if (value is String) {
    final normalized = value.trim().toLowerCase();
    if (normalized == 'true' || normalized == '1') {
      return true;
    }
    if (normalized == 'false' || normalized == '0') {
      return false;
    }
  }
  return fallback;
}

Map<String, dynamic> _coerceStringKeyedMap(dynamic value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return value.map((key, val) => MapEntry(key.toString(), val));
  }
  return <String, dynamic>{};
}

Uint8List _coerceBytes(dynamic data) {
  if (data is Uint8List) {
    return data;
  }
  if (data is List<int>) {
    return Uint8List.fromList(data);
  }
  if (data is List) {
    return Uint8List.fromList(data.cast<int>());
  }
  if (data is String) {
    return Uint8List.fromList(utf8.encode(data));
  }
  return Uint8List(0);
}

DateTime? _parseModifiedAt(dynamic value) {
  if (value == null) {
    return null;
  }
  if (value is String) {
    return DateTime.tryParse(value);
  }
  if (value is int) {
    if (value <= 0) {
      return null;
    }
    if (value >= 1000000000000) {
      return DateTime.fromMillisecondsSinceEpoch(value);
    }
    return DateTime.fromMillisecondsSinceEpoch(value * 1000);
  }
  if (value is num) {
    return _parseModifiedAt(value.toInt());
  }
  return null;
}

Map<String, dynamic> _cloneSettings(Map<String, dynamic> settings) {
  if (settings.isEmpty) {
    return <String, dynamic>{};
  }
  return normalizeJsonLikeMap(settings);
}

bool _isConfigEnabled(Map<String, dynamic> server) {
  final config = server['config'];
  if (config is Map && config.containsKey('enable')) {
    return _coerceBool(config['enable'], fallback: true);
  }
  return true;
}

/// [value] is a terminal's `contexts` (Open WebUI 0.13.3 and older), and
/// [scope] the scope of a terminal template (0.13.4 and later), where a
/// `chat` scope gives each saved chat its own machine.
({bool available, bool requiresSavedChat}) parseTerminalChatContextForTest(
  Object? value, {
  Object? scope,
}) {
  final contexts = _coerceStringKeyedMap(value);
  final chatContext = contexts['chat'];
  final chatConfig = _coerceStringKeyedMap(chatContext);
  return (
    available: chatContext != false,
    requiresSavedChat:
        chatConfig['context_id']?.toString() == 'chat_id' || scope == 'chat',
  );
}

/// [value], a path as typed, in the form paths are compared and sent in.
String normalizeTerminalPath(String value) => _terminalPathOf(value.trim());

String _terminalPathOf(String value) {
  // Under a root of `/` the machine is no Windows, and a `\` is part of a name.
  var normalized = value.startsWith('/') ? value : value.replaceAll('\\', '/');
  normalized = normalized.replaceAll(RegExp(r'/+'), '/');
  if (normalized.isEmpty) {
    return '/';
  }
  return normalized;
}

/// [value], a folder as the machine names it, ending in a `/`.
String ensureTerminalDirectoryPath(String value) {
  final normalized = _terminalPathOf(value);
  return normalized.endsWith('/') ? normalized : '$normalized/';
}

String joinTerminalPath(
  String directory,
  String name, {
  bool directoryResult = false,
}) {
  final base = ensureTerminalDirectoryPath(directory);
  final combined = _terminalPathOf('$base${name.trim()}');
  return directoryResult ? ensureTerminalDirectoryPath(combined) : combined;
}

String parentTerminalPath(String value) {
  final normalized = normalizeTerminalPath(value);
  final withoutTrailingSlash = normalized.endsWith('/') && normalized.length > 1
      ? normalized.substring(0, normalized.length - 1)
      : normalized;

  final windowsDriveMatch = RegExp(r'^[A-Za-z]:$')
      .firstMatch(withoutTrailingSlash);
  if (withoutTrailingSlash == '/' || windowsDriveMatch != null) {
    return ensureTerminalDirectoryPath(withoutTrailingSlash);
  }

  final index = withoutTrailingSlash.lastIndexOf('/');
  if (index <= 0) {
    return '/';
  }

  return ensureTerminalDirectoryPath(withoutTrailingSlash.substring(0, index));
}

String _buildSystemTerminalProxyBaseUrl(
  String apiBaseUrl,
  String systemRoot,
  String systemServerId,
) {
  final base = _trimTrailingSlashes(apiBaseUrl);
  return '$base$systemRoot/$systemServerId';
}

const _terminalsRoot = '/api/v1/terminals';
const _machinesRoot = '/api/v1/machines';

String _toWebSocketBaseUrl(String baseUrl) {
  final trimmed = _trimTrailingSlashes(baseUrl);
  if (trimmed.startsWith('https://')) {
    return 'wss://${trimmed.substring('https://'.length)}';
  }
  if (trimmed.startsWith('http://')) {
    return 'ws://${trimmed.substring('http://'.length)}';
  }
  return trimmed;
}

TerminalServerInfo? _resolveSelectedServer(
  List<TerminalServerInfo> servers,
  String? selectedTerminalId,
) {
  final explicitSelection = _stringValue(selectedTerminalId);
  if (explicitSelection.isNotEmpty) {
    for (final server in servers) {
      if (server.selectionId == explicitSelection ||
          server.systemServerId == explicitSelection) {
        return server;
      }
    }
  }

  for (final server in servers) {
    if (server.isDirect && server.selectedEnabled) {
      return server;
    }
  }
  return null;
}

Map<String, dynamic> _applyDirectTerminalSelection(
  Map<String, dynamic> settings,
  String? selectedSelectionId,
) {
  final updatedSettings = _cloneSettings(settings);
  final rawServers = effectivePersonalServerList(
    updatedSettings,
    PersonalConnectionKind.terminal.settingsKey,
  );
  final updatedServers = <dynamic>[];
  for (final rawServer in rawServers) {
    final server = _coerceStringKeyedMap(rawServer);
    if (server.isEmpty) {
      updatedServers.add(rawServer);
      continue;
    }

    final url = _stringValue(server['url']);
    if (url.isEmpty) {
      updatedServers.add(server);
      continue;
    }

    server['enabled'] =
        selectedSelectionId != null && selectedSelectionId == url;
    updatedServers.add(server);
  }

  writeEffectivePersonalServerList(
    updatedSettings,
    PersonalConnectionKind.terminal.settingsKey,
    updatedServers,
  );
  return updatedSettings;
}

@visibleForTesting
String buildSystemTerminalProxyBaseUrlForTest(
  String apiBaseUrl,
  String systemServerId, {
  String systemRoot = _terminalsRoot,
}) {
  return _buildSystemTerminalProxyBaseUrl(
    apiBaseUrl,
    systemRoot,
    systemServerId,
  );
}

@visibleForTesting
String toWebSocketBaseUrlForTest(String baseUrl) {
  return _toWebSocketBaseUrl(baseUrl);
}

@visibleForTesting
Map<String, dynamic> applyDirectTerminalSelectionForTest(
  Map<String, dynamic> settings,
  String? selectedSelectionId,
) {
  return _applyDirectTerminalSelection(settings, selectedSelectionId);
}

/// The largest file a preview loads. It is held whole, and once more as base64
/// on its way to the Mac's window. Download has no limit.
const int kTerminalPreviewMaxBytes = 50 * 1024 * 1024;

TerminalServerInfo? resolveSelectedTerminalServerForTest(
  List<TerminalServerInfo> servers,
  String? selectedTerminalId,
) {
  return _resolveSelectedServer(servers, selectedTerminalId);
}

class TerminalService {
  TerminalService(this.api);

  final ApiService api;
  late final _listReads = TerminalListReads(api, _readAvailableServers);

  /// Uses the selected terminal's existing credentials and chat context for
  /// Computer endpoints, including personal connections and server proxies.
  Future<Response<dynamic>> requestComputer(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
    String method = 'GET',
    Object? data,
    Map<String, dynamic>? queryParameters,
    ResponseType? responseType,
  }) {
    final scope = isSavedTerminalChatScopeId(sessionScopeId)
        ? sessionScopeId
        : null;
    return server.isSystem
        ? _requestSystem(
            server,
            '${server.systemRoot}/${Uri.encodeComponent(server.systemServerId!)}/$path',
            method: method,
            data: data,
            queryParameters: queryParameters,
            responseType: responseType,
            sessionScopeId: scope,
          )
        : _requestDirect(
            server,
            '/$path',
            method: method,
            data: data,
            queryParameters: queryParameters,
            responseType: responseType,
            sessionScopeId: scope,
          );
  }

  String get _apiBaseUrl => _trimTrailingSlashes(api.baseUrl);

  String? get _authToken {
    final token = api.authToken?.trim();
    if (token == null || token.isEmpty) {
      return null;
    }
    return token;
  }

  List<TerminalServerInfo> parseDirectTerminalServers(
    Map<String, dynamic> settings,
  ) {
    final rawServers = effectivePersonalServerList(
      settings,
      PersonalConnectionKind.terminal.settingsKey,
    );
    final parsed = <TerminalServerInfo>[];
    for (final rawServer in rawServers) {
      final server = _coerceStringKeyedMap(rawServer);
      if (server.isEmpty || !_isConfigEnabled(server)) {
        continue;
      }

      final url = _stringValue(server['url']);
      if (url.isEmpty) {
        continue;
      }

      final baseUri = Uri.tryParse(_trimTrailingSlashes(url));
      if (baseUri == null) {
        continue;
      }

      parsed.add(
        TerminalServerInfo(
          kind: TerminalServerKind.direct,
          selectionId: url,
          baseUrl: baseUri,
          apiKey: _stringValue(server['key']),
          name: _stringValue(server['name']),
          raw: server,
          selectedEnabled: _coerceBool(server['enabled'], fallback: false),
        ),
      );
    }
    return parsed;
  }

  /// The server's own terminals for the account in use now. Fails once another
  /// session is in use before the list was asked for.
  Future<List<TerminalServerInfo>> getSystemTerminalServers() =>
      _readSystemTerminalServers(api.captureAuthSnapshot());

  Future<List<TerminalServerInfo>> _readSystemTerminalServers(
    ApiAuthSnapshot session,
  ) async {
    final machines = await api.servesMachines();
    // An unknown version tries both. A missing route can answer with the web
    // client's page rather than an error, so only a list counts.
    final roots = [
      if (machines != false) _machinesRoot,
      if (machines != true) _terminalsRoot,
    ];
    for (final root in roots) {
      final Response<dynamic> response;
      try {
        response = await api.dio.get(
          '$root/',
          options: Options(
            extra: {ApiAuthInterceptor.authSnapshotExtraKey: session},
          ),
        );
      } on DioException {
        if (root == roots.last) rethrow;
        continue;
      }
      final data = response.data;
      if (data is List) return _parseSystemTerminalServers(data, root);
    }
    return const <TerminalServerInfo>[];
  }

  List<TerminalServerInfo> _parseSystemTerminalServers(
    List<dynamic> data,
    String root,
  ) {
    final parsed = <TerminalServerInfo>[];
    for (final rawServer in data) {
      final server = _coerceStringKeyedMap(rawServer);
      final systemId = _stringValue(server['id']);
      if (systemId.isEmpty) {
        continue;
      }
      final chatContext = parseTerminalChatContextForTest(
        server['contexts'],
        scope: server['scope'],
      );

      parsed.add(
        TerminalServerInfo(
          kind: TerminalServerKind.system,
          selectionId: systemId,
          systemServerId: systemId,
          systemRoot: root,
          baseUrl: Uri.parse(
            _buildSystemTerminalProxyBaseUrl(_apiBaseUrl, root, systemId),
          ),
          name: _stringValue(server['name']),
          raw: server,
          chatContextAvailable: chatContext.available,
          requiresSavedChatContext: chatContext.requiresSavedChat,
          requiresModelContext: server['scope'] == 'model',
        ),
      );
    }

    return parsed;
  }

  /// Every terminal the account may use, as of this call or later.
  Future<List<TerminalServerInfo>> getAvailableServers() => _listReads.ask();

  Future<List<TerminalServerInfo>> _readAvailableServers(
    ApiAuthSnapshot session,
  ) async {
    // Both to their end, also where one fails: the next read begins then.
    final (settings, systemServers) = await (
      api.getUserSettings(authSnapshot: session),
      _readSystemTerminalServers(session).catchError(
        (Object _) => const <TerminalServerInfo>[],
        // Refused as another session's by now, not by the server.
        test: (error) => !(error is DioException && CancelToken.isCancel(error)),
      ),
    ).wait.orFirstFailure;
    return <TerminalServerInfo>[
      ...parseDirectTerminalServers(settings),
      ...systemServers,
    ];
  }

  Future<Map<String, dynamic>> updateDirectTerminalSelection(
    String? selectedSelectionId,
  ) {
    final authSnapshot = api.captureAuthSnapshot();
    return api.serializeUserSettingsMutation(() async {
      final settings = await api.getUserSettings(authSnapshot: authSnapshot);
      final updatedSettings = _applyDirectTerminalSelection(
        settings,
        selectedSelectionId,
      );
      await api.updateUserSettings(
        updatedSettings,
        edited: settings,
        authSnapshot: authSnapshot,
      );
      return updatedSettings;
    });
  }

  /// What [server] reports it can do. A server that cannot be asked counts
  /// as one with a terminal and nothing newer.
  Future<TerminalServerFeatures> getFeatures(
    TerminalServerInfo server, {
    String? sessionScopeId,
  }) async {
    try {
      final response = server.isSystem
          ? await _requestSystem(
              server,
              '${server.systemRoot}/${server.systemServerId}/api/config',
              sessionScopeId: sessionScopeId,
            )
          : await _requestDirect(
              server,
              '/api/config',
              sessionScopeId: sessionScopeId,
            );
      final data = _coerceStringKeyedMap(response.data);
      final features = data['features'];
      if (features is Map) {
        return TerminalServerFeatures(
          terminal: _coerceBool(features['terminal'], fallback: true),
          // Only a literal true: a missing or odd value is an older server.
          events: features['events'] == true,
          browser: features['browser'] == true,
        );
      }
    } catch (_) {}
    return const TerminalServerFeatures();
  }

  Future<TerminalSessionInfo> createSession(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final response = server.isSystem
        ? await _requestSystem(
            server,
            '${server.systemRoot}/${server.systemServerId}/api/terminals',
            method: 'POST',
            sessionScopeId: sessionScopeId,
          )
        : await _requestDirect(
            server,
            '/api/terminals',
            method: 'POST',
            sessionScopeId: sessionScopeId,
          );

    final data = _coerceStringKeyedMap(response.data);
    final sessionId = _stringValue(data['id']);
    if (sessionId.isEmpty) {
      throw Exception('Terminal session ID missing from response');
    }

    return TerminalSessionInfo(
      serverSelectionId: server.selectionId,
      sessionId: sessionId,
      sessionScopeId: sessionScopeId,
    );
  }

  /// The shells the server says are live for this account and
  /// [sessionScopeId], newest first.
  ///
  /// Only for a server that [TerminalServerInfo.listsOwnShells].
  Future<List<TerminalLiveShell>> liveShells(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final listed = (await _shellRequest(
      server,
      'api/terminals',
      sessionScopeId: sessionScopeId,
    )).data;
    final shells = <TerminalLiveShell>[
      if (listed is List)
        for (final shell in listed.whereType<Map<dynamic, dynamic>>())
          if (_stringValue(shell['id']) case final id when id.isNotEmpty)
            TerminalLiveShell(
              id: id,
              startedAt: DateTime.tryParse(_stringValue(shell['created_at'])),
            ),
    ];
    final first = DateTime.fromMillisecondsSinceEpoch(0);
    return shells
      ..sort(
        (a, b) => (b.startedAt ?? first).compareTo(a.startedAt ?? first),
      );
  }

  /// [liveShells], each with what runs in it where the server says.
  Future<List<TerminalLiveShell>> runningShells(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final (live, programs) = await (
      liveShells(server, sessionScopeId: sessionScopeId),
      shellPrograms(server, sessionScopeId: sessionScopeId),
    ).wait.orFirstFailure;
    return <TerminalLiveShell>[
      for (final shell in live)
        TerminalLiveShell(
          id: shell.id,
          startedAt: shell.startedAt,
          program: programs[shell.id],
        ),
    ];
  }

  /// What runs in the account's shells now, by shell: empty where the server
  /// doesn't say.
  Future<Map<String, String>> shellPrograms(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    try {
      final listed = (await _shellRequest(
        server,
        'sessions',
        sessionScopeId: sessionScopeId,
      )).data;
      return <String, String>{
        if (listed is List)
          for (final entry in listed.whereType<Map<dynamic, dynamic>>())
            if (entry['kind'] == 'shell')
              if (_stringValue(entry['command']) case final program
                  when program.isNotEmpty)
                _stringValue(entry['id']): program,
      };
    } on Object {
      return const <String, String>{};
    }
  }

  /// Ends the live shell [id] of this account and [sessionScopeId], with
  /// whatever runs in it.
  Future<void> endShell(
    TerminalServerInfo server,
    String id, {
    required String sessionScopeId,
  }) => _shellRequest(
    server,
    'api/terminals/${Uri.encodeComponent(id)}',
    sessionScopeId: sessionScopeId,
    method: 'DELETE',
  );

  Future<Response<dynamic>> _shellRequest(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
    String method = 'GET',
  }) => server.isSystem
      ? _requestSystem(
          server,
          '${server.systemRoot}/${server.systemServerId}/$path',
          method: method,
          sessionScopeId: sessionScopeId,
        )
      : _requestDirect(
          server,
          '/$path',
          method: method,
          sessionScopeId: sessionScopeId,
        );

  Uri buildWebSocketUri(TerminalServerInfo server, String sessionId) {
    final wsBase = _toWebSocketBaseUrl(
      server.isSystem ? _apiBaseUrl : server.baseUrl.toString(),
    );
    if (server.isSystem) {
      return Uri.parse(
        '$wsBase${server.systemRoot}/${server.systemServerId}/api/terminals/$sessionId',
      );
    }
    return Uri.parse('$wsBase/api/terminals/$sessionId');
  }

  /// The events socket: Open Terminal's `/events`, which Open WebUI 0.13
  /// relays for its own terminals.
  Uri buildEventsWebSocketUri(TerminalServerInfo server) {
    if (server.isSystem) {
      return Uri.parse(
        '${_toWebSocketBaseUrl(_apiBaseUrl)}'
        '${server.systemRoot}/${server.systemServerId}/events',
      );
    }
    final base = _toWebSocketBaseUrl(server.baseUrl.toString());
    return Uri.parse('$base/events');
  }

  /// The cookies of a sign-in proxy in front of Open WebUI, which every
  /// request to it carries, for a preview of one of its own terminals; empty
  /// for a direct terminal. Open WebUI's own cookies, its account token among
  /// them, are left out: the preview gets only what the proxy needs.
  Map<String, String> proxyCookiesForServer(TerminalServerInfo server) {
    if (!server.isSystem) return const {};
    return _proxyCookies;
  }

  /// None while a sign-out has not finished, as in every other request.
  Map<String, String> get _proxyCookies {
    if (api.cookieCustomHeaderSuppressed) return const {};
    final cookies = cookiesFromHeaders(api.serverConfig.customHeaders);
    return {
      for (final entry in cookies.entries)
        if (!openWebUiOwnCookieNames.contains(entry.key)) entry.key: entry.value,
    };
  }

  /// Custom proxy authentication for Computer's native WebSocket handshake.
  /// Direct terminals must never receive the Open WebUI server's credentials.
  Map<String, String> computerProxyHeadersForServer(TerminalServerInfo server) {
    if (!server.isSystem) return const {};
    return _proxyHeaders;
  }

  /// What a socket to one of Open WebUI's own terminals carries in its
  /// handshake: what a sign-in proxy in front of the server asks for. Never
  /// Open WebUI's own cookies: the socket's first frame has the account's
  /// token.
  Map<String, String> get systemSocketHeaders {
    final cookies = _proxyCookies;
    return {
      for (final entry in _proxyHeaders.entries)
        if (!ConduitUserAgent.isHeaderName(entry.key)) entry.key: entry.value,
      if (cookies.isNotEmpty)
        'cookie': [
          for (final e in cookies.entries) '${e.key}=${e.value}',
        ].join('; '),
    };
  }

  Map<String, String> get _proxyHeaders {
    return {
      for (final entry in api.serverConfig.customHeaders.entries)
        if (!const {
              'cookie',
              'host',
              'origin',
              'connection',
              'upgrade',
              'content-length',
              'transfer-encoding',
            }.contains(entry.key.toLowerCase()) &&
            !entry.key.toLowerCase().startsWith('sec-websocket-'))
          entry.key: entry.value,
    };
  }

  String? authTokenForServer(TerminalServerInfo server) {
    if (server.isSystem) {
      return _authToken;
    }
    final token = server.apiKey?.trim();
    if (token == null || token.isEmpty) {
      return null;
    }
    return token;
  }

  Future<String?> getCwd(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final response = server.isSystem
        ? await _requestSystem(
            server,
            '${server.systemRoot}/${server.systemServerId}/files/cwd',
            sessionScopeId: sessionScopeId,
          )
        : await _requestDirect(
            server,
            '/files/cwd',
            sessionScopeId: sessionScopeId,
          );
    final data = _coerceStringKeyedMap(response.data);
    // As the machine names it: a space at either end is part of the name.
    final cwd = data['cwd']?.toString() ?? '';
    return cwd.trim().isEmpty ? null : _terminalPathOf(cwd);
  }

  Future<void> setCwd(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {
    final body = <String, dynamic>{'path': normalizeTerminalPath(path)};
    if (server.isSystem) {
      await _requestSystem(
        server,
        '${server.systemRoot}/${server.systemServerId}/files/cwd',
        method: 'POST',
        data: body,
        sessionScopeId: sessionScopeId,
      );
      return;
    }

    await _requestDirect(
      server,
      '/files/cwd',
      method: 'POST',
      data: body,
      sessionScopeId: sessionScopeId,
    );
  }

  Future<List<TerminalFileEntry>> listFiles(
    TerminalServerInfo server,
    String directory, {
    required String sessionScopeId,
  }) async {
    final normalizedDirectory = ensureTerminalDirectoryPath(directory);
    final response = server.isSystem
        ? await _requestSystem(
            server,
            '${server.systemRoot}/${server.systemServerId}/files/list',
            queryParameters: <String, dynamic>{
              'directory': normalizedDirectory,
            },
            sessionScopeId: sessionScopeId,
          )
        : await _requestDirect(
            server,
            '/files/list',
            queryParameters: <String, dynamic>{
              'directory': normalizedDirectory,
            },
            sessionScopeId: sessionScopeId,
          );

    final data = _coerceStringKeyedMap(response.data);
    final rawEntries = data['entries'];
    if (rawEntries is! List) {
      return const <TerminalFileEntry>[];
    }

    final entries = <TerminalFileEntry>[];
    for (final rawEntry in rawEntries) {
      final entry = _coerceStringKeyedMap(rawEntry);
      final name = _stringValue(entry['name']);
      if (name.isEmpty) {
        continue;
      }

      final type = _stringValue(entry['type']).toLowerCase();
      final isDirectory = type == 'directory';
      final sizeValue = entry['size'];
      final size = sizeValue is num
          ? sizeValue.toInt()
          : int.tryParse(sizeValue?.toString() ?? '');

      entries.add(
        TerminalFileEntry(
          name: name,
          path: joinTerminalPath(
            normalizedDirectory,
            name,
            directoryResult: isDirectory,
          ),
          isDirectory: isDirectory,
          size: size,
          modifiedAt: _parseModifiedAt(entry['modified']),
        ),
      );
    }

    return entries;
  }

  /// The file at [path] to show: text as text, any other file a viewer can
  /// show as its bytes. One no viewer shows, or over
  /// [kTerminalPreviewMaxBytes], comes with neither, and is not loaded.
  ///
  /// Open Terminal's `/files/read` answers for a model: it gives a PDF's text
  /// instead of its pages, and refuses other binary files but pictures (415).
  /// `/files/view` has any file as it is.
  Future<TerminalFileReadResult> readFile(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {
    final (path: filePath, :full) = await _absolutePathOf(
      server,
      path,
      sessionScopeId,
    );
    final known = full ? filePath : null;
    Future<TerminalFileReadResult> preview(String route) =>
        _previewFile(server, route, filePath, known, sessionScopeId);

    if (filePath.toLowerCase().endsWith('.pdf')) {
      final file = await preview('view');
      final bytes = file.bytes;
      if (bytes == null || _isPdf(bytes)) return file;
      // Anything can be saved under a PDF's name: a text is shown as one.
      // Told by its bytes: `/files/read` answers 500 for what is neither.
      String? text;
      try {
        text = utf8.decode(bytes);
        if (holdsBinaryControls(text)) text = null;
      } on FormatException {
        // No viewer shows it.
      }
      return TerminalFileReadResult(
        fileName: file.fileName,
        contentType: text == null ? 'application/octet-stream' : 'text/plain',
        path: known,
        text: text,
      );
    }
    try {
      final file = await preview('read');
      final bytes = file.bytes;
      if (bytes == null || !file.contentType.startsWith('application/json')) {
        return file;
      }
      final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      return TerminalFileReadResult(
        fileName: file.fileName,
        contentType: 'text/plain',
        path: known ?? _fullPath(decoded['path']),
        text: decoded['content']?.toString() ?? '',
      );
    } on DioException catch (error) {
      if (error.response?.statusCode != 415) rethrow;
    }
    return preview('view');
  }

  /// The file a terminal says it read, by its full path.
  static String? _fullPath(Object? path) =>
      path is String && path.startsWith(RegExp(r'/|[A-Za-z]:[/\\]'))
      ? _terminalPathOf(path)
      : null;

  /// A PDF names itself near its start.
  static bool _isPdf(Uint8List bytes) =>
      latin1.decode(bytes.sublist(0, min(bytes.length, 1024))).contains('%PDF-');

  /// [path] in the session's folder unless it is absolute. `/files/read` takes
  /// a relative one from there, `/files/view` from the home folder. `full`
  /// says whether it names the same file wherever the session goes.
  Future<({String path, bool full})> _absolutePathOf(
    TerminalServerInfo server,
    String path,
    String sessionScopeId,
  ) async {
    // As a listing or a tool names it, not as typed: a space at either end
    // is part of the name.
    if (path.startsWith(RegExp(r'/|[A-Za-z]:[/\\]'))) {
      return (path: _terminalPathOf(path), full: true);
    }
    final cwd = await getCwd(server, sessionScopeId: sessionScopeId);
    // As it is, then: a machine knows what a `\` is in its own names.
    if (cwd == null) return (path: path, full: false);
    // A leading `\` is the root of the folder's drive on Windows, and else a
    // part of the name.
    if (path.startsWith('\\') && !cwd.startsWith('/')) {
      final onDrive =
          !path.startsWith(r'\\') && cwd.startsWith(RegExp('[A-Za-z]:'));
      return onDrive
          ? (path: _terminalPathOf('${cwd.substring(0, 2)}$path'), full: true)
          : (path: _terminalPathOf(path), full: false);
    }
    return (path: _terminalPathOf('$cwd/$path'), full: true);
  }

  /// What `/files/[route]` has at [filePath], without its bytes when no viewer
  /// shows its kind or it is over [kTerminalPreviewMaxBytes]: by the size the
  /// server says, before any of it is read, or else counted as it comes.
  Future<TerminalFileReadResult> _previewFile(
    TerminalServerInfo server,
    String route,
    String filePath,
    String? known,
    String sessionScopeId,
  ) async {
    final cancel = CancelToken();
    final Response<dynamic> response;
    try {
      response = await _fileRequest(
        server,
        route,
        filePath,
        sessionScopeId,
        ResponseType.stream,
        cancelToken: cancel,
      );
    } catch (_) {
      // A refusal's body is not read.
      cancel.cancel();
      rethrow;
    }
    final contentType = _contentTypeOf(response);
    final said = int.tryParse(
      response.headers.value(Headers.contentLengthHeader) ?? '',
    );
    final loads =
        (said ?? 0) <= kTerminalPreviewMaxBytes &&
        (route == 'read' || _previewKinds.hasMatch(contentType));
    BytesBuilder? bytes = loads ? BytesBuilder(copy: false) : null;
    if (bytes != null) {
      await for (final part in (response.data as ResponseBody).stream) {
        if (bytes!.length + part.length > kTerminalPreviewMaxBytes) {
          bytes = null;
          break;
        }
        bytes.add(part);
      }
    }
    // Only this lets go of a body not read to its end.
    if (bytes == null) cancel.cancel();
    return TerminalFileReadResult(
      fileName: p.basename(filePath),
      contentType: contentType,
      path: known,
      bytes: bytes?.takeBytes(),
    );
  }

  /// What some app's viewer shows: pictures and PDFs, and on the Mac video and
  /// audio.
  static final RegExp _previewKinds = RegExp(
    '^(image/|video/|audio/|application/pdf)',
  );

  Future<TerminalDownloadedFile> downloadFile(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {
    final filePath = (await _absolutePathOf(server, path, sessionScopeId)).path;
    final response = await _fileRequest(
      server,
      'view',
      filePath,
      sessionScopeId,
      ResponseType.bytes,
    );
    final fileNameMatch = RegExp(
      r'filename="?([^"]+)"?',
    ).firstMatch(response.headers.value('content-disposition') ?? '');
    return TerminalDownloadedFile(
      fileName: fileNameMatch?.group(1) ?? p.basename(filePath),
      contentType: _contentTypeOf(response),
      bytes: _coerceBytes(response.data),
    );
  }

  static String _contentTypeOf(Response<dynamic> response) =>
      response.headers.value(Headers.contentTypeHeader)?.toLowerCase() ??
      'application/octet-stream';

  Future<Response<dynamic>> _fileRequest(
    TerminalServerInfo server,
    String route,
    String filePath,
    String sessionScopeId,
    ResponseType responseType, {
    CancelToken? cancelToken,
  }) {
    final query = <String, dynamic>{'path': filePath};
    return server.isSystem
        ? _requestSystem(
            server,
            '${server.systemRoot}/${server.systemServerId}/files/$route',
            queryParameters: query,
            responseType: responseType,
            sessionScopeId: sessionScopeId,
            cancelToken: cancelToken,
          )
        : _requestDirect(
            server,
            '/files/$route',
            queryParameters: query,
            responseType: responseType,
            sessionScopeId: sessionScopeId,
            cancelToken: cancelToken,
          );
  }

  Future<void> uploadFile(
    TerminalServerInfo server,
    String directory,
    String filePath,
    String fileName, {
    required String sessionScopeId,
  }) async => _upload(
    server,
    directory,
    await MultipartFile.fromFile(filePath, filename: fileName),
    sessionScopeId: sessionScopeId,
  );

  /// [uploadFile] for bytes already in memory: what the desktop daemon
  /// receives from its window.
  Future<void> uploadBytes(
    TerminalServerInfo server,
    String directory,
    List<int> bytes,
    String fileName, {
    required String sessionScopeId,
  }) => _upload(
    server,
    directory,
    MultipartFile.fromBytes(bytes, filename: fileName),
    sessionScopeId: sessionScopeId,
  );

  Future<void> _upload(
    TerminalServerInfo server,
    String directory,
    MultipartFile file, {
    required String sessionScopeId,
  }) async {
    final normalizedDirectory = ensureTerminalDirectoryPath(directory);
    final formData = FormData.fromMap(<String, dynamic>{'file': file});

    if (server.isSystem) {
      await _requestSystem(
        server,
        '${server.systemRoot}/${server.systemServerId}/files/upload',
        method: 'POST',
        queryParameters: <String, dynamic>{'directory': normalizedDirectory},
        data: formData,
        sessionScopeId: sessionScopeId,
      );
      return;
    }

    await _requestDirect(
      server,
      '/files/upload',
      method: 'POST',
      queryParameters: <String, dynamic>{'directory': normalizedDirectory},
      data: formData,
      sessionScopeId: sessionScopeId,
    );
  }

  Future<void> createDirectory(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {
    final body = <String, dynamic>{'path': normalizeTerminalPath(path)};
    if (server.isSystem) {
      await _requestSystem(
        server,
        '${server.systemRoot}/${server.systemServerId}/files/mkdir',
        method: 'POST',
        data: body,
        sessionScopeId: sessionScopeId,
      );
      return;
    }

    await _requestDirect(
      server,
      '/files/mkdir',
      method: 'POST',
      data: body,
      sessionScopeId: sessionScopeId,
    );
  }

  Future<void> deleteEntry(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {
    final normalizedPath = normalizeTerminalPath(path);
    if (server.isSystem) {
      await _requestSystem(
        server,
        '${server.systemRoot}/${server.systemServerId}/files/delete',
        method: 'DELETE',
        queryParameters: <String, dynamic>{'path': normalizedPath},
        sessionScopeId: sessionScopeId,
      );
      return;
    }

    await _requestDirect(
      server,
      '/files/delete',
      method: 'DELETE',
      queryParameters: <String, dynamic>{'path': normalizedPath},
      sessionScopeId: sessionScopeId,
    );
  }

  Future<void> moveEntry(
    TerminalServerInfo server,
    String source,
    String destination, {
    required String sessionScopeId,
  }) async {
    final body = <String, dynamic>{
      'source': normalizeTerminalPath(source),
      'destination': normalizeTerminalPath(destination),
    };
    if (server.isSystem) {
      await _requestSystem(
        server,
        '${server.systemRoot}/${server.systemServerId}/files/move',
        method: 'POST',
        data: body,
        sessionScopeId: sessionScopeId,
      );
      return;
    }

    await _requestDirect(
      server,
      '/files/move',
      method: 'POST',
      data: body,
      sessionScopeId: sessionScopeId,
    );
  }

  Future<List<TerminalListeningPort>> getListeningPorts(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final response = server.isSystem
        ? await _requestSystem(
            server,
            '${server.systemRoot}/${server.systemServerId}/ports',
            sessionScopeId: sessionScopeId,
          )
        : await _requestDirect(
            server,
            '/ports',
            sessionScopeId: sessionScopeId,
          );

    final data = _coerceStringKeyedMap(response.data);
    return _parseListeningPorts(data['ports']);
  }

  /// Opens a browser session on [server] that starts at [url]. For its own
  /// terminals Open WebUI 0.13 answers with a signed ticket in place of the
  /// terminal's token, which is what lets the pages load without the
  /// account's credentials.
  Future<TerminalBrowserSession> createBrowserSession(
    TerminalServerInfo server, {
    required String url,
    required String sessionScopeId,
  }) async {
    final body = <String, dynamic>{'url': url};
    final response = server.isSystem
        ? await _requestSystem(
            server,
            '${server.systemRoot}/${server.systemServerId}/browser/sessions',
            method: 'POST',
            data: body,
            sessionScopeId: sessionScopeId,
          )
        : await _requestDirect(
            server,
            '/browser/sessions',
            method: 'POST',
            data: body,
            sessionScopeId: sessionScopeId,
          );
    final data = _coerceStringKeyedMap(response.data);
    final id = _stringValue(data['id']);
    final token = _stringValue(data['token']);
    if (id.isEmpty || token.isEmpty) {
      throw Exception('Browser session missing from response');
    }
    final mode = _stringValue(data['mode']);
    return TerminalBrowserSession(
      id: id,
      token: token,
      url: _stringValue(data['url']),
      title: _stringValue(data['title']),
      mode: mode.isEmpty ? 'proxy' : mode,
    );
  }

  /// Closes a browser session, which the terminal would otherwise keep for
  /// a day. It must name the same [sessionScopeId] that opened it.
  Future<void> closeBrowserSession(
    TerminalServerInfo server,
    String sessionId, {
    required String sessionScopeId,
  }) async {
    final path = 'browser/sessions/${Uri.encodeComponent(sessionId)}';
    if (server.isSystem) {
      await _requestSystem(
        server,
        '${server.systemRoot}/${server.systemServerId}/$path',
        method: 'DELETE',
        sessionScopeId: sessionScopeId,
      );
      return;
    }
    await _requestDirect(
      server,
      '/$path',
      method: 'DELETE',
      sessionScopeId: sessionScopeId,
    );
  }

  Future<Response<dynamic>> _requestSystem(
    TerminalServerInfo server,
    String path, {
    String method = 'GET',
    Map<String, dynamic>? queryParameters,
    Object? data,
    ResponseType? responseType,
    String? sessionScopeId,
    CancelToken? cancelToken,
  }) {
    return api.dio.request<dynamic>(
      path,
      queryParameters: queryParameters,
      data: data,
      cancelToken: cancelToken,
      options: Options(
        method: method,
        responseType: responseType,
        headers: machineContextHeaders(server, sessionScopeId: sessionScopeId),
      ),
    );
  }

  /// What Open WebUI reads to find the instance of [server] a request is
  /// for: the chat it is used in, and the model of one made per model.
  Map<String, String> machineContextHeaders(
    TerminalServerInfo server, {
    String? sessionScopeId,
  }) {
    final scope = terminalRequestSessionId(server, sessionScopeId);
    return {
      if (scope.isNotEmpty) 'X-Session-Id': scope,
      // Open WebUI answers 409 without it for a terminal made per model:
      // 0.14.1 reads the second name, earlier releases the first.
      'X-Terminal-Model-Id': ?server.modelId,
      'X-Machine-Model-Id': ?server.modelId,
    };
  }

  Future<Response<dynamic>> _requestDirect(
    TerminalServerInfo server,
    String path, {
    String method = 'GET',
    Map<String, dynamic>? queryParameters,
    Object? data,
    ResponseType? responseType,
    String? sessionScopeId,
    CancelToken? cancelToken,
  }) async {
    final dio = Dio(
      BaseOptions(
        baseUrl: _trimTrailingSlashes(server.baseUrl.toString()),
        connectTimeout: const Duration(seconds: 30),
        receiveTimeout: const Duration(seconds: 30),
      ),
    );

    return dio.request<dynamic>(
      path,
      queryParameters: queryParameters,
      data: data,
      cancelToken: cancelToken,
      options: Options(
        method: method,
        responseType: responseType,
        headers: _directHeaders(server, sessionScopeId),
      ),
    );
  }

  Map<String, dynamic> _directHeaders(
    TerminalServerInfo server,
    String? sessionScopeId,
  ) {
    final headers = <String, dynamic>{'Accept': 'application/json'};
    final token = server.apiKey?.trim();
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    final session = terminalRequestSessionId(server, sessionScopeId);
    if (session.isNotEmpty) headers['X-Session-Id'] = session;
    return headers;
  }
}
