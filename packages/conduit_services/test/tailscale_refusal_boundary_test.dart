/// A request refused because its server must go through inbuilt Tailscale
/// and the node is not ready (#1860) fails its call as
/// `net.tailscaleNotConnected`, whichever service made it.
@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tailscale_refusal_error.dart';
import 'package:dio/dio.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _RefusedConversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => throw DioException(
    requestOptions: RequestOptions(path: '/api/v1/chats/'),
    error: ApiError.network(
      originalError: DioException(
        requestOptions: RequestOptions(path: '/api/v1/chats/'),
        error: const TailscaleRouteRefused(TailscaleRefusalReason.needsLogin),
      ),
    ),
  );
}

void main() {
  test('a refusal a service lets through, wrapped, is told as one', () async {
    final container = ProviderContainer(
      // The failure itself, not the daemon's retries of it.
      retry: (_, _) => null,
      overrides: [
        conversationsProvider.overrideWith(_RefusedConversations.new),
        appDatabaseProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    final pipe = StreamChannelController<String>(sync: true);
    final session = RpcSession(
      sessionId: 'w1',
      channel: pipe.local,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) => fail('nothing here should stop the daemon'),
      ),
      events: EventBus(),
      services: () => CoreServices(chats: ChatsService(container)),
    );
    unawaited(session.listen());
    final client = json_rpc.Peer(pipe.foreign);
    unawaited(client.listen());
    addTearDown(() async {
      await client.close();
      await session.close();
    });
    await client.sendRequest(
      ConduitMethods.systemHandshake,
      HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.headless,
        locale: 'en',
      ).toJson(),
    );

    await check(client.sendRequest(ConduitMethods.chatsList))
        .throws<json_rpc.RpcException>(
          (it) => it.has(RpcError.fromException, 'as an RpcError')
            ..has(
              (it) => it.code,
              'code',
            ).equals(ConduitErrorCodes.tailscaleNotConnected)
            ..has((it) => it.args, 'args').deepEquals({'reason': 'needsLogin'}),
        );
  });

  test('a refusal that may still go through says nothing of Always', () {
    check(
          tailscaleRefusalRpcError(
            const TailscaleRouteRefused(
              TailscaleRefusalReason.starting,
              pending: true,
              always: true,
            ),
          ),
        )
        .isNotNull()
        .has((it) => it.args, 'args')
        .deepEquals({'reason': 'starting'});
  });

  // #1864: no server set to Always is known here, so nothing says so.
  test(
    'a call refused for a saved-server list not read names the list',
    () async {
      final router = TailscaleRouter()
        ..setServerOverrides(const [], heldBack: true);
      final call = withTailscaleRefusals(() async {
        final decision = router.decide(
          Uri.parse('https://notes.example.com/api'),
          waited: true,
        );
        if (decision is TailscaleRefusedRoute) {
          throw TailscaleRouteRefused(decision.reason, always: decision.always);
        }
      });
      await check(call).throws<RpcError>(
        (it) => it
          ..has(
            (it) => it.code,
            'code',
          ).equals(ConduitErrorCodes.tailscaleNotConnected)
          ..has(
            (it) => it.args,
            'args',
          ).deepEquals({'reason': 'savedServersUnread'}),
      );
    },
  );

  group('a call whose service told a refusal as its own failure', () {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    final server = Uri.parse('https://ai.internal.lan/api/models');

    Future<void> failing(String code, {required bool refused}) =>
        withTailscaleRefusals(() async {
          if (refused) {
            try {
              router.findProxyForUri(
                server,
                explicitOverride: ServerTailscaleRouting.always,
              );
            } on TailscaleRouteRefused {
              // The service's own mapping, below, is all the call says.
            }
          }
          throw RpcError(code: code);
        });

    // A lost connection, as a sign-in tells it; a server error, as a send
    // tells anything it did not expect.
    for (final code in [
      ConduitErrorCodes.connectionFailed,
      ConduitErrorCodes.serverError,
    ]) {
      test('fails as the refusal it met, not as $code', () async {
        await check(failing(code, refused: true)).throws<RpcError>(
          (it) => it
            ..has(
              (it) => it.code,
              'code',
            ).equals(ConduitErrorCodes.tailscaleNotConnected)
            ..has(
              (it) => it.args,
              'args',
            ).deepEquals({'reason': 'needsLogin', 'routing': 'always'}),
        );
      });
    }

    // CodeRabbit on #1862: a refused read the service shrugged off, then a
    // save that reached the server and failed there.
    test('keeps its own code when a later request went out', () async {
      final call = withTailscaleRefusals(() async {
        try {
          router.findProxyForUri(
            server,
            explicitOverride: ServerTailscaleRouting.always,
          );
        } on TailscaleRouteRefused {
          // Swallowed: the call carries on without it.
        }
        router.findProxyForUri(
          server,
          explicitOverride: ServerTailscaleRouting.never,
        );
        throw const RpcError(code: ConduitErrorCodes.serverError);
      });
      await check(call).throws<RpcError>(
        (it) => it
            .has((it) => it.code, 'code')
            .equals(ConduitErrorCodes.serverError),
      );
    });

    test('keeps its own code when nothing was refused', () async {
      await check(failing(ConduitErrorCodes.connectionFailed, refused: false))
          .throws<RpcError>(
            (it) => it
                .has((it) => it.code, 'code')
                .equals(ConduitErrorCodes.connectionFailed),
          );
    });
  });
}
