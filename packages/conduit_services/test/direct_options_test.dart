@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// A provider that names its one model once [named] is over.
Future<({String url, Completer<void> asked})> _provider(
  Completer<void> named,
) async {
  final asked = Completer<void>();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    await request.drain<void>();
    if (!asked.isCompleted) asked.complete();
    await named.future;
    request.response
      ..headers.contentType = ContentType.json
      ..write(
        jsonEncode({
          'object': 'list',
          'data': [
            {'id': 'reef', 'object': 'model'},
          ],
        }),
      );
    await request.response.close();
  });
  return (url: 'http://127.0.0.1:${server.port}/v1', asked: asked);
}

void main() {
  test('the images per request are there while a connection still has to name '
      'its models; those are told of once it has', () async {
    final folder = Directory.systemTemp.createTempSync('direct-options');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(folder);
    addTearDown(runtime.dispose);
    var told = Completer<void>();
    final direct = DirectService(
      runtime.container,
      modelsNamed: () => told.complete(),
    );

    Future<void> adds(String name, {required int known}) async {
      final named = Completer<void>();
      final provider = await _provider(named);
      await direct.save(
        DirectConnectionEdit(
          name: name,
          kind: DirectKind.openai,
          baseUrl: provider.url,
        ),
      );
      final asked = direct.options();
      await provider.asked.future;
      DirectOptions? answer;
      unawaited(asked.then((options) => answer = options));
      await pumpEventQueue();
      expect(answer?.imagesPerRequest, 10);
      expect(answer?.imagesPerRequestChoices, isNotEmpty);
      expect(answer?.contextModels, hasLength(known));
      expect(told.isCompleted, isFalse);

      named.complete();
      await told.future;
      told = Completer();
      expect((await direct.options()).contextModels, hasLength(known + 1));
      await pumpEventQueue();
      expect(told.isCompleted, isFalse, reason: 'nothing more to tell');
    }

    await adds('Shed', known: 0);
    // Beside one whose models are known, those stay.
    await adds('Pier', known: 1);
  });
}
