@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/local_conversation_loader.dart'
    show readStoredConversation;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';

/// An answer whose request to a Direct model left out an earlier picture says
/// so, in what is stored of it.
void main() {
  /// Asks in one chat of a model that takes [maxImages] pictures, and answers
  /// what is stored of the answer's statuses.
  Future<
    ({
      Future<List<ChatStatusUpdate>> Function(String text, {String? picture})
      ask,
      ScriptedOpenAi provider,
    })
  >
  start({required int maxImages}) async {
    final temporary = Directory.systemTemp.createTempSync('direct-left-out');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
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
    final model = DirectModelId.encode(
      saved.connections.single.id,
      'scripted-model',
    );
    await runtime.container
        .read(directMaxImagesPerRequestProvider.notifier)
        .set(maxImages);
    final events = EventBus();
    late final TurnsService turns;
    final files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: Directory('${temporary.path}/held')..createSync(),
    );
    addTearDown(files.dispose);
    turns = TurnsService(runtime.container, events, directFiles: files);
    addTearDown(turns.dispose);
    // The end of a turn is told before its answer is stored; this, after.
    final stored = runtime.container
        .read(directRunRegistryProvider)
        .completions;

    String? chatId;
    Future<List<ChatStatusUpdate>> ask(String text, {String? picture}) async {
      final held = picture == null
          ? null
          : await files.hold(
              name: picture,
              bytes: Uint8List.fromList([
                0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
                ...picture.codeUnits,
              ]),
              model: await turns.modelForTurn(model),
              chatId: chatId,
              chat: chatId == null ? null : (await files.chatOf(chatId!)).chat,
              contentType: 'image/png',
            );
      final ended = stored.first;
      final sent = await turns.send(
        SendTurn(
          chatId: chatId,
          model: model,
          text: text,
          fileIds: [?held?.id],
        ),
      );
      chatId = sent.chatId;
      check((await ended).message.id).equals(sent.assistantMessageId);
      final chat = await readStoredConversation(runtime.container, sent.chatId);
      return chat!.messages
          .singleWhere((message) => message.id == sent.assistantMessageId)
          .statusHistory;
    }

    return (ask: ask, provider: provider);
  }

  void names(List<ChatStatusUpdate> told, String picture) => check(told.single)
    ..has((s) => s.action, 'action').equals(kAttachmentsLeftOutAction)
    ..has(
      (s) => s.description,
      'description',
    ).equals(CoreStrings.of('en').attachmentLeftOut(picture));

  test('an earlier picture there is no room for is named at the answer that '
      'did without it, and not again at the next', () async {
    final (:ask, provider: _) = await start(maxImages: 1);
    check(await ask('What bird is this?', picture: 'heron.png')).isEmpty();
    names(await ask('And this one?', picture: 'egret.png'), 'heron.png');
    check(await ask('Which is taller?')).isEmpty();
  });

  test('a picture whose turn was summarized is named at the first answer '
      'without it', () async {
    final (:ask, :provider) = await start(maxImages: 10);
    check(await ask('What bird is this?', picture: 'heron.png')).isEmpty();
    check(await ask('And this one?', picture: 'egret.png')).isEmpty();
    // Three pictures are over what a model of unknown context is sent whole.
    names(await ask('And that?', picture: 'ibis.png'), 'heron.png');
    check(provider.requests).length.equals(4);
    check(await ask('Which is taller?')).isEmpty();
  });
}
