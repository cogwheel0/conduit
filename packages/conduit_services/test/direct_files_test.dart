@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';

/// A Direct model's files from this computer: held here, refused where the
/// core sends the chat's files elsewhere or past its limits, carried by the
/// model's own request, and let go once sent or no longer wanted.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late ScriptedOpenAi provider;
  late TurnsService turns;
  late DirectFilesService files;
  late String model;

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('direct-files-test');
    runtime = await startTestCore(temporary);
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
    );
    turns = TurnsService(runtime.container, EventBus(), directFiles: files);
  });

  tearDownAll(() async {
    await turns.dispose();
    await files.dispose();
    await provider.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

  Future<UploadedFile> hold(
    String name,
    String text, {
    List<DirectTrayFile> others = const <DirectTrayFile>[],
    String? key,
    int sequence = 0,
  }) async => files.hold(
    name: name,
    bytes: bytes(text),
    model: await turns.modelForTurn(model),
    chat: null,
    others: others,
    contentType: 'text/plain',
    key: key,
    sequence: sequence,
  );

  Matcher refused(String code, {String? reason}) => isA<RpcError>()
      .having((e) => e.code, 'code', code)
      .having((e) => e.args['reason'], 'reason', reason ?? anything);

  test('a document held here goes with the model\'s own request and is let go '
      'once sent', () async {
    const marker = 'ZQX-DIRECT-HELD-5b1e';
    final note = await hold('heron-notes.txt', 'Herons at dawn. $marker');
    expect(DirectFilesService.holds(note.id), isTrue);
    final asked = provider.asked('What do the heron notes say?');
    await turns.send(
      SendTurn(
        model: model,
        text: 'What do the heron notes say?',
        fileIds: <String>[note.id],
      ),
    );
    final request = await asked;
    expect(jsonEncode(request), contains(marker));
    // Gone once the message has it.
    await expectLater(
      files.forTurn(<String>[note.id]),
      throwsA(refused(ConduitErrorCodes.notFound)),
    );
  });

  test('the core\'s limits refuse a file before it is held', () async {
    await expectLater(
      hold('photos.zip', 'not a document'),
      throwsA(
        refused(ConduitErrorCodes.invalidParams, reason: 'unsupportedDocument'),
      ),
    );
    final four = <DirectTrayFile>[
      for (final name in ['a.txt', 'b.txt', 'c.txt', 'd.txt'])
        DirectTrayFile(name: name, isImage: false, bytes: 10),
    ];
    await expectLater(
      hold('e.txt', 'one too many', others: four),
      throwsA(
        refused(ConduitErrorCodes.invalidParams, reason: 'tooManyDocuments'),
      ),
    );
  });

  test('a chat whose files the core sends elsewhere holds none', () async {
    final elsewhere = DirectFilesService(
      runtime.container,
      resolveModel: (id) async => Model(id: id, name: id),
    );
    addTearDown(elsewhere.dispose);
    await expectLater(
      elsewhere.hold(
        name: 'heron-notes.txt',
        bytes: bytes('Herons at dawn.'),
        model: const Model(id: 'kestrel', name: 'Kestrel'),
        chat: null,
      ),
      throwsA(refused(ConduitErrorCodes.conflict, reason: 'notDevice')),
    );
  });

  test('a turn to a model whose files stay here names no other file, and a '
      'held file goes to no other turn', () async {
    final before = provider.requests.length;
    await expectLater(
      turns.send(
        SendTurn(
          model: model,
          text: 'Read the server file',
          fileIds: const <String>['owui-file-1'],
        ),
      ),
      throwsA(refused(ConduitErrorCodes.invalidParams, reason: 'notHeld')),
    );
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    await expectLater(
      turns.send(
        SendTurn(
          model: model,
          text: 'Compare these',
          fileIds: <String>[note.id],
          compareModels: <String>[model, model],
        ),
      ),
      throwsA(refused(ConduitErrorCodes.invalidParams, reason: 'notDevice')),
    );
    expect(
      () => turns.queueAdd(
        QueueAdd(chatId: 'chat-1', text: 'Then this', fileIds: [note.id]),
      ),
      throwsA(refused(ConduitErrorCodes.invalidParams, reason: 'notDevice')),
    );
    expect(provider.requests.length, before);
    // Still held: none of those took it.
    expect((await files.forTurn(<String>[note.id])).states, hasLength(1));
    await turns.releaseHeld(HeldFileIds(ids: <String>[note.id]));
  });

  test('files.releaseHeld lets a held file go at once', () async {
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    final result = await turns.releaseHeld(
      HeldFileIds(ids: <String>[note.id, 'owui-file-1']),
    );
    expect(result.ok, isTrue);
    await expectLater(
      files.forTurn(<String>[note.id]),
      throwsA(refused(ConduitErrorCodes.notFound)),
    );
  });

  test('one copy is held per file, the newest try', () async {
    final first = await hold('a.txt', 'first', key: 'k', sequence: 1);
    final second = await hold('a.txt', 'second', key: 'k', sequence: 2);
    await expectLater(
      files.forTurn(<String>[first.id]),
      throwsA(refused(ConduitErrorCodes.notFound)),
    );
    await expectLater(
      hold('a.txt', 'late', key: 'k', sequence: 1),
      throwsA(refused(ConduitErrorCodes.conflict)),
    );
    final turn = await files.forTurn(<String>[second.id]);
    expect(await turn.states.single.file.readAsString(), 'second');
    await files.release(<String>[second.id]);
  });

  test('the composer is told where the files go, with the limits', () async {
    final options = await ComposerService(runtime.container)
        .options(ComposerOptionsQuery(modelId: model));
    expect(options.attachmentRoute?.destination, 'device');
    expect(options.directLimits?.maxDocuments, kDirectMaxLocalDocuments);
    expect(
      options.directLimits?.maxDocumentBytes,
      kDirectMaxLocalDocumentBytes,
    );
  });
}
