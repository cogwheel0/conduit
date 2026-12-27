part of 'api_service.dart';

/// An error answer to a completion request: its words, the whole of it, and
/// whether it sends the request on to https ([redirectsToDefaultHttps]).
typedef _CompletionRefusal = ({
  String detail,
  Map<String, dynamic>? body,
  bool httpsOnly,
});

extension FeatureRefusals on ApiService {
  /// Whether [error], from a list of something a server can switch off or an
  /// account may not have (notes, channels), says just that. Open WebUI words a
  /// missing right as it words a session that has ended ("401 Unauthorized"),
  /// so the server is asked whether it takes the session. An ended one, a
  /// proxy's refusal and no answer say nothing of the account's rights.
  Future<bool> refusesTheFeature(DioException error) async {
    final response = error.response;
    if (!const {401, 403}.contains(response?.statusCode) ||
        !isOpenWebUiError(response)) {
      return false;
    }
    return !ApiAuthInterceptor.refusesTheToken(response) ||
        await sessionCheck.isTaken();
  }
}

extension _CompletionRefusals on _ApiServiceBase {
  /// The words of an error answer to a completion request: its `error`, or
  /// FastAPI's `detail`. A provider's error that Open WebUI passes through
  /// keeps its words under `error.message`; any other object is kept as JSON.
  ///
  /// The refusal's relay to one of the user's devices is read from what this
  /// returns ([ChatCompletionHttpException.relay]), so a body whose code
  /// (`tether_interrupted`) names a relay failure its words do not, or names
  /// another than its words do, stays whole: the code decides.
  Future<_CompletionRefusal> _decodeChatCompletionError(
    Response<ResponseBody> resp,
  ) async {
    final httpsOnly = redirectsToDefaultHttps(resp);
    try {
      final bytes = await _collectBytes(resp.data!.stream);
      final text = utf8.decode(bytes, allowMalformed: true);
      final json = _tryParseJsonMap(text);
      if (json == null) return (detail: text, body: null, httpsOnly: httpsOnly);
      final reason = json['error'] ?? json['detail'];
      final words = switch (reason) {
        null => text,
        String() => reason,
        {'message': final String message} when message.trim().isNotEmpty =>
          message,
        Map() || List() => jsonEncode(reason),
        _ => reason.toString(),
      };
      if (tetherRelayFailureOf(json) != tetherRelayFailureOf(words)) {
        return (detail: text, body: json, httpsOnly: httpsOnly);
      }
      return (detail: words, body: json, httpsOnly: httpsOnly);
    } catch (_) {
      return (
        detail: 'status ${resp.statusCode}',
        body: null,
        httpsOnly: httpsOnly,
      );
    }
  }

  ChatCompletionHttpException _refusedCompletion(
    int status,
    _CompletionRefusal refusal, {
    required bool viaTether,
  }) => ChatCompletionHttpException(
    status,
    refusal.detail,
    viaTether: viaTether,
    words: answerServerWords(refusal.detail, sensitiveValues: sentSecrets),
    failure: refusal.httpsOnly
        ? AnswerFailure(AnswerErrorCode.httpsOnly, name: serverConfig.name)
        : openWebUiAnswerError(
            refusal.detail,
            raw: refusal.body,
            status: status,
            viaTether: viaTether,
            serverName: serverConfig.name,
            sensitiveValues: sentSecrets,
          ).failure,
  );
}
