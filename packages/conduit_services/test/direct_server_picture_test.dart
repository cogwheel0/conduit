@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/model.dart';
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
  late ScriptedOpenAi other;
  late String otherModel;
  final finished = <String>{};
  final waiting = <String, Completer<void>>{};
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
    other = await ScriptedOpenAi.start();
    final both = await direct.save(
      DirectConnectionEdit(
        name: 'Other',
        kind: DirectKind.openai,
        baseUrl: other.baseUrl,
        manualModelIds: const <String>['other-model'],
      ),
    );
    otherModel = DirectModelId.encode(
      both.connections.singleWhere((c) => c.name == 'Other').id,
      'other-model',
    );
    events.tap((event, _, payload) {
      if (event != ConduitEvents.turnFinished) return;
      final id = payload['messageId'] as String;
      finished.add(id);
      waiting.remove(id)?.complete();
    });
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
    await other.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  Future<void> answered(String messageId) {
    if (finished.contains(messageId)) return Future<void>.value();
    return waiting.putIfAbsent(messageId, Completer<void>.new).future;
  }

  test('a model chosen by another call while a send reads its server '
      'picture: the send is refused, and neither endpoint hears it', () async {
    final first = await turns.send(
      SendTurn(model: model, text: 'Start a picture chat'),
    );
    await answered(first.assistantMessageId);
    final chatId = first.chatId;
    final call = await turns.holdForCall(chatId: chatId, model: otherModel);
    addTearDown(call.release);
    final elsewhere = await turns.modelForTurn(otherModel);
    final selection = call.scope.container.read(selectedModelProvider.notifier);
    var picked = false;
    final watch = call.scope.container.listen<Model?>(selectedModelProvider, (
      _,
      next,
    ) {
      if (picked || next?.id != model) return;
      picked = true;
      scheduleMicrotask(() => selection.set(elsewhere));
    });
    addTearDown(watch.close);
    final heardHere = provider.requests.length;
    final heardThere = other.requests.length;
    await check(
      turns.send(
        SendTurn(
          chatId: chatId,
          model: model,
          text: 'Look at the uploaded heron again',
          fileIds: const <String>['owui-heron'],
        ),
      ),
    ).throws<RpcError>(
      (error) => error
          .has((e) => e.debugMessage ?? '', 'debugMessage')
          .contains('attached for another model'),
    );
    check(picked).isTrue();
    check(provider.requests.length).equals(heardHere);
    check(other.requests.length).equals(heardThere);
  });

  for (final (id, kind) in [
    ('owui-heron', 'its type'),
    ('owui-egret', 'its name alone'),
  ]) {
    test('an Open WebUI file\'s id goes to an on-device Direct model as the '
        'picture it is by $kind', () async {
      final asked = provider.asked('Look at $id');
      await turns.send(
        SendTurn(model: model, text: 'Look at $id', fileIds: <String>[id]),
      );
      check(jsonEncode(await asked))
          .contains('data:image/png;base64,${base64Encode(_heron)}');
    });
  }

  test(
    'an Open WebUI document\'s id is refused before anything is written',
    () async {
      final before = provider.requests.length;
      final chats = await runtime.container.read(conversationsProvider.future);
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
      check((await runtime.container.read(conversationsProvider.future)).length)
          .equals(chats.length);
    },
  );

  for (final (what, message, reason) in [
    (
      'an Open WebUI document',
      const SendTurn(
        text: 'Read the uploaded notes',
        fileIds: <String>['owui-notes'],
        openChat: true,
      ),
      'notPicture',
    ),
    (
      'a note beside the message',
      const SendTurn(
        text: 'Read the note',
        context: <ContextAttachmentDto>[
          ContextAttachmentDto(
            id: 'pier',
            kind: ContextAttachmentKind.note,
            name: 'Pier notes',
          ),
        ],
        openChat: true,
      ),
      'contextNotOffered',
    ),
  ]) {
    test('$what is refused for the model the open chat asked, though another '
        'is picked on its way', () async {
      final app = runtime.container;
      final direct = await turns.modelForTurn(model);
      final appTurns = TurnsService(app, EventBus(), followsAppChat: true);
      addTearDown(appTurns.dispose);
      final pick = app.read(selectedModelProvider.notifier)..set(direct);
      final before = provider.requests.length;
      final sending = appTurns.send(message);
      pick.set(const Model(id: 'harbor-model', name: 'Harbor'));
      await check(sending).throws<RpcError>(
        (error) => error.has((e) => e.args['reason'], 'reason').equals(reason),
      );
      check(provider.requests.length).equals(before);
      check(app.read(chatMessagesProvider)).isEmpty();
    });
  }

  test(
    'a server file whose kind could not be read is refused as unread',
    () async {
      final before = provider.requests.length;
      await check(
        turns.send(
          SendTurn(
            model: model,
            text: 'Read the broken upload',
            fileIds: const <String>['owui-broken'],
          ),
        ),
      ).throws<RpcError>(
        (error) =>
            error.has((e) => e.args['reason'], 'reason').equals('fileUnread'),
      );
      check(provider.requests.length).equals(before);
    },
  );
}

/// A PNG's signature and a few bytes.
final Uint8List _heron = Uint8List.fromList(const <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4, //
]);

/// The account's server, holding two pictures, `owui-heron` and, of a type it
/// doesn't know, `owui-egret`, and a document, `owui-notes`.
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
      'filename': fileId == 'owui-egret' ? 'egret.png' : fileId,
      'meta': <String, dynamic>{
        'content_type': switch (fileId) {
          'owui-heron' => 'image/png',
          'owui-egret' => null,
          'owui-notes' => 'text/plain',
          'owui-broken' => throw StateError('the server did not answer'),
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
    if (!const ['owui-heron', 'owui-egret'].contains(fileId)) {
      throw StateError('no file $fileId');
    }
    return base64Encode(_heron);
  }
}
