/// A request refused because its server must go through inbuilt Tailscale
/// (#1860) stays a refusal through each backend's own error wrapper, so the
/// outbox holds it without counting a try and the screen can say why.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/error/api_error_handler.dart';
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  const refusal = TailscaleRouteRefused(TailscaleRefusalReason.needsLogin);
  // What dart:io's refusal becomes once Dio has it.
  DioException refused() => DioException(
    requestOptions: RequestOptions(path: '/api/v1/chats/'),
    error: refusal,
  );

  // Apple's models make no server request, so nothing of theirs is refused.
  final wrappers = <String, Object Function()>{
    'Open WebUI (ApiError)': () => ApiErrorHandler().transformError(refused()),
    'LibreChat (LibreChatApiException)': () => libreChatErrorOf(refused()),
    'Direct connections (DirectProviderException)': () =>
        normalizeDirectProviderError(refused()),
    'Hermes (its Dio error, rethrown)': refused,
  };
  for (final MapEntry(key: backend, value: wrap) in wrappers.entries) {
    test('$backend keeps the refusal', () {
      check(tailscaleRefusalIn(wrap()))
          .isNotNull()
          .has((it) => it.reason, 'reason')
          .equals(TailscaleRefusalReason.needsLogin);
    });
  }
}
