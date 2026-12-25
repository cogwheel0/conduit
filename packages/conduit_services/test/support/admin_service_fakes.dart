part of '../admin_service_test.dart';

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
  }) => lines.add('$level $scope $message $error $stackTrace');
}

/// An answer held until [release].
final class _Held {
  final _arrived = Completer<void>();
  final _gate = Completer<void>();

  Future<void> get arrived => _arrived.future;
  void release() => _gate.complete();
}

/// Open WebUI's answers by method and path (and, for the list, by page); a
/// path set to [lose] fails as a request whose answer never came back, and
/// one set to [hold] waits.
final class _Owui implements HttpClientAdapter {
  final _answers = <String, (int, Object)>{};
  final _lost = <String>{};
  final _held = <String, _Held>{};
  final _after = <String, (String, int, Object)>{};
  final asked = <String>[];
  final queries = <Map<String, String>>[];
  final bodies = <String>[];

  void answer(String method, String path, int status, Object body) {
    _lost.remove('$method $path');
    _answers['$method $path'] = (status, body);
  }

  void answerPage(int page, int status, Object body) =>
      _answers['GET /api/v1/users/ $page'] = (status, body);

  void lose(String method, String path) => _lost.add('$method $path');

  /// From the request [after] (method and path) on, [method] [path]
  /// answers this instead.
  void answerAfter(
    String after,
    String method,
    String path,
    int status,
    Object body,
  ) => _after[after] = ('$method $path', status, body);

  void answerAt(String path, int page, int status, Object body) =>
      _answers['GET $path $page'] = (status, body);

  _Held hold(String method, String path, int status, Object body) {
    answer(method, path, status, body);
    return _held['$method $path'] = _Held();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    asked.add(key);
    if (options.uri.path == '/api/v1/users/') {
      queries.add(options.uri.queryParameters);
    }
    if (requestStream != null) {
      bodies.add(utf8.decode(await requestStream.expand((c) => c).toList()));
    }
    final held = _held.remove(key);
    if (held != null) {
      held._arrived.complete();
      await held._gate.future;
    }
    if (_lost.contains(key)) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'connection closed before the answer',
      );
    }
    final (status, answered) =
        _answers['$key ${options.uri.queryParameters['page']}'] ??
        _answers[key] ??
        (404, {'detail': 'Not Found'});
    // The list leaves out whom `archived` does, as Open WebUI's does.
    final archived = options.uri.queryParameters['archived'];
    final body =
        answered is Map && answered['users'] is List && archived != null
        ? {
            ...answered,
            'users': [
              for (final u in answered['users'] as List)
                if (((u as Map)['archived_at'] != null) == (archived == 'true'))
                  u,
            ],
          }
        : answered;
    if (_after.remove(key) case (final next, final s, final b)) {
      _answers[next] = (s, b);
    }
    return ResponseBody.fromString(
      body is String ? body : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The server's config as each read finds it: [served], swapped in by
/// [refresh] as a fresh `/api/config` read would.
final class _Config extends BackendConfigNotifier {
  static BackendConfig served = const BackendConfig(serverId: _account);

  /// A refresh waits on this while it is set, as a slow `/api/config` does.
  static Completer<void>? held;

  /// Completed when a refresh starts: the point a test waits for before it
  /// changes anything under the read.
  static Completer<void>? entered;

  /// A refresh fails, as an `/api/config` read that can't be made does.
  static bool refreshFails = false;

  @override
  Future<void> refresh({bool firstWillDo = false}) async {
    final entered = _Config.entered;
    if (entered != null && !entered.isCompleted) entered.complete();
    await held?.future;
    if (refreshFails) throw StateError('the config read failed');
    state = AsyncData(served);
  }

  @override
  Future<BackendConfig?> build() async => served;
}
