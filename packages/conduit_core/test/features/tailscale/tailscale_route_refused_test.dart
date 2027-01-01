/// A request refused because its server must go through inbuilt Tailscale
/// (#1860) stays a refusal through each backend's own error wrapper, so the
/// outbox holds it without counting a try and the screen can say why.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/error/api_error_handler.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatErrorContentForException;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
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
  test('a turn refused before it is sent says the same', () {
    for (final (reason, message) in [
      (
        ChatBackendNotReady.tailscaleNotConnected,
        kTailscaleNotConnectedMessage,
      ),
      (ChatBackendNotReady.tailscaleNotInBuild, kTailscaleNotInBuildMessage),
      (ChatBackendNotReady.tailscaleNoRoute, kTailscaleNoRouteMessage),
      (ChatBackendNotReady.tailscaleNotAllowed, kTailscaleNotAllowedMessage),
      (ChatBackendNotReady.savedServersUnread, kSavedServersUnreadMessage),
    ]) {
      check(
        because: reason.name,
        chatErrorContentForException(ChatBackendNotReadyException(reason)),
      ).equals(message);
    }
  });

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
        (TailscaleRefusalReason.noRoute, kTailscaleNoRouteMessage),
        (TailscaleRefusalReason.notAllowed, kTailscaleNotAllowedMessage),
      ]) {
        final refusal = TailscaleRouteRefused(reason, always: true);
        final error = wrap(refused(refusal));
        check(because: reason.name, alwaysRefusalIn(error)).equals(refusal);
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
        check(alwaysRefusalIn(error)).isNull();
        check(tailscaleAlwaysRefusalMessage(error)).isNull();
        check(chatErrorContentForException(error))
          ..not((it) => it.equals(kTailscaleNotConnectedMessage))
          ..not((it) => it.equals(kTailscaleNotInBuildMessage));
      }
    });
  }

  // #1864: refused only because a saved-server list could not be read, by a
  // server set to Automatic too: Tailscale is not what is wrong.
  test('a request held back for an unread list says the list is why', () {
    final router = TailscaleRouter()
      ..setServerOverrides(const [], heldBack: true);
    final decision = router.decide(
      Uri.parse('https://notes.example.com/api'),
      waited: true,
    ) as TailscaleRefusedRoute;
    final refusal = TailscaleRouteRefused(
      decision.reason,
      always: decision.always,
    );
    check(chatErrorContentForException(refusal)).equals(
      "Conduit can't connect because it couldn't read your list of saved "
      "servers: restart Conduit, or set this server's Tailscale routing to "
      'Direct only.',
    );
  });

  // #1864: one call's requests can be under way together; a request that
  // goes out to one address is no answer about another's refusal.
  test('a refusal stands until a request to its own address goes out', () {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      )
      ..setServerOverrides([
        (
          url: 'https://ai.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
      ]);
    final witness = TailscaleRefusalWitness();
    runZoned(() {
      check(
        () => router.findProxyForUri(Uri.parse('https://ai.internal.lan/api')),
      ).throws<TailscaleRouteRefused>();
      router.findProxyForUri(Uri.parse('https://notes.example.com/api'));
      check(witnessedRefusal()).isNotNull();

      router.findProxyForUri(
        Uri.parse('https://ai.internal.lan/api/chats'),
        explicitOverride: ServerTailscaleRouting.never,
      );
      check(witnessedRefusal()).isNull();
    }, zoneValues: {tailscaleRefusalWitnessKey: witness});
  });

  // A call that met an Automatic refusal, then one of a server set to
  // Always, says why: the Always one is what it reports.
  test('a call reports a standing refusal of a server set to Always first, '
      'even at an address an Automatic request was refused at', () {
    for (final always in [
      'https://ai.internal.lan/api',
      'https://100.64.1.20/chats',
    ]) {
      final witness = TailscaleRefusalWitness();
      runZoned(() {
        witnessed(
          TailscaleRouteRefused(
            TailscaleRefusalReason.needsLogin,
            uri: Uri.parse('https://100.64.1.20/api'),
          ),
        );
        witnessed(
          TailscaleRouteRefused(
            TailscaleRefusalReason.needsLogin,
            always: true,
            uri: Uri.parse(always),
          ),
        );
      }, zoneValues: {tailscaleRefusalWitnessKey: witness});
      check(
        because: always,
        witness.refusal,
      ).isNotNull().has((it) => it.always, 'always').isTrue();
    }
  });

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
  });
}
