part of 'api_service.dart';

/// Tells an answer that says something is gone from one that says nothing of
/// it.
///
/// Open WebUI's own is plain ([isOpenWebUiError]). Any other is a proxy's, and
/// there are two kinds: one answers so for every address while the server
/// behind it is stopped or the proxy waits for a sign-in, the other puts its
/// own page in the place of each error of a server that runs. Taken for gone,
/// the first loses what was to be sent; not taken for it, the second has it
/// sent again for ever, and holds up what comes after it.
final class _GoneCheck {
  /// Asks for the server's public settings: it runs.
  _GoneCheck.by404(this._api)
    : status = 404,
      reason = 'Not Found',
      _question = ((session) async => _isOpenWebUiConfig(
        await _api._dio.get<dynamic>(
          '/api/config',
          options: _api._withAuthSnapshot(Options(), session),
        ),
      ));

  /// For a read of one chat. Open WebUI answers that with 401 for a chat that
  /// is gone or not the account's, and else only for want of a session it
  /// takes ([saysChatIsGone] knows what comes out). Asks for other chats, which
  /// the server shows to the same session and under the same path. A request of
  /// its own each time, never one that is under way: that says nothing of a
  /// later refusal.
  _GoneCheck.ofChat(this._api)
    : status = 401,
      reason = "We could not find what you're looking for :/",
      _question = ((session) async {
        final pinned = await _api._dio.get<dynamic>(
          '/api/v1/chats/pinned',
          options: _api._withAuthSnapshot(Options(), session),
        );
        return pinned.data is List;
      });

  final _ApiServiceBase _api;

  /// What the server answers for something that is gone, and its words.
  final int status;
  final String reason;

  /// Asks, as a session, what the server answers only when [status] would mean
  /// "gone".
  final Future<bool> Function(ApiAuthSnapshot session) _question;

  /// Marks an answer in the server's words that it did not give itself.
  static const _workedOut = 'goneWorkedOut';

  /// How long an answer is waited for.
  static const _patience = Duration(seconds: 5);

  /// The question on its way, and the one that follows it.
  Future<bool>? _asked;
  ({ApiAuthSnapshot session, Future<bool> answer})? _next;

  /// Runs [send], which reads, or makes something new. A proxy's [status] comes out as Open WebUI's own when the
  /// question is answered, a second try gets the same, and the question is
  /// answered after that, too. The second try, since the server may have come
  /// back after the first. Neither has done anything. All of it holds only
  /// for the session that asked first, one renewed being the same: the account
  /// may change meanwhile, or until Dio sends the second try, which goes out
  /// as no other session, whatever [send] says of that.
  Future<T> sure<T>(Future<T> Function() send) async {
    final session = _api.captureAuthSnapshot();
    Future<bool> answered() async =>
        await _answered(session) && _api.authSnapshotIsCurrent(session);
    try {
      return await send();
    } on DioException catch (error) {
      if (!_inDoubt(error) || !await answered()) rethrow;
    }
    try {
      return await _api._authInterceptor.boundTo(session, send);
    } on DioException catch (error) {
      if (!_inDoubt(error) || !await answered()) rethrow;
      throw _own(error);
    }
  }

  /// Runs [write], once: sent again as it was built, it could go over what
  /// somebody else changed meanwhile. A proxy's [status] comes out as Open
  /// WebUI's own when [isGone] reads that what it is for is gone. Otherwise,
  /// or when that can't be read, it stays a proxy's, and has done nothing.
  Future<T> write<T>(
    Future<T> Function() write,
    Future<bool> Function() isGone,
  ) async {
    final session = _api.captureAuthSnapshot();
    try {
      return await write();
    } on DioException catch (error) {
      if (!_inDoubt(error)) rethrow;
      var gone = false;
      try {
        gone = await _api._authInterceptor.boundTo(session, isGone);
      } catch (_) {
        // Nothing is known of it.
      }
      if (!gone || !_api.authSnapshotIsCurrent(session)) rethrow;
      throw _own(error);
    }
  }

  DioException _own(DioException error) => error.copyWith(
    response: Response<dynamic>(
      requestOptions: error.requestOptions,
      statusCode: status,
      data: {'detail': reason},
      extra: const {_workedOut: true},
    ),
  );

  bool _inDoubt(DioException error) =>
      error.response?.statusCode == status && !isOpenWebUiError(error.response);

  /// Whether the question is answered, asked after this call as [session]: an
  /// earlier answer says nothing of the moment of the error. Those who come
  /// while a question is on its way share the next. Nothing is asked once
  /// another session has taken over.
  Future<bool> _answered(ApiAuthSnapshot session) {
    final asked = _asked;
    if (asked == null) return _ask(session);
    if (_next case final next? when _api.authSnapshotIsCurrent(next.session)) {
      return next.answer;
    }
    final answer = asked.then((_) {
      if (_next?.session == session) _next = null;
      return _ask(session);
    });
    _next = (session: session, answer: answer);
    return answer;
  }

  Future<bool> _ask(ApiAuthSnapshot session) => _asked = () async {
    try {
      if (!_api.authSnapshotIsCurrent(session)) return false;
      return await _question(session).timeout(_patience);
    } catch (_) {
      return false;
    } finally {
      _asked = null;
    }
  }();
}

extension _Gone on _ApiServiceBase {
  Future<T> sureOf404<T>(Future<T> Function() send) => _gone.sure(send);

  Future<T> writeOnce<T>(
    Future<T> Function() write, {
    required Future<bool> Function() isGone,
  }) => _gone.write(write, isGone);
}

extension ApiServiceGone on ApiService {
  /// Runs [send], which reads, or makes something new; a proxy's 404 is told
  /// from the server's ([isOpenWebUiError]).
  Future<T> sureOf404<T>(Future<T> Function() send) => _gone.sure(send);

  /// Runs [write] once. Its 404 is told from a proxy's by [isGone], a read of
  /// what it is for.
  Future<T> writeOnce<T>(
    Future<T> Function() write, {
    required Future<bool> Function() isGone,
  }) => _gone.write(write, isGone);
}

/// Whether [response] says that something is gone in Open WebUI's words, but
/// only as far as the app could work it out behind a proxy.
bool onlySeemsGone(Response<dynamic>? response) =>
    response?.extra[_GoneCheck._workedOut] == true;
