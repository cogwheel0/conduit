import 'dart:async';
import 'dart:convert';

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
    test('tells a caller who asked while its call waits for a person, and '
        'nobody else', () async {
      for (final token in [7, null]) {
        final pipe = StreamChannelController<String>(sync: true);
        final server = json_rpc.Peer(pipe.local);
        final first = Completer<void>();
        final second = Completer<void>();
        final late = Completer<void>();
        late final Zone zone;
        registerSpecMethod(server, ConduitMethodSpecs.systemPing, (_) async {
          zone = Zone.current;
          callWaitsForPerson(first.future);
          callWaitsForPerson(second.future);
          await Future.wait([first.future, second.future]);
          return const PongResult(uptimeMs: 1, serverTimeMs: 2);
        });
        unawaited(server.listen());
        addTearDown(server.close);
        final frames = <Map<String, dynamic>>[];
        final answered = Completer<void>();
        pipe.foreign.stream.listen((text) {
          final frame = jsonDecode(text) as Map<String, dynamic>;
          frames.add(frame);
          if (frame.containsKey('id')) answered.complete();
        });
        pipe.foreign.sink.add(
          jsonEncode(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 1,
            'method': ConduitMethodSpecs.systemPing.name,
            'params': {kWaitToken: ?token},
          }),
        );
        await pumpEventQueue();
        first.complete();
        await pumpEventQueue();
        second.completeError(StateError('Nobody answered.'));
        await pumpEventQueue();
        // The call is over; what it started may still ask.
        zone.run(() => callWaitsForPerson(late.future));
        await answered.future;
        await pumpEventQueue();
        final told = [
          for (final frame in frames)
            if (frame['method'] == kWaitNotification) frame['params'],
        ];
        expect(told, [
          if (token != null) ...[
            {kWaitToken: token, 'waits': true},
            {kWaitToken: token, 'waits': false},
          ],
        ]);
      }
    });

    /// A refused call's answer never sends its params back: json_rpc_2 would
    /// copy the request into the error's data, a code or a password with it.
    test('a refused call never echoes its params on the wire', () async {
      const secret = 'demo-secret-424242';
      const regenerate = ConduitMethodSpecs.profileTwoStepRegenerate;
      // A password an admin typed for someone else.
      const setPassword = ConduitMethodSpecs.adminUsersSetPassword;
      for (final (name, spec, handler, params)
          in <
            (
              String,
              ConduitMethodSpec<Object?, Object?>,
              Object? Function(Object?),
              Map<String, Object?>,
            )
          >[
            (
              'refused',
              regenerate,
              (_) => throw const RpcError(
                code: ConduitErrorCodes.twoStepInvalidCode,
              ),
              {'accountId': 'a', 'code': secret},
            ),
            (
              'unexpected',
              regenerate,
              (_) => throw StateError('Synthetic failure'),
              {'accountId': 'a', 'code': secret},
            ),
            // Params that do not decode: refused before the handler runs.
            (
              'invalid',
              regenerate,
              (_) => null,
              {'accountId': 'a', 'code': secret, 'recovery': 'x'},
            ),
            (
              'password refused',
              setPassword,
              (_) =>
                  throw const RpcError(code: ConduitErrorCodes.sessionExpired),
              {'accountId': 'a', 'userId': 'u-nell', 'password': secret},
            ),
            (
              'password invalid',
              setPassword,
              (_) => null,
              {'password': secret},
            ),
            // A search of a group's members (it may be an email).
            (
              'group search refused',
              ConduitMethodSpecs.adminGroupsMembers,
              (_) =>
                  throw const RpcError(code: ConduitErrorCodes.sessionExpired),
              {'accountId': 'a', 'groupId': 'g-harbour', 'query': secret},
            ),
          ]) {
        final pipe = StreamChannelController<String>(sync: true);
        final server = json_rpc.Peer(pipe.local);
        registerSpecMethod(server, spec, handler);
        unawaited(server.listen());
        addTearDown(server.close);
        final answer = pipe.foreign.stream.first;
        pipe.foreign.sink.add(
          jsonEncode(<String, Object?>{
            'jsonrpc': '2.0',
            'id': 1,
            'method': spec.name,
            'params': params,
          }),
        );
        final raw = await answer;
        expect(raw, isNot(contains(secret)), reason: name);
        final data = (jsonDecode(raw) as Map)['error']['data'] as Map;
        expect(
          RpcError.fromJson(Map<String, dynamic>.from(data)).code,
          isNotEmpty,
          reason: name,
        );
      }
    });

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
