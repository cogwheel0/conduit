@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show attachmentRouteForChat;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix, markNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider, selectedModelProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:checks/checks.dart';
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
  late ScriptedOpenAi other;
  late TurnsService turns;
  final events = EventBus();

  /// Answers whose turn said it ended, and the waits for others.
  final finished = <String>{};
  final waiting = <String, Completer<void>>{};
  late DirectFilesService files;
  late Directory held;
  late String model;
  late String otherModel;
  late Model shown;

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('direct-files-test');
    runtime = await startTestCore(temporary);
    provider = await ScriptedOpenAi.start();
    other = await ScriptedOpenAi.start();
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
    held = Directory('${temporary.path}/held')..createSync();
    files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: held,
    );
    turns = TurnsService(runtime.container, events, directFiles: files);
    shown = await turns.modelForTurn(model);
    events.tap((event, _, payload) {
      if (event != ConduitEvents.turnFinished) return;
      final id = payload['messageId'] as String;
      finished.add(id);
      waiting.remove(id)?.complete();
    });
  });

  tearDownAll(() async {
    await turns.dispose();
    await files.dispose();
    await provider.close();
    await other.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

  /// The held files on disk, each folder's owner lock aside.
  List<File> onDisk([Directory? root]) => <File>[
    for (final entry in (root ?? held).listSync(recursive: true))
      if (entry is File && !entry.path.endsWith('.owner')) entry,
  ];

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
    chatId: null,
    chat: null,
    others: others,
    contentType: 'text/plain',
    key: key,
    sequence: sequence,
  );

  /// Completes once the turn writing [messageId] says it ended.
  Future<void> answered(String messageId) {
    if (finished.contains(messageId)) return Future<void>.value();
    return waiting.putIfAbsent(messageId, Completer<void>.new).future;
  }

  /// A chat with one answered turn, to send in again.
  Future<String> answeredChat(String text) async {
    final started = await turns.send(SendTurn(model: model, text: text));
    await answered(started.assistantMessageId);
    return started.chatId;
  }

  /// A PNG's signature followed by [size] bytes in all.
  Uint8List picture(int size) => Uint8List(size)
    ..setAll(0, const <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

  /// Refused by the core's send: its files were held for another model.
  Future<void> heldForAnotherModel(Future<Object?> send) => check(send)
      .throws<RpcError>(
        (error) => error
            .has((e) => e.debugMessage ?? '', 'debugMessage')
            .contains('attached for another model'),
      );

  /// Refused with [code], and [reason] when given.
  Future<void> refused(Future<Object?> call, String code, {String? reason}) =>
      check(call).throws<RpcError>((error) {
        error.has((e) => e.code, 'code').equals(code);
        if (reason != null) {
          error.has((e) => e.args['reason'], 'reason').equals(reason);
        }
      });

  test('a document held here goes with the model\'s own request and is let go '
      'once sent', () async {
    const marker = 'ZQX-DIRECT-HELD-5b1e';
    final note = await hold('heron-notes.txt', 'Herons at dawn. $marker');
    check(DirectFilesService.holds(note.id)).isTrue();
    final asked = provider.asked('What do the heron notes say?');
    await turns.send(
      SendTurn(
        model: model,
        text: 'What do the heron notes say?',
        fileIds: <String>[note.id],
      ),
    );
    final request = await asked;
    check(jsonEncode(request)).contains(marker);
    // Gone once the message has it.
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
    );
  });

  test('a file held for one model goes to no other: that model\'s endpoint '
      'hears nothing, and it stays held for its own', () async {
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    final heardHere = provider.requests.length;
    final heardThere = other.requests.length;
    await refused(
      turns.send(
        SendTurn(
          model: otherModel,
          text: 'What do the heron notes say?',
          fileIds: <String>[note.id],
        ),
      ),
      ConduitErrorCodes.conflict,
      reason: 'heldForAnother',
    );
    // Nor for its own model in a chat it was not attached in.
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: 'chat-other'),
      ConduitErrorCodes.conflict,
      reason: 'heldForAnother',
    );
    check(other.requests.length).equals(heardThere);
    check(provider.requests.length).equals(heardHere);
    final turn = await files.forTurn(
      <String>[note.id],
      model: shown,
      chatId: null,
    );
    check(turn.states).length.equals(1);
    await files.release(<String>[note.id]);
  });

  test('the core\'s limits refuse a file before it is held', () async {
    await refused(
      hold('photos.zip', 'not a document'),
      ConduitErrorCodes.invalidParams,
      reason: 'unsupportedDocument',
    );
    final four = <DirectTrayFile>[
      for (final name in ['a.txt', 'b.txt', 'c.txt', 'd.txt'])
        DirectTrayFile(name: name, isImage: false, bytes: 10),
    ];
    await refused(
      hold('e.txt', 'one too many', others: four),
      ConduitErrorCodes.invalidParams,
      reason: 'tooManyDocuments',
    );
  });

  test('a chat whose files the core sends elsewhere holds none', () async {
    final elsewhere = DirectFilesService(
      runtime.container,
      resolveModel: (id) async => Model(id: id, name: id),
      readChat: (id) => turns.readChat(id),
    );
    addTearDown(elsewhere.dispose);
    await refused(
      elsewhere.hold(
        name: 'heron-notes.txt',
        bytes: bytes('Herons at dawn.'),
        model: const Model(id: 'kestrel', name: 'Kestrel'),
        chatId: null,
        chat: null,
      ),
      ConduitErrorCodes.conflict,
      reason: 'notDevice',
    );
  });

  test('a held file goes to no compared or queued turn', () async {
    final before = provider.requests.length;
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    await refused(
      turns.send(
        SendTurn(
          model: model,
          text: 'Compare these',
          fileIds: <String>[note.id],
          compareModels: <String>[model, model],
        ),
      ),
      ConduitErrorCodes.invalidParams,
      reason: 'notDevice',
    );
    check(
        () => turns.queueAdd(
          QueueAdd(chatId: 'chat-1', text: 'Then this', fileIds: [note.id]),
        ),
      ).throws<RpcError>()
      ..has((e) => e.code, 'code').equals(ConduitErrorCodes.invalidParams)
      ..has((e) => e.args['reason'], 'reason').equals('notDevice');
    check(provider.requests.length).equals(before);
    // Still held: none of those took it.
    check(
      (await files.forTurn(
        <String>[note.id],
        model: shown,
        chatId: null,
      )).states,
    ).length.equals(1);
    await turns.releaseHeld(HeldFileIds(ids: <String>[note.id]));
  });

  test('files.releaseHeld lets a held file go at once', () async {
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    final result = await turns.releaseHeld(
      HeldFileIds(ids: <String>[note.id, 'owui-file-1']),
    );
    check(result.ok).isTrue();
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
    );
  });

  test('one copy is held per file, the newest try', () async {
    final first = await hold('a.txt', 'first', key: 'k', sequence: 1);
    final second = await hold('a.txt', 'second', key: 'k', sequence: 2);
    await refused(
      files.forTurn(<String>[first.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
    );
    await refused(
      hold('a.txt', 'late', key: 'k', sequence: 1),
      ConduitErrorCodes.conflict,
    );
    final turn = await files.forTurn(
      <String>[second.id],
      model: shown,
      chatId: null,
    );
    check(await turn.states.single.file.readAsString()).equals('second');
    await files.release(<String>[second.id]);
  });

  test('an older try arriving after the newer was let go is refused, and '
      'nothing is left on disk', () async {
    final newer = await hold('b.txt', 'newer', key: 'late', sequence: 2);
    await turns.releaseHeld(HeldFileIds(ids: <String>[newer.id]));
    await refused(
      hold('b.txt', 'older', key: 'late', sequence: 1),
      ConduitErrorCodes.conflict,
      reason: 'superseded',
    );
    check(onDisk()).isEmpty();
  });

  test('two tries of one file written at once leave exactly the newest, '
      'however their writes overlap', () async {
    // Begun together, and the older still being written (a larger file)
    // when the newer arrives.
    final older = 'older ${'x' * (1024 * 1024)}';
    for (final (key, wait) in <(String, bool)>[
      ('together', false),
      ('mid', true),
    ]) {
      Future<UploadedFile?> tryOf(String text, int sequence) => hold(
        'c.txt',
        text,
        key: key,
        sequence: sequence,
      ).then<UploadedFile?>((file) => file, onError: (_) => null);
      final first = tryOf(older, 3);
      if (wait) await Future<void>.delayed(Duration.zero);
      final second = tryOf('newer', 4);
      final kept = (await Future.wait([first, second])).nonNulls.toList();
      final left = onDisk();
      check(left, because: key).length.equals(1);
      check(await left.single.readAsString(), because: key).equals('newer');
      await files.release(<String>[for (final file in kept) file.id]);
      check(onDisk()).isEmpty();
    }
  });

  test('a file whose deletion failed is let go, and deleted at the next '
      'release', () async {
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    final folder = onDisk().single.parent.path;
    // A folder nothing can be deleted from.
    Process.runSync('chmod', <String>['555', folder]);
    addTearDown(() => Process.runSync('chmod', <String>['755', folder]));
    await turns.releaseHeld(HeldFileIds(ids: <String>[note.id]));
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
    );
    check(onDisk()).length.equals(1);
    Process.runSync('chmod', <String>['755', folder]);
    await turns.releaseHeld(const HeldFileIds(ids: <String>[]));
    check(onDisk()).isEmpty();
  });

  test('a file held for an account that signs out or changes is deleted '
      'then, with no hold or release after it', () async {
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    check(onDisk()).length.equals(1);
    // The session in charge ends: a sign-out, or another account.
    runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
    runtime.container.read(openWebUiAuthSessionEpochProvider);
    await pumpEventQueue();
    check(onDisk()).isEmpty();
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
    );
  });

  test('a hold whose account changed before its file was kept is refused, '
      'and nothing is on disk', () async {
    final asked = files.accountNow();
    final writing = files.hold(
      name: 'heron-notes.txt',
      bytes: bytes('Herons at dawn. ${'x' * (1024 * 1024)}'),
      model: await turns.modelForTurn(model),
      chatId: null,
      chat: null,
      account: asked,
    );
    // The session in charge ends while the file is being written.
    await Future<void>.delayed(Duration.zero);
    runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
    runtime.container.read(openWebUiAuthSessionEpochProvider);
    await refused(writing, ConduitErrorCodes.sessionExpired, reason: 'account');
    check(onDisk()).isEmpty();
  });

  test('two sends begun together in one chat: a file held for one model '
      'never reaches the other\'s endpoint', () async {
    final chatId = await answeredChat('Start a race chat');
    final chat = (await files.chatOf(chatId)).chat;
    // Each send's picture is read while the other goes on: the first one's
    // the sooner.
    final first = picture(1024 * 1024)..setAll(8, utf8.encode('ZQX-RACE-A'));
    final mine = await files.hold(
      name: 'heron.png',
      bytes: first,
      model: shown,
      chatId: chatId,
      chat: chat,
      contentType: 'image/png',
    );
    final theirs = await files.hold(
      name: 'egret.png',
      bytes: picture(8 * 1024 * 1024),
      model: await turns.modelForTurn(otherModel),
      chatId: chatId,
      chat: chat,
      contentType: 'image/png',
    );
    final heardThere = other.requests.length;
    final heardHere = provider.requests.length;
    final heron = turns.send(
      SendTurn(
        chatId: chatId,
        model: model,
        text: 'Look at the heron',
        fileIds: <String>[mine.id],
      ),
    );
    final egret = turns.send(
      SendTurn(
        chatId: chatId,
        model: otherModel,
        text: 'Look at the egret',
        fileIds: <String>[theirs.id],
      ),
    );
    // The heron's picture is read first, by which time the egret's send
    // has chosen its model: the heron's turn is refused, as it would go to
    // the egret's model, and the egret's goes.
    await heldForAnotherModel(heron);
    final sent = await egret;
    await answered(sent.assistantMessageId);
    check(provider.requests.length).equals(heardHere);
    final heard = other.requests.skip(heardThere).toList();
    check(heard).length.equals(1);
    check(jsonEncode(heard))
      ..contains('Look at the egret')
      ..not((it) => it.contains('Look at the heron'))
      ..not((it) => it.contains(base64Encode(first)));
    // Still held for its own message, to send again.
    check(
      (await files.forTurn(
        <String>[mine.id],
        model: shown,
        chatId: chatId,
      )).states,
    ).length.equals(1);
    await files.release(<String>[mine.id]);
  });

  test('a model chosen by another call while a held picture is read: the '
      'send is refused, and neither endpoint hears it', () async {
    final chatId = await answeredChat('Start a picker chat');
    final pic = await files.hold(
      name: 'heron.png',
      bytes: picture(8 * 1024 * 1024),
      model: shown,
      chatId: chatId,
      chat: (await files.chatOf(chatId)).chat,
      contentType: 'image/png',
    );
    // The chat's scope, as a call holds it, with the other model chosen.
    final call = await turns.holdForCall(chatId: chatId, model: otherModel);
    addTearDown(call.release);
    final elsewhere = await turns.modelForTurn(otherModel);
    final selection = call.scope.container.read(selectedModelProvider.notifier);
    // As a model picker does, just after the send has chosen its model.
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
    await heldForAnotherModel(
      turns.send(
        SendTurn(
          chatId: chatId,
          model: model,
          text: 'Look at the heron',
          fileIds: <String>[pic.id],
        ),
      ),
    );
    check(picked).isTrue();
    check(provider.requests.length).equals(heardHere);
    check(other.requests.length).equals(heardThere);
    check(
      (await files.forTurn(
        <String>[pic.id],
        model: shown,
        chatId: chatId,
      )).states,
    ).length.equals(1);
    await files.release(<String>[pic.id]);
  });

  test('a turn\'s held files are judged against the model\'s limits, each '
      'counted once, before any is read', () async {
    final notes = <UploadedFile>[
      for (final name in ['a.txt', 'b.txt', 'c.txt', 'd.txt', 'e.txt'])
        await hold(name, 'Notes in $name'),
    ];
    final target = await turns.modelForTurn(model);
    final once = await files.forTurn(
      <String>[notes[0].id, notes[0].id, notes[1].id],
      model: target,
      chatId: null,
    );
    check(once.states).length.equals(2);
    await refused(
      files.forTurn(
        <String>[for (final note in notes) note.id],
        model: target,
        chatId: null,
      ),
      ConduitErrorCodes.invalidParams,
      reason: 'tooManyDocuments',
    );
    await files.release(<String>[for (final note in notes) note.id]);
  });

  test('a held picture let go while its turn reads it is not sent', () async {
    final pic = await files.hold(
      name: 'heron.png',
      bytes: picture(4 * 1024 * 1024),
      model: shown,
      chatId: null,
      chat: null,
      contentType: 'image/png',
    );
    final reading = files.forTurn(<String>[pic.id], model: shown, chatId: null);
    await files.release(<String>[pic.id]);
    await refused(reading, ConduitErrorCodes.notFound);
  });

  test(
    'an inline picture counts by its decoded size beside a held one',
    () async {
      final inline =
          'data:image/png;base64,${base64Encode(picture(12 * 1024 * 1024))}';
      Future<UploadedFile> held(int size) => files.hold(
        name: 'heron.png',
        bytes: picture(size),
        model: shown,
        chatId: null,
        chat: null,
        contentType: 'image/png',
      );
      // 12 MiB and 5 MiB fit the 20 MiB a message's pictures take.
      final fits = await held(5 * 1024 * 1024);
      final both = await files.forTurn(
        <String>[inline, fits.id],
        model: shown,
        chatId: null,
      );
      check(both.attachmentIds).length.equals(2);
      await files.release(<String>[fits.id]);
      // 12 MiB and 8 MiB and one byte do not.
      final over = await held(8 * 1024 * 1024 + 1);
      await refused(
        files.forTurn(<String>[inline, over.id], model: shown, chatId: null),
        ConduitErrorCodes.invalidParams,
        reason: 'imagesTooLarge',
      );
      await files.release(<String>[over.id]);
    },
  );

  test('an open temporary chat\'s files stay on this computer', () async {
    final started = await turns.send(
      SendTurn(model: model, text: 'A note to self', temporary: true),
    );
    await answered(started.assistantMessageId);
    final options = await ComposerService(
      runtime.container,
      readChat: turns.readChat,
    ).options(ComposerOptionsQuery(modelId: model, chatId: started.chatId));
    check(options.attachmentRoute?.destination).equals('device');
    final read = await files.chatOf(started.chatId);
    final note = await files.hold(
      name: 'heron-notes.txt',
      bytes: bytes('Herons at dawn.'),
      model: shown,
      chatId: started.chatId,
      chat: read.chat,
    );
    // Deleted, it lets its files go as a stored chat does.
    final chats = ChatsService(runtime.container, temporary: turns.temporary)
      ..directFiles = files;
    await chats.delete(started.chatId);
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: started.chatId),
      ConduitErrorCodes.notFound,
    );
  });

  test('a native Hermes chat the app has open gets its own verdict', () async {
    final now = DateTime.utc(2026, 12, 10);
    final chat = markNativeHermesConversation(
      Conversation(
        id: '${kHermesSessionConversationIdPrefix}harbour-1',
        title: 'Tide tables',
        createdAt: now,
        updatedAt: now,
        metadata: const <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': 'harbour-1',
        },
      ),
    );
    // A host with Hermes, as the desktop's daemon is: no gateway set up, so
    // the session reads as empty.
    final hermes = HermesService(runtime.container);
    addTearDown(hermes.dispose);
    final app = TurnsService(runtime.container, EventBus(), hermes: hermes);
    addTearDown(app.dispose);
    final options = await ComposerService(
      runtime.container,
      readChat: app.readChat,
    ).options(ComposerOptionsQuery(modelId: model, chatId: chat.id));
    final expected = attachmentRouteForChat(
      runtime.container,
      chat: chat,
      model: shown,
    );
    check(options.attachmentRoute?.destination)
        .equals(expected.destination.name);
  });

  test('a chat deleted with a file held lets it go', () async {
    final started = await turns.send(
      SendTurn(model: model, text: 'Start a heron chat'),
    );
    await answered(started.assistantMessageId);
    final note = await files.hold(
      name: 'heron-notes.txt',
      bytes: bytes('Herons at dawn.'),
      model: await turns.modelForTurn(model),
      chatId: started.chatId,
      chat: (await files.chatOf(started.chatId)).chat,
    );
    check(onDisk()).length.equals(1);
    final chats = ChatsService(runtime.container)..directFiles = files;
    await chats.delete(started.chatId);
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: started.chatId),
      ConduitErrorCodes.notFound,
    );
    check(onDisk()).isEmpty();
  });

  test('a chat that cannot be read holds no file', () async {
    final read = await files.chatOf('no-such-chat');
    check(read.unread).isTrue();
    await refused(
      files.hold(
        name: 'heron-notes.txt',
        bytes: bytes('Herons at dawn.'),
        model: await turns.modelForTurn(model),
        chatId: 'no-such-chat',
        chat: read.chat,
      ),
      ConduitErrorCodes.conflict,
      reason: 'notKnown',
    );
    check(onDisk()).isEmpty();
  });

  test('a run that ended without letting go leaves nothing for the next one, '
      'and a live folder is left alone', () async {
    final root = Directory('${temporary.path}/sweep')..createSync();
    final left = Directory('${root.path}/conduit-direct-files-ended')
      ..createSync();
    File('${left.path}/.owner').createSync();
    File('${left.path}/0a1b').writeAsStringSync('Herons at dawn.');
    final first = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: root,
    );
    addTearDown(first.dispose);
    // Swept as the host starts, before any file is held.
    await first.sweepLeftovers();
    check(left.existsSync()).isFalse();
    await first.hold(
      name: 'a.txt',
      bytes: bytes('first'),
      model: await turns.modelForTurn(model),
      chatId: null,
      chat: null,
    );
    final second = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: root,
    );
    addTearDown(second.dispose);
    await second.hold(
      name: 'b.txt',
      bytes: bytes('second'),
      model: await turns.modelForTurn(model),
      chatId: null,
      chat: null,
    );
    check([for (final file in onDisk(root)) file.readAsStringSync()]..sort())
        .deepEquals(<String>['first', 'second']);
    await first.dispose();
    await second.dispose();
    check(onDisk(root)).isEmpty();
  });

  test('the composer is told where the files go, with the limits', () async {
    final options = await ComposerService(
      runtime.container,
      readChat: turns.readChat,
    ).options(ComposerOptionsQuery(modelId: model));
    check(options.attachmentRoute?.destination).equals('device');
    check(options.directLimits?.maxDocuments).equals(kDirectMaxLocalDocuments);
    check(options.directLimits?.maxDocumentBytes)
        .equals(kDirectMaxLocalDocumentBytes);
  });

  test('where the files go is not known for a model not found or a chat not '
      'read, whatever the selection\'s files do', () async {
    final selection = runtime.container.read(selectedModelProvider.notifier);
    final previous = runtime.container.read(selectedModelProvider);
    selection.set(await turns.modelForTurn(model));
    addTearDown(() => selection.set(previous));
    final composer = ComposerService(
      runtime.container,
      readChat: turns.readChat,
    );
    final selected = await composer.options(const ComposerOptionsQuery());
    check(selected.attachmentRoute?.destination).equals('device');
    final unfound = await composer.options(
      ComposerOptionsQuery(modelId: 'no-such-model'),
    );
    check(unfound.attachmentRoute).isNull();
    check(unfound.directLimits).isNull();
    final unread = await composer.options(
      ComposerOptionsQuery(modelId: model, chatId: 'no-such-chat'),
    );
    check(unread.attachmentRoute).isNull();
    check(unread.directLimits).isNull();
  });
}
