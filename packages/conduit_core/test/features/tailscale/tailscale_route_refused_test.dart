/// A request refused because its server must go through inbuilt Tailscale
/// (#1860) stays a refusal through each backend's own error wrapper, so the
/// outbox holds it without counting a try and the screen can say why.
library;

import 'dart:async';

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
        // One that may still go through once the node is ready.
        TailscaleRouteRefused(
          TailscaleRefusalReason.starting,
          pending: true,
          always: true,
        ),
      ]) {
        final error = wrap(refused(refusal));
        check(tailscaleAlwaysRefusalMessage(error)).isNull();
        check(chatErrorContentForException(error))
          ..not((it) => it.equals(kTailscaleNotConnectedMessage))
          ..not((it) => it.equals(kTailscaleNotInBuildMessage));
      }
    });
  }

  group('a check that words its own failures', () {
    const always = TailscaleRouteRefused(
      TailscaleRefusalReason.off,
      always: true,
    );

    test('fails with the refusal its last request met, for a server set to '
        'Always, and tells the call it runs in', () async {
      final outer = TailscaleRefusalWitness();
      Object? thrown;
      await runZoned(() async {
        try {
          await refusingAlways(() async {
            try {
              throw witnessed(always);
            } on TailscaleRouteRefused {
              return 'unreachable';
            }
          });
        } catch (error) {
          thrown = error;
        }
      }, zoneValues: {tailscaleRefusalWitnessKey: outer});
      check(thrown).isA<TailscaleRouteRefused>().equals(always);
      check(outer.refusal).equals(always);
    });

    test('takes back a refusal the call met before it, when a request it '
        'makes is let through', () async {
      final outer = TailscaleRefusalWitness();
      await runZoned(() async {
        witnessed(always);
        await refusingAlways(() async {
          witnessedThrough();
          return 'unreachable';
        });
      }, zoneValues: {tailscaleRefusalWitnessKey: outer});
      check(outer.refusal).isNull();
    });

    test('fails with it when the check throws something else', () async {
      await check(
        refusingAlways<String>(() async {
          witnessed(always);
          throw StateError('the probe gave up');
        }),
      ).throws<TailscaleRouteRefused>();
    });

    test('keeps its own answer otherwise', () async {
      for (final (name, check_) in <(String, void Function())>[
        (
          'a tailnet address set to Automatic',
          () => witnessed(
            const TailscaleRouteRefused(TailscaleRefusalReason.off),
          ),
        ),
        (
          'a refusal that may still go through',
          () => witnessed(
            const TailscaleRouteRefused(
              TailscaleRefusalReason.starting,
              pending: true,
              always: true,
            ),
          ),
        ),
        (
          'a request let through after the refusal',
          () {
            witnessed(always);
            witnessedThrough();
          },
        ),
      ]) {
        check(
          because: name,
          await refusingAlways(() async {
            check_();
            return 'unreachable';
          }),
        ).equals('unreachable');
      }
    });

    test('finds a final refusal for a server set to Always only', () {
      check(alwaysRefusalIn(refused(always))).equals(always);
      for (final refusal in const [
        TailscaleRouteRefused(TailscaleRefusalReason.off),
        TailscaleRouteRefused(
          TailscaleRefusalReason.starting,
          pending: true,
          always: true,
        ),
      ]) {
        check(alwaysRefusalIn(refused(refusal))).isNull();
      }
    });
  });
}
