@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';

/// A picture uploaded to Open WebUI goes to an on-device Direct model as
/// it does on the phone: the core reads it from the server and sends it
/// inline. Files held on this computer are not the only way in.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late ScriptedOpenAi provider;
  late TurnsService turns;
  late DirectFilesService files;
  late String model;
  final events = EventBus();

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('direct-server-picture');
    runtime = await startTestCore(
      temporary,
      overrides: [apiServiceProvider.overrideWithValue(_PictureServer())],
    );
    provider = await ScriptedOpenAi.start();
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    model = DirectModelId.encode(saved.connections.single.id, 'scripted-model');
    files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
    );
    turns = TurnsService(runtime.container, events, directFiles: files);
  });

  tearDownAll(() async {
    await turns.dispose();
    await files.dispose();
    await provider.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  test('an Open WebUI picture\'s id goes to an on-device Direct model as the '
      'picture', () async {
    final asked = provider.asked('Look at the uploaded heron');
    await turns.send(
      SendTurn(
        model: model,
        text: 'Look at the uploaded heron',
        fileIds: const <String>['owui-heron'],
      ),
    );
    check(jsonEncode(await asked))
        .contains('data:image/png;base64,${base64Encode(_heron)}');
  });

  test('an Open WebUI document\'s id is refused before anything is written, '
      'and the composer offers no server file for the model', () async {
    final before = provider.requests.length;
    await check(
      turns.send(
        SendTurn(
          model: model,
          text: 'Read the uploaded notes',
          fileIds: const <String>['owui-notes'],
        ),
      ),
    ).throws<RpcError>(
      (error) => error
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.invalidParams)
        ..has((e) => e.args['reason'], 'reason').equals('notPicture'),
    );
    check(provider.requests.length).equals(before);
    final options = await ComposerService(
      runtime.container,
      readChat: turns.readChat,
    ).options(ComposerOptionsQuery(modelId: model));
    check(options.attachmentRoute?.destination).equals('device');
    check(options.attachments.serverFiles).isFalse();
  });
}

/// A PNG's signature and a few bytes.
final Uint8List _heron = Uint8List.fromList(const <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4, //
]);

/// The account's server, holding a picture, `owui-heron`, and a document,
/// `owui-notes`.
final class _PictureServer extends ApiService {
  _PictureServer()
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'http://127.0.0.1:9',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    return <String, dynamic>{
      'id': fileId,
      'meta': <String, dynamic>{
        'content_type': switch (fileId) {
          'owui-heron' => 'image/png',
          'owui-notes' => 'text/plain',
          _ => throw StateError('no file $fileId'),
        },
      },
    };
  }

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    if (fileId != 'owui-heron') throw StateError('no file $fileId');
    return base64Encode(_heron);
  }
}
