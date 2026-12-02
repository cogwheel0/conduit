import 'dart:async';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

void main() {
  group('paramsToMap', () {
    test('passes named params through, and absent params are empty', () {
      expect(
        paramsToMap(json_rpc.Parameters('m', <String, Object?>{'force': true})),
        <String, Object?>{'force': true},
      );
      expect(paramsToMap(json_rpc.Parameters('m', null)), isEmpty);
    });

    // A DTO whose fields all have defaults would accept an empty map, and
    // its handler would run with arguments the caller never sent.
    test('refuses positional params', () {
      expect(
        () => paramsToMap(json_rpc.Parameters('m', <Object?>[true])),
        throwsFormatException,
      );
    });
  });

  group('RpcError.fromException', () {
    test("reads Conduit's error payload", () {
      final error = RpcError.fromException(
        const RpcError(code: ConduitErrorCodes.notFound).toException(),
      );
      expect(error.code, ConduitErrorCodes.notFound);
    });

    // A peer that uses Conduit's code with some other payload must still
    // surface as an RpcError, as callTyped and callVoid promise.
    test("is internal when Conduit's code carries another payload", () {
      for (final data in <Map<String, Object?>>[
        <String, Object?>{},
        <String, Object?>{'code': 7},
      ]) {
        final error = RpcError.fromException(
          json_rpc.RpcException(kConduitRpcErrorCode, 'odd', data: data),
        );
        expect(error.code, ConduitErrorCodes.internal, reason: '$data');
      }
    });
  });

  group('registerSpecMethod', () {
    /// A window may show an error's message: one a handler threw that is no
    /// RpcError crosses as its text alone, and its stack trace goes to the
    /// host's log.
    test('an unexpected error crosses as its text, never its stack', () async {
      final pipe = StreamChannelController<String>(sync: true);
      final server = json_rpc.Peer(pipe.local);
      final told = <StackTrace>[];
      final spec = ConduitMethodSpecs.all.firstWhere((s) => s.params == null);
      registerSpecMethod(
        server,
        spec,
        (_) => throw StateError('Synthetic failure'),
        onUnexpected: (_, stack) => told.add(stack),
      );
      unawaited(server.listen());
      final client = json_rpc.Peer(pipe.foreign);
      unawaited(client.listen());
      addTearDown(() async {
        await client.close();
        await server.close();
      });

      RpcError? error;
      try {
        await client.sendRequest(spec.name, <String, dynamic>{});
      } on json_rpc.RpcException catch (e) {
        error = RpcError.fromException(e);
      }

      expect(error?.code, ConduitErrorCodes.internal);
      expect(error?.debugMessage, 'Bad state: Synthetic failure');
      expect(told, hasLength(1));
    });
  });
}
