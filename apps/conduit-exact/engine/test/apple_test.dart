import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_engine/client.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:test/test.dart';

void main() {
  test(
    'the embedded Apple window reports readiness and rechecks on-device only',
    () async {
      final dir = await Directory.systemTemp.createTemp('exact-apple-');
      addTearDown(() => dir.delete(recursive: true));
      late final EngineClient client;
      Future<Map<String, dynamic>> call(
        String method, [
        Map<String, dynamic> params = const {},
      ]) async {
        final response = jsonDecode(
          await client.request({'method': method, 'params': params}),
        ) as Map;
        expect(response['error'], isNull, reason: method);
        return response['result'] as Map<String, dynamic>;
      }

      var opened = 0;
      var available = false;
      client = await EngineClient.start(
        path: dir.path,
        master: base64.encode(Uint8List(32)),
        sessionToken: 'synthetic-session',
        changed: (_) async {},
        apple: (
          ready: () async {
            opened++;
            return {'kind': 'ready', 'supported': true};
          },
          command: (payload) async {
            final request = AppleCommand.fromJson(payload);
            expect(request.kind, AppleCommandKind.status);
            expect(request.model, AppleModelKind.onDevice);
            await call(
              'apple.report',
              AppleReport(
                id: request.id,
                status: AppleEngineStatus(
                  availability: available
                      ? AppleAvailability.available
                      : AppleAvailability.unavailable,
                  reason: available
                      ? null
                      : AppleUnavailableReason.modelNotReady,
                  supportsCurrentLocale: true,
                ),
              ).toJson(),
            );
          },
        ),
      );
      addTearDown(client.dispose);
      const hello = {
        'protocolVersion': kConduitProtocolVersion,
        'clientName': 'conduit-exact',
        'clientVersion': '1',
        'windowKind': 'main',
        'locale': 'en',
      };
      final handshake = await call('system.handshake', hello);
      expect(handshake['capabilities']['notOffered'], isNot(contains('apple')));
      expect(handshake['capabilities']['notOffered'], contains('calls'));
      expect((await call('apple.choose'))['reason'], 'modelNotReady');
      await call('system.handshake', hello);
      expect(opened, 1);
      available = true;
      final models = AppleModels.fromJson(await call('apple.refresh'));
      expect(models.models.single.model, AppleModelKind.onDevice);
      expect(models.models.single.availability, AppleAvailability.available);
      expect((await call('apple.choose'))['availability'], 'available');
    },
  );
}
