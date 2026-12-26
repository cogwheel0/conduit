part of 'api_service.dart';

/// Tells a 404 that says something is gone from one that says nothing of it.
///
/// Open WebUI's own is plain ([isOpenWebUiError]). Any other is a proxy's, and
/// there are two kinds: one answers so for every address while the server
/// behind it is stopped, the other puts its own page in the place of each
/// error of a server that runs. Taken for gone, the first loses what was to be
/// sent; not taken for it, the second has it sent again for ever, and holds up
/// what comes after it.
final class _GoneCheck {
  _GoneCheck(this._api);

  final _ApiServiceBase _api;

  /// How long an answer is waited for.
  static const _patience = Duration(seconds: 5);

  /// The question on its way, and the one that follows it.
  Future<bool>? _asked;
  Future<bool>? _next;

  /// Runs [send]. A 404 of a proxy's comes out as Open WebUI's own when the
  /// server runs, a second try is answered so too, and the server still runs.
  /// The second, since the server may have come back after the first. Neither
  /// has done anything. It goes out only as the session that asked first,
  /// whatever [send] says of that: the account may have changed as the server
  /// was asked, or change until Dio sends it.
  Future<T> sure<T>(Future<T> Function() send) async {
    final session = _api.captureAuthSnapshot();
    try {
      return await send();
    } on DioException catch (error) {
      if (!_inDoubt(error) ||
          !await _serverRuns() ||
          !_api.authSnapshotIsCurrent(session)) {
        rethrow;
      }
    }
    try {
      return await _api._authInterceptor.boundTo(session, send);
    } on DioException catch (error) {
      if (!_inDoubt(error) || !await _serverRuns()) rethrow;
      throw error.copyWith(
        response: Response<dynamic>(
          requestOptions: error.requestOptions,
          statusCode: 404,
          data: const {'detail': 'Not Found'},
        ),
      );
    }
  }

  static bool _inDoubt(DioException error) =>
      error.response?.statusCode == 404 && !isOpenWebUiError(error.response);

  /// Whether the server itself answers, asked after this call: an earlier
  /// answer says nothing of the moment of the 404. Those who come while a
  /// question is on its way share the next.
  Future<bool> _serverRuns() {
    if (_asked case final asked?) {
      return _next ??= asked.then((_) {
        _next = null;
        return _ask();
      });
    }
    return _ask();
  }

  Future<bool> _ask() => _asked = () async {
    try {
      final config = await _api._dio
          .get<dynamic>('/api/config')
          .timeout(_patience);
      return _isOpenWebUiConfig(config);
    } catch (_) {
      return false;
    } finally {
      _asked = null;
    }
  }();
}
