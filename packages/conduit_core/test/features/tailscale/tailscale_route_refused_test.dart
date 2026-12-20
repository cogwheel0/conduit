/// A request refused because its server must go through inbuilt Tailscale
/// (#1860) stays a refusal through each backend's own error wrapper, so the
/// outbox holds it without counting a try and the screen can say why.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/error/api_error_handler.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatErrorContentForException;
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  // What dart:io's refusal becomes once Dio has it.
  DioException refused(TailscaleRouteRefused refusal) => DioException(
    requestOptions: RequestOptions(path: '/api/v1/chats/'),
    error: refusal,
  );

  // Apple's models make no server request, so nothing of theirs is refused.
  final wrappers = <String, Object Function(DioException)>{
    'Open WebUI (ApiError)': (error) => ApiErrorHandler().transformError(error),
    'LibreChat (LibreChatApiException)': libreChatErrorOf,
    'Direct connections (DirectProviderException)':
        normalizeDirectProviderError,
    'Hermes (its Dio error, rethrown)': (error) => error,
  };
  for (final MapEntry(key: backend, value: wrap) in wrappers.entries) {
    test('$backend keeps the refusal', () {
      check(
            tailscaleRefusalIn(
              wrap(
                refused(
                  const TailscaleRouteRefused(
                    TailscaleRefusalReason.needsLogin,
                  ),
                ),
              ),
            ),
          )
          .isNotNull()
          .has((it) => it.reason, 'reason')
          .equals(TailscaleRefusalReason.needsLogin);
    });

    // #1860, PR 2: the reply says why, for a server set to Always only.
    test('$backend: a reply refused for a server set to Always says so', () {
      for (final (reason, message) in [
        (TailscaleRefusalReason.needsLogin, kTailscaleNotConnectedMessage),
        (TailscaleRefusalReason.off, kTailscaleNotConnectedMessage),
        (TailscaleRefusalReason.notInBuild, kTailscaleNotInBuildMessage),
      ]) {
        final error = wrap(
          refused(TailscaleRouteRefused(reason, always: true)),
        );
        check(
          because: reason.name,
          tailscaleAlwaysRefusalMessage(error),
        ).equals(message);
        check(
          because: reason.name,
          chatErrorContentForException(error),
        ).equals(message);
      }
      for (final refusal in const [
        TailscaleRouteRefused(TailscaleRefusalReason.needsLogin),
        TailscaleRouteRefused(TailscaleRefusalReason.starting),
      ]) {
        final error = wrap(refused(refusal));
        check(tailscaleAlwaysRefusalMessage(error)).isNull();
        check(chatErrorContentForException(error))
          ..not((it) => it.equals(kTailscaleNotConnectedMessage))
          ..not((it) => it.equals(kTailscaleNotInBuildMessage));
      }
    });
  }
}
