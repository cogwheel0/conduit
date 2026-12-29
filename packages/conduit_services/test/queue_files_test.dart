@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/sync/chat_purges.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';
import 'support/step_clock.dart';

/// Files held on this computer for a Direct model, in messages that wait in
/// a queue: they wait where they are held, go with their batch, and are
/// deleted once no message names them, however its wait ended.
void main() {
  late CoreRuntime runtime;
  late ScriptedOpenAi provider;
  late EventBus events;
  late StepClock clock;
  late TurnsService turns;
  late DirectFilesService files;
  late Directory held;
  late String model;
  late String otherModel;

  /// The model the window shows in the chat.
  late String shown;
  late String chatId;
  var sequence = 0;

  Future<void> until(bool Function() ok) {
    if (ok()) return Future<void>.value();
    final done = Completer<void>();
    late final void Function() untap;
    untap = events.tap((_, _, _) {
      if (done.isCompleted || !ok() || done.isCompleted) return;
      done.complete();
      scheduleMicrotask(untap);
    });
    return clock.during(done.future);
  }

  QueueState queue() => turns.queueGet(chatId);

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('queue-files');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model', 'other-model'],
      ),
    );
    final connection = saved.connections.single.id;
    model = shown = DirectModelId.encode(connection, 'scripted-model');
    otherModel = DirectModelId.encode(connection, 'other-model');
    held = Directory('${temporary.path}/held')..createSync();
    events = EventBus();
    clock = StepClock();
    files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: held,
    );
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      directFiles: files,
    )..modelNow = (_) async => shown;
    addTearDown(files.dispose);
    addTearDown(turns.dispose);
    // An answer that runs until the test lets it end.
    final running = provider.asked('hold:tide');
    final sent = await clock.during(
      turns.send(SendTurn(model: model, text: 'hold:tide The tide is')),
    );
    chatId = sent.chatId;
    await clock.during(running);
  });

  /// The held files on disk, by their words.
  List<String> onDisk() {
    while (true) {
      try {
        return <String>[
          for (final entry in held.listSync(recursive: true))
            if (entry is File && !entry.path.endsWith('.owner'))
              utf8.decode(entry.readAsBytesSync(), allowMalformed: true),
        ]..sort();
      } on PathNotFoundException {
        // Deleted since it was listed: looked at again without it.
      }
    }
  }

  /// Lets deletions under way end: until [count] files are left, or no turn
  /// of the event loop changes it.
  Future<void> left(int count) async {
    for (var i = 0; i < 500 && onDisk().length != count; i++) {
      await pumpEventQueue();
    }
    check(onDisk()).length.equals(count);
  }

  Future<UploadedFile> hold(String name, String text) async => files.hold(
    name: name,
    bytes: Uint8List.fromList(utf8.encode(text)),
    model: await turns.modelForTurn(model),
    chatId: chatId,
    chat: (await files.chatOf(chatId)).chat,
    contentType: name.endsWith('.png') ? 'image/png' : 'text/plain',
    key: 'file-${sequence++}',
  );

  Future<QueueState> add(String text, List<UploadedFile> with_) =>
      turns.queueAddToShown(
        QueueAdd(
          chatId: chatId,
          text: text,
          fileIds: <String>[for (final file in with_) file.id],
        ),
      );

  test('files of several messages wait, go with their one batch, and are '
      'deleted once it is sent', () async {
    final note = await hold('heron.txt', 'Herons at dawn.');
    final picture = await hold('tern.png', 'png-bytes');
    final first = await add('What do the notes say?', [note]);
    check(first.drafts.single.attachments.single.name).equals('heron.txt');
    check(first.drafts.single.readiness).equals(QueueDraftReadiness.ready);
    final both = await add('And the picture?', [picture]);
    check(both.drafts.last.attachments.single.image).isTrue();
    check(onDisk()).length.equals(2);

    final asked = provider.asked('What do the notes say?');
    provider.release('tide');
    final request = jsonEncode(await clock.during(asked));
    check(request).contains('Herons at dawn.');
    check(request).contains(base64Encode(utf8.encode('png-bytes')));
    await until(() => queue().drafts.isEmpty && !queue().answering);
    await left(0);
  });

  test('a file held for a new chat goes with a message that waited for the '
      'chat to be made, and into no other', () async {
    Future<UploadedFile> forNewChat(String name) async => files.hold(
      name: name,
      bytes: Uint8List.fromList(utf8.encode('Reeds at $name.')),
      model: await turns.modelForTurn(model),
      chatId: null,
      chat: null,
      contentType: 'text/plain',
      key: 'file-${sequence++}',
    );
    Future<void> isAnothers(Future<Object?> asked) => check(asked)
        .throws<RpcError>(
          (error) => error
              .has((e) => e.args['reason'], 'reason')
              .equals('heldForAnother'),
        );
    final waited = await forNewChat('noon.txt');
    final running = provider.asked('hold:reed');
    final made = await clock.during(
      turns.send(SendTurn(model: model, text: 'hold:reed The reeds are')),
    );
    await clock.during(running);
    final later = await forNewChat('dusk.txt');
    // Neither for the chat there was before, nor what is held since for the
    // next new one.
    await isAnothers(add('In the first chat', [waited]));
    chatId = made.chatId;
    await isAnothers(add('Held later', [later]));

    await add('And at noon?', [waited]);
    check(queue().drafts.single.attachments).length.equals(1);
    // The queue's now: for no chat made since, nor for a new one.
    final next = provider.asked('hold:sedge');
    final another = await clock.during(
      turns.send(SendTurn(model: model, text: 'hold:sedge The sedge is')),
    );
    await clock.during(next);
    for (final elsewhere in [another.chatId, null]) {
      await isAnothers(
        clock.during(
          files.forTurn(
            [waited.id],
            model: await turns.modelForTurn(model),
            chatId: elsewhere,
          ),
        ),
      );
    }
    final asked = provider.asked('And at noon?');
    provider.release('reed');
    final request = await clock.during(asked);
    check(jsonEncode(request)).contains('Reeds at noon.txt.');
    await files.release([later.id]);
  });

  test('a removed message\'s file waits as long as the message can be put '
      'back, and no longer', () async {
    final note = await hold('heron.txt', 'Herons at dawn.');
    final draft = (await add('Read it', [note])).drafts.single.id;
    final ref = QueueDraftRef(chatId: chatId, draftId: draft);
    turns.queueRemove(ref);
    await pumpEventQueue();
    check(onDisk()).length.equals(1);
    check(turns.queueRestore(ref).drafts.single.readiness)
        .equals(QueueDraftReadiness.ready);
    clock.advance(const Duration(seconds: 6));
    await pumpEventQueue();
    check(onDisk()).length.equals(1);

    turns.queueRemove(ref);
    clock.advance(const Duration(seconds: 6));
    await left(0);
  });

  test('one file taken out of a message is deleted, the other goes on '
      'waiting', () async {
    final note = await hold('heron.txt', 'Herons at dawn.');
    final other = await hold('tern.txt', 'Terns at sea.');
    final draft = (await add('Read both', [note, other])).drafts.single;
    turns.queueRemoveFile(
      QueueFileRef(
        chatId: chatId,
        draftId: draft.id,
        key: draft.attachments.first.key,
      ),
    );
    await left(1);
    check(onDisk()).deepEquals(['Terns at sea.']);
  });

  test('a batch never goes to another model with its file: it waits, says '
      'why, and goes once the model is shown again', () async {
    final note = await hold('heron.txt', 'Herons at dawn.');
    await add('Read it', [note]);
    shown = otherModel;
    provider.release('tide');
    await until(() => queue().admissionFailed);
    check(queue().refusalArgs).isNotNull()
      ..has((a) => a['refusal'], 'refusal').equals('attachedForAnotherModel')
      ..has((a) => a['name'], 'name').equals('heron.txt');
    check(provider.requests).length.equals(1);
    check(onDisk()).length.equals(1);

    shown = model;
    final asked = provider.asked('Read it');
    await clock.during(turns.queueRetry(QueueRetry(id: chatId)));
    check(jsonEncode(await clock.during(asked))).contains('Herons at dawn.');
    await left(0);
  });

  test('Stop & Send leaves the running answer alone when the model shown does '
      'not take the message\'s file', () async {
    final note = await hold('heron.txt', 'Herons at dawn.');
    final draft = (await add('Read it', [note])).drafts.single.id;
    shown = otherModel;
    await check(
      clock.during(
        turns.queueSendNow(QueueDraftRef(chatId: chatId, draftId: draft)),
      ),
    ).throws<RpcError>(
      (error) => error
          .has((e) => e.args['refusal'], 'refusal')
          .equals('attachedForAnotherModel'),
    );
    check(queue().answering).isTrue();
    check(queue().drafts).length.equals(1);
    check(onDisk()).length.equals(1);
  });

  test('Stop & Send of a message taken out meanwhile finds it gone, also when '
      'its chat was closed and opened again', () async {
    final note = await hold('heron.txt', 'Herons at dawn.');
    final draft = (await add('Read it', [note])).drafts.single.id;
    final asked = Completer<void>();
    final answer = Completer<String>();
    turns.modelNow = (_) {
      asked.complete();
      return answer.future;
    };
    final sending = turns.queueSendNow(
      QueueDraftRef(chatId: chatId, draftId: draft),
    );
    await clock.during(asked.future);
    turns.queueRemove(QueueDraftRef(chatId: chatId, draftId: draft));
    provider.release('tide');
    await until(() => !queue().answering);
    while (turns.hasScope(chatId)) {
      turns.forgetIdle(chatId);
      await clock.during(pumpEventQueue());
    }
    await clock.during(turns.holdScope(chatId));
    answer.complete(model);
    turns.modelNow = (_) async => shown;
    final done = await clock.during(sending);
    check(done.outcome).equals('unavailable');
    check(done.queue.drafts).isEmpty();
  });

  test('all that waits counts as one message: a file over the limit is '
      'refused as it is queued, and stays the message box\'s', () async {
    for (var i = 0; i < 4; i++) {
      await add('Note $i', [await hold('note-$i.txt', 'Count $i')]);
    }
    final fifth = await hold('note-4.txt', 'Count 4');
    await check(add('One more', [fifth])).throws<RpcError>(
      (error) => error
        ..has((e) => e.args['reason'], 'reason').equals('tooManyDocuments')
        ..has((e) => e.args['fileId'], 'fileId').equals(fifth.id),
    );
    check(queue().drafts).length.equals(4);
    await pumpEventQueue();
    check(onDisk()).length.equals(5);
    await files.release([fifth.id]);
    check(onDisk()).length.equals(4);
  });

  test('a picture sent inline counts beside those held here, whichever is '
      'queued first', () async {
    final bytes = Uint8List(12 * 1024 * 1024);
    final inline = 'data:image/png;base64,${base64Encode(bytes)}';
    Future<UploadedFile> picture() async => files.hold(
      name: 'tern.png',
      bytes: bytes,
      model: await turns.modelForTurn(model),
      chatId: chatId,
      chat: (await files.chatOf(chatId)).chat,
      contentType: 'image/png',
      key: 'file-${sequence++}',
    );
    Future<QueueState> addInline() => turns.queueAddToShown(
      QueueAdd(chatId: chatId, text: 'Inline', fileIds: [inline]),
    );
    Future<void> isTooLarge(Future<Object?> asked) => check(asked)
        .throws<RpcError>(
          (error) => error
              .has((e) => e.args['reason'], 'reason')
              .equals('imagesTooLarge'),
        );
    final first = (await add('Held', [await picture()])).drafts.single.id;
    await isTooLarge(addInline());
    turns.queueRemove(QueueDraftRef(chatId: chatId, draftId: first));
    await addInline();
    final second = await picture();
    await isTooLarge(add('Held', [second]));
    check(queue().drafts).length.equals(1);
    await files.release([second.id]);
  });

  test('a queue held after a failed answer keeps its file until it is '
      'sent', () async {
    final note = await hold('heron.txt', 'Herons at dawn.');
    final first = (await add('fail', const [])).drafts.single.id;
    await add('Read it', [note]);
    await clock.during(
      turns.queueSendNow(QueueDraftRef(chatId: chatId, draftId: first)),
    );
    await until(() => queue().held);
    clock.advance(const Duration(hours: 5));
    await pumpEventQueue();
    check(onDisk()).length.equals(1);
    final asked = provider.asked('Read it');
    await clock.during(turns.queueRetry(QueueRetry(id: chatId)));
    check(jsonEncode(await clock.during(asked))).contains('Herons at dawn.');
    await left(0);
  });

  test('a chat of this computer keeps its queue under the next account, and '
      'the files in it', () async {
    final note = await hold('heron.txt', 'Herons at dawn.');
    final unsent = await hold('tern.txt', 'Terns at sea.');
    await add('Read it', [note]);
    // The session in charge ends: a sign-out, or another account.
    runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
    runtime.container.read(openWebUiAuthSessionEpochProvider);
    await left(1);
    check(onDisk()).deepEquals(['Herons at dawn.']);
    check(queue().drafts).length.equals(1);
    await check(files.forTurn(
      [unsent.id],
      model: await turns.modelForTurn(model),
      chatId: chatId,
    )).throws<RpcError>();

    final asked = provider.asked('Read it');
    provider.release('tide');
    check(jsonEncode(await clock.during(asked))).contains('Herons at dawn.');
    await left(0);
  });

  group('the queue ends with its message unsent:', () {
    setUp(() async {
      await add('Read it', [await hold('heron.txt', 'Herons at dawn.')]);
      check(onDisk()).length.equals(1);
    });

    test('its chat is deleted', () async {
      runtime.container.read(chatPurgesProvider).report(chatId);
      await left(0);
    });

    test('Conduit quits', () async {
      await turns.dispose();
      await files.dispose();
      check(held.listSync()).isEmpty();
    });
  });
}
