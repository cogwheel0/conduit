part of 'api_service.dart';

/// Open WebUI's `/api/v1/utils/code/execute`: a code block run on the
/// server's own Jupyter (the web client's Run with the `jupyter` engine).
mixin _CodeExecutionApi on _ApiServiceBase {
  /// POST `/api/v1/utils/code/execute`: runs [code] once on the server and
  /// answers what `execute_code_jupyter` returns (`stdout`, `stderr`,
  /// `result`).
  ///
  /// Sent only with [authSnapshot]'s sign-in. No time limit of this client:
  /// the server answers when the run ends, and its own limit (the time
  /// between two outputs) ends a run that hangs. Never retried, which could
  /// run the code twice.
  Future<Map<String, dynamic>> executeCode(
    String code, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final response = await _dio.post<dynamic>(
      '/api/v1/utils/code/execute',
      data: <String, dynamic>{'code': code},
      options: _withAuthSnapshot(
        Options(receiveTimeout: Duration.zero),
        authSnapshot,
      ),
    );
    return _requireResponseMap(response.data, 'executeCode');
  }
}
