@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show attachmentRouteForChat;
import 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show ChatSendRefusal;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesSyntheticModel;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix, markNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider, selectedModelProvider;
import 'package:conduit_core/sync/chat_purges.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/account_scope.dart';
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

  /// [uploaded], let go of once the test ends, however it ends: a test
  /// that fails leaves no held file for the next one to find.
  UploadedFile letGoAfter(UploadedFile uploaded) {
    addTearDown(() => files.release(<String>[uploaded.id]));
    return uploaded;
  }

  Future<UploadedFile> hold(
    String name,
    String text, {
    List<DirectTrayFile> others = const <DirectTrayFile>[],
    String? key,
    int sequence = 0,
  }) async => letGoAfter(
    await files.hold(
      name: name,
      bytes: bytes(text),
      model: await turns.modelForTurn(model),
      chatId: null,
      chat: null,
      others: others,
      contentType: 'text/plain',
      key: key,
      sequence: sequence,
    ),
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

  /// A service of its own in a folder of its own: [beforeOwned] gates the
  /// moment between making its folder and taking the folder's lock.
  DirectFilesService serviceAt(
    String name, {
    Future<void> Function()? beforeOwned,
  }) {
    final service = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: Directory('${temporary.path}/$name')..createSync(),
      beforeOwned: beforeOwned,
    );
    addTearDown(service.dispose);
    return service;
  }

  Directory rootOf(String name) => Directory('${temporary.path}/$name');

  /// [text] held by [service] for a new chat with the scripted model.
  Future<UploadedFile> holdAt(
    DirectFilesService service,
    String name,
    String text, {
    String? key,
    int sequence = 0,
    AccountScope? account,
  }) => service.hold(
    name: name,
    bytes: bytes(text),
    model: shown,
    chatId: null,
    chat: null,
    contentType: 'text/plain',
    key: key,
    sequence: sequence,
    account: account,
  );

  /// Refused by the core's send: its files were held for another model.
  Future<void> heldForAnotherModel(Future<Object?> send) => check(send)
      .throws<RpcError>(
        (error) => error
            .has((e) => e.debugMessage ?? '', 'debugMessage')
            .contains('attached for another model'),
      );

  /// Refused with [code], and [reason] when given.
  Future<void> refused(
    Future<Object?> call,
    String code, {
    String? reason,
    String? fileId,
  }) => check(call).throws<RpcError>((error) {
    error.has((e) => e.code, 'code').equals(code);
    if (reason != null) {
      error.has((e) => e.args['reason'], 'reason').equals(reason);
    }
    if (fileId != null) {
      error.has((e) => e.args['fileId'], 'fileId').equals(fileId);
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

  test(
    'a server file named with no server to ask is refused as unread',
    () async {
      final before = provider.requests.length;
      await refused(
        turns.send(
          SendTurn(
            model: model,
            text: 'Read the upload',
            fileIds: const <String>['owui-tide-table'],
          ),
        ),
        ConduitErrorCodes.serverError,
        reason: 'fileUnread',
      );
      check(provider.requests.length).equals(before);
    },
  );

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

  test('an older try still being written when a newer is held is refused, '
      'and only the newest is on disk', () async {
    final reached = Completer<void>();
    final open = Completer<void>();
    final service = serviceAt(
      'overlap',
      beforeOwned: () {
        reached.complete();
        return open.future;
      },
    );
    // Opened before the service stops, whatever the test met.
    addTearDown(() {
      if (!open.isCompleted) open.complete();
    });
    final older = holdAt(service, 'c.txt', 'older', key: 'c', sequence: 3);
    await reached.future;
    final newer = holdAt(service, 'c.txt', 'newer', key: 'c', sequence: 4);
    open.complete();
    await refused(older, ConduitErrorCodes.conflict, reason: 'superseded');
    final kept = await newer;
    final left = onDisk(rootOf('overlap'));
    check(left).length.equals(1);
    check(await left.single.readAsString()).equals('newer');
    await service.release(<String>[kept.id]);
    check(onDisk(rootOf('overlap'))).isEmpty();
  });

  test('a try still on its way keeps its fence, however many other files '
      'come meanwhile', () async {
    final reached = Completer<void>();
    final open = Completer<void>();
    final service = serviceAt(
      'fences',
      beforeOwned: () {
        reached.complete();
        return open.future;
      },
    );
    // Opened before the service stops, whatever the test met.
    addTearDown(() {
      if (!open.isCompleted) open.complete();
    });
    final older = holdAt(service, 'c.txt', 'older', key: 'c', sequence: 1);
    await reached.future;
    final newer = holdAt(service, 'c.txt', 'newer', key: 'c', sequence: 2);
    // Refused as empty, each leaves its fence and nothing on the disk.
    await Future.wait([
      for (var i = 0; i < 1100; i++)
        refused(
          holdAt(service, 'n$i.txt', '', key: 'other-$i'),
          ConduitErrorCodes.invalidParams,
        ),
    ]);
    open.complete();
    await refused(older, ConduitErrorCodes.conflict, reason: 'superseded');
    final kept = await newer;
    await service.release(<String>[kept.id]);
  });

  test('a try arriving while 1,024 other files are on their way keeps its '
      'own fence, and the fences go back to the limit once they end', () async {
    final reached = Completer<void>();
    final open = Completer<void>();
    final service = serviceAt(
      'full-fences',
      beforeOwned: () {
        if (!reached.isCompleted) reached.complete();
        return open.future;
      },
    );
    // Opened before the service stops, whatever the test met.
    addTearDown(() {
      if (!open.isCompleted) open.complete();
    });
    // On their way until the folder is there, and then refused, as an empty
    // newer try of each came meanwhile: none is ever held.
    final others = <Future<void>>[
      for (var i = 0; i < 1024; i++)
        refused(
          holdAt(service, 'n$i.txt', 'note $i', key: 'other-$i'),
          ConduitErrorCodes.conflict,
          reason: 'superseded',
        ),
    ];
    await reached.future;
    await Future.wait([
      for (var i = 0; i < 1024; i++)
        refused(
          holdAt(service, 'n$i.txt', '', key: 'other-$i', sequence: 1),
          ConduitErrorCodes.invalidParams,
        ),
    ]);
    final newer = holdAt(service, 'c.txt', 'newer', key: 'c', sequence: 2);
    await pumpEventQueue();
    final older = holdAt(service, 'c.txt', 'older', key: 'c', sequence: 1);
    open.complete();
    // Refused: the newer try's fence was not the one let go.
    await refused(older, ConduitErrorCodes.conflict, reason: 'superseded');
    final kept = await newer;
    await Future.wait(others);
    // 1,025 keys were on their way: once they end, one key's fence is
    // forgotten, whichever ended first, so an older try of it is kept.
    // Probed until the first kept: a kept try's own fence would make the
    // next trim forget another.
    UploadedFile? probed;
    final keys = <String>['c', for (var i = 0; i < 1024; i++) 'other-$i'];
    for (var i = 0; i < keys.length && probed == null; i++) {
      try {
        probed = await holdAt(
          service,
          'probe.txt',
          'older',
          key: keys[i],
          sequence: -1,
        );
      } on RpcError catch (error) {
        check(error.args['reason']).equals('superseded');
      }
    }
    check(probed).isNotNull();
    await service.release(<String>[kept.id, ?probed?.id]);
  });

  test('a daemon making its folder keeps it from another daemon\'s sweep, '
      'and both hold their files', () async {
    final reached = Completer<void>();
    final open = Completer<void>();
    final making = serviceAt(
      'shared',
      beforeOwned: () {
        reached.complete();
        return open.future;
      },
    );
    // Opened before the service stops, whatever the test met.
    addTearDown(() {
      if (!open.isCompleted) open.complete();
    });
    final first = holdAt(making, 'a.txt', 'first');
    await reached.future;
    // Another daemon on the same folder, sweeping as it starts.
    final other = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: rootOf('shared'),
    );
    addTearDown(other.dispose);
    await holdAt(other, 'b.txt', 'second');
    open.complete();
    await first;
    check(
      [for (final file in onDisk(rootOf('shared'))) file.readAsStringSync()]
        ..sort(),
    ).deepEquals(<String>['first', 'second']);
  });

  test('a folder whose setup failed leaves nothing, and the next hold makes '
      'one', () async {
    var failing = true;
    final service = serviceAt(
      'setup',
      beforeOwned: () async {
        if (!failing) return;
        failing = false;
        throw const FileSystemException('the lock could not be taken');
      },
    );
    await check(holdAt(service, 'a.txt', 'first'))
        .throws<FileSystemException>();
    check(rootOf('setup').listSync()).isEmpty();
    final kept = await holdAt(service, 'b.txt', 'second');
    check([for (final file in onDisk(rootOf('setup'))) file.readAsStringSync()])
        .deepEquals(<String>['second']);
    await service.release(<String>[kept.id]);
  });

  test('an upload on its way to a chat that is deleted is refused, and '
      'nothing is on disk', () async {
    final chatId = await answeredChat('Start a chat to delete');
    final chat = (await files.chatOf(chatId)).chat;
    final reached = Completer<void>();
    final open = Completer<void>();
    final service = serviceAt(
      'deleted',
      beforeOwned: () {
        reached.complete();
        return open.future;
      },
    );
    // Opened before the service stops, whatever the test met.
    addTearDown(() {
      if (!open.isCompleted) open.complete();
    });
    final writing = service.hold(
      name: 'heron-notes.txt',
      bytes: bytes('Herons at dawn.'),
      model: shown,
      chatId: chatId,
      chat: chat,
    );
    await reached.future;
    // As deleting the chat does.
    await service.releaseChat(chatId);
    open.complete();
    await refused(writing, ConduitErrorCodes.conflict, reason: 'chatDeleted');
    check(onDisk(rootOf('deleted'))).isEmpty();
  });

  test('a chat that went on as another is deleted by its new id only: nothing '
      'held for it stays, nor what was on its way to the old one', () async {
    const name = 'went-on';
    final chatId = await answeredChat('Start a chat that goes on');
    final chat = (await files.chatOf(chatId)).chat;
    final reached = Completer<void>();
    final open = Completer<void>();
    final service = serviceAt(
      name,
      beforeOwned: () {
        if (!reached.isCompleted) reached.complete();
        return open.future;
      },
    );
    addTearDown(() {
      if (!open.isCompleted) open.complete();
    });
    Future<UploadedFile> held(String file) => service.hold(
      name: file,
      bytes: bytes('Herons at dawn.'),
      model: shown,
      chatId: chatId,
      chat: chat,
    );
    final early = held('early.txt');
    await reached.future;
    service.goesOnAs(chatId, 'local:next');
    open.complete();
    await early;
    check(onDisk(rootOf(name))).length.equals(1);
    // The old id may be another account's to name by now.
    await service.releaseChat(chatId);
    check(onDisk(rootOf(name))).length.equals(1);
    final late = held('late.txt');
    await service.releaseChat('local:next');
    await refused(late, ConduitErrorCodes.conflict, reason: 'chatDeleted');
    check(onDisk(rootOf(name))).isEmpty();
  });

  test('a file is still its chat\'s after many others went on', () async {
    final chatId = await answeredChat('Start a chat that goes on early');
    final service = serviceAt('many-went-on');
    await service.hold(
      name: 'heron-notes.txt',
      bytes: bytes('Herons at dawn.'),
      model: shown,
      chatId: chatId,
      chat: (await files.chatOf(chatId)).chat,
    );
    service.goesOnAs(chatId, 'local:early');
    for (var i = 0; i < 1100; i++) {
      service.goesOnAs('was-$i', 'is-$i');
    }
    await service.releaseChat('local:early');
    check(onDisk(rootOf('many-went-on'))).isEmpty();
  });

  test('a deleted chat stays marked while an upload to it is on its way, '
      'however many chats are deleted after', () async {
    final chatId = await answeredChat('Start a chat to delete later');
    final chat = (await files.chatOf(chatId)).chat;
    final reached = Completer<void>();
    final open = Completer<void>();
    final service = serviceAt(
      'many-deleted',
      beforeOwned: () {
        reached.complete();
        return open.future;
      },
    );
    addTearDown(() {
      if (!open.isCompleted) open.complete();
    });
    final writing = service.hold(
      name: 'heron-notes.txt',
      bytes: bytes('Herons at dawn.'),
      model: shown,
      chatId: chatId,
      chat: chat,
    );
    await reached.future;
    await service.releaseChat(chatId);
    for (var i = 0; i < 1100; i++) {
      await service.releaseChat('gone-$i');
    }
    open.complete();
    await refused(writing, ConduitErrorCodes.conflict, reason: 'chatDeleted');
    check(onDisk(rootOf('many-deleted'))).isEmpty();
  });

  test('room counted for a folder gone from under a daemon is not held '
      'against the next file', () async {
    final service = serviceAt('full-then-gone');
    final eight = 'x' * (8 * 1024 * 1024);
    for (var i = 0; i < 6; i++) {
      await holdAt(service, 'n$i.txt', eight);
    }
    onDisk(rootOf('full-then-gone')).first.parent.deleteSync(recursive: true);
    final kept = await holdAt(service, 'next.txt', eight);
    await service.release(<String>[kept.id]);
  });

  test('a folder gone from under a daemon is made again, and what it held '
      'there is no longer held', () async {
    final service = serviceAt('vanished');
    final lost = await holdAt(service, 'a.txt', 'first');
    onDisk(rootOf('vanished')).single.parent.deleteSync(recursive: true);
    final kept = await holdAt(service, 'b.txt', 'second');
    check([
      for (final file in onDisk(rootOf('vanished'))) file.readAsStringSync(),
    ]).deepEquals(<String>['second']);
    await refused(
      service.forTurn(<String>[lost.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
      reason: 'heldFileGone',
      fileId: lost.id,
    );
    await service.release(<String>[kept.id]);
  });

  test('a file whose deletion failed is let go, and deleted at the next '
      'release', () async {
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    final path = onDisk().single.path;
    // Something in the way of the delete: a folder where the file was.
    File(path).deleteSync();
    Directory(path).createSync();
    File('$path/x').writeAsStringSync('in the way');
    await turns.releaseHeld(HeldFileIds(ids: <String>[note.id]));
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
    );
    check(FileSystemEntity.typeSync(path))
        .equals(FileSystemEntityType.directory);
    // Out of the way again, as a file: the next release deletes it.
    Directory(path).deleteSync(recursive: true);
    File(path).writeAsStringSync('Herons at dawn.');
    await turns.releaseHeld(const HeldFileIds(ids: <String>[]));
    check(File(path).existsSync()).isFalse();
  });

  test('a file held for an account that signs out or changes is deleted '
      'then, with no hold or release after it', () async {
    final note = await hold('heron-notes.txt', 'Herons at dawn.');
    check(onDisk()).length.equals(1);
    // The session in charge ends: a sign-out, or another account.
    runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
    runtime.container.read(openWebUiAuthSessionEpochProvider);
    await pumpEventQueue();
    // Lets go of nothing itself: it waits for the deletions under way, the
    // one the account change began.
    await files.release(const <String>[]);
    check(onDisk()).isEmpty();
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
    );
  });

  test('a hold whose account changed before its file was kept is refused, '
      'and nothing is on disk', () async {
    final reached = Completer<void>();
    final open = Completer<void>();
    final service = serviceAt(
      'account',
      beforeOwned: () {
        reached.complete();
        return open.future;
      },
    );
    // Opened before the service stops, whatever the test met.
    addTearDown(() {
      if (!open.isCompleted) open.complete();
    });
    final writing = holdAt(
      service,
      'heron-notes.txt',
      'Herons at dawn.',
      account: service.accountNow(),
    );
    await reached.future;
    // The session in charge ends before the file is written.
    runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
    runtime.container.read(openWebUiAuthSessionEpochProvider);
    open.complete();
    await refused(writing, ConduitErrorCodes.sessionExpired, reason: 'account');
    check(onDisk(rootOf('account'))).isEmpty();
  });

  test('two sends begun together in one chat: a file held for one model '
      'never reaches the other\'s endpoint', () async {
    final chatId = await answeredChat('Start a race chat');
    final chat = (await files.chatOf(chatId)).chat;
    final first = picture(32 * 1024)..setAll(8, utf8.encode('ZQX-RACE-A'));
    final mine = await files.hold(
      name: 'heron.png',
      bytes: first,
      model: shown,
      chatId: chatId,
      chat: chat,
      contentType: 'image/png',
    );
    letGoAfter(mine);
    final second = picture(256 * 1024)
      ..setAll(8, utf8.encode('ZQX-RACE-B'));
    final theirs = await files.hold(
      name: 'egret.png',
      bytes: second,
      model: await turns.modelForTurn(otherModel),
      chatId: chatId,
      chat: chat,
      contentType: 'image/png',
    );
    letGoAfter(theirs);
    final heardThere = other.requests.length;
    final heardHere = provider.requests.length;
    // How the two sends interleave is not fixed: each goes to its own
    // model's endpoint, or is refused, because the other chose its model
    // meanwhile (its files were held for another model; the core checks the
    // model and takes it for the send in one step) or is already generating.
    Future<SendTurnAccepted?> wentOrRefused(SendTurn turn) async {
      try {
        return await turns.send(turn);
      } on RpcError catch (error) {
        final busy =
            error.code == ConduitErrorCodes.conflict &&
            error.args['reason'] == 'generating';
        if (!busy) {
          check(error.debugMessage ?? '')
              .contains('attached for another model');
        }
        return null;
      }
    }

    // Each answer is held until both sends went or were refused: one that
    // ended before the other was admitted would be that send's history.
    for (final endpoint in [provider, other]) {
      for (final key in ['heron', 'egret']) {
        addTearDown(() => endpoint.release(key));
      }
    }
    final heronAsked = provider.asked('hold:heron');
    final egretAsked = other.asked('hold:egret');
    final sends = [
      wentOrRefused(
        SendTurn(
          chatId: chatId,
          model: model,
          text: 'hold:heron Look at the heron',
          fileIds: <String>[mine.id],
        ),
      ),
      wentOrRefused(
        SendTurn(
          chatId: chatId,
          model: otherModel,
          text: 'hold:egret Look at the egret',
          fileIds: <String>[theirs.id],
        ),
      ),
    ];
    // Decided: gone as far as its endpoint, or come back either way.
    await Future.wait([
      Future.any([sends[0], heronAsked]),
      Future.any([sends[1], egretAsked]),
    ]);
    provider.release('heron');
    other.release('egret');
    final outcomes = await Future.wait(sends);
    for (final sent in outcomes.nonNulls) {
      await answered(sent.assistantMessageId);
    }
    // A send refused as busy found the other generating, and both checks
    // cannot see the other's choice: one send always goes.
    check(outcomes.nonNulls).isNotEmpty();
    final toHere = provider.requests.skip(heardHere).toList();
    final toThere = other.requests.skip(heardThere).toList();
    final here = jsonEncode(toHere);
    final there = jsonEncode(toThere);
    check(here)
      ..not((it) => it.contains('Look at the egret'))
      ..not((it) => it.contains(base64Encode(second)));
    check(there)
      ..not((it) => it.contains('Look at the heron'))
      ..not((it) => it.contains(base64Encode(first)));
    // Each endpoint hears only its own send: once if it went, never if it
    // was refused.
    for (final (sent, file, heard, text, data) in [
      (outcomes[0], mine, toHere, 'Look at the heron', first),
      (outcomes[1], theirs, toThere, 'Look at the egret', second),
    ]) {
      if (sent != null) {
        check(heard).length.equals(1);
        check(jsonEncode(heard.single))
          ..contains(text)
          ..contains(base64Encode(data));
      } else {
        check(heard).isEmpty();
        // Still held for its own message, to send again.
        check(
          (await files.forTurn(
            <String>[file.id],
            model: await turns.modelForTurn(
              identical(file, mine) ? model : otherModel,
            ),
            chatId: chatId,
          )).states,
        ).length.equals(1);
      }
    }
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
    letGoAfter(pic);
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
      'counted once, before any is read, and a refusal names the file over '
      'them', () async {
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
      fileId: notes[4].id,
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
    letGoAfter(pic);
    // Listened to from the start: the read can be refused before the
    // release returns.
    final reading = refused(
      files.forTurn(<String>[pic.id], model: shown, chatId: null),
      ConduitErrorCodes.notFound,
      reason: 'heldFileGone',
      fileId: pic.id,
    );
    await files.release(<String>[pic.id]);
    await reading;
  });

  test(
    'an inline picture counts by its decoded size beside a held one',
    () async {
      final inline =
          'data:image/png;base64,${base64Encode(picture(12 * 1024 * 1024))}';
      Future<UploadedFile> held(int size) async => letGoAfter(
        await files.hold(
          name: 'heron.png',
          bytes: picture(size),
          model: shown,
          chatId: null,
          chat: null,
          contentType: 'image/png',
        ),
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
        fileId: over.id,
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
    letGoAfter(note);
    // Deleted, it lets its files go as a stored chat does.
    final chats = ChatsService(runtime.container, temporary: turns.temporary)
      ..directFiles = files;
    await chats.delete(started.chatId);
    await refused(
      files.forTurn(<String>[note.id], model: shown, chatId: started.chatId),
      ConduitErrorCodes.notFound,
    );
    // Its scope may still be open: the chat is gone all the same.
    check((await files.chatOf(started.chatId)).unread).isTrue();
    final after = await ComposerService(
      runtime.container,
      readChat: turns.readChat,
    ).options(ComposerOptionsQuery(modelId: model, chatId: started.chatId));
    check(after.attachmentRoute).isNull();
  });

  test('a temporary chat goes on with what was said after its scope closed, with '
      'no Open WebUI account', () async {
    final started = await turns.send(
      SendTurn(model: model, text: 'My heron is Gus', temporary: true),
    );
    await answered(started.assistantMessageId);
    await turns.settled(started.chatId);
    // As its linger does.
    turns.forgetIdle(started.chatId);
    check(turns.hasScope(started.chatId)).isFalse();

    final again = await turns.send(
      SendTurn(
        model: model,
        text: 'What is my heron called?',
        chatId: started.chatId,
      ),
    );
    await answered(again.assistantMessageId);

    check(again.chatId).equals(started.chatId);
    check(provider.requests.last.map((message) => message['content']))
        .deepEquals([
          'My heron is Gus',
          'Answer to: My heron is Gus',
          'What is my heron called?',
        ]);
  });

  test('with no model in the one read of it, where the files go is pending, '
      'whatever is chosen meanwhile', () async {
    final selection = runtime.container.read(selectedModelProvider.notifier);
    final previous = runtime.container.read(selectedModelProvider);
    addTearDown(() => selection.set(previous));
    selection.set(null);
    final now = DateTime.utc(2026, 12, 10);
    final options = await ComposerService(
      runtime.container,
      readChat: (id) async {
        // A Direct model chosen while the options read the chat.
        selection.set(shown);
        return Conversation(
          id: id,
          title: 'Tide tables',
          createdAt: now,
          updatedAt: now,
        );
      },
    ).options(const ComposerOptionsQuery(chatId: 'c-tides'));
    check(options.attachmentRoute?.destination).equals('pending');
    check(options.directLimits).isNull();
  });

  test('a window\'s chat that shows no model takes no file for the selection\'s '
      'service', () async {
    final selection = runtime.container.read(selectedModelProvider.notifier);
    final previous = runtime.container.read(selectedModelProvider);
    addTearDown(() => selection.set(previous));
    selection.set(shown);
    final now = DateTime.utc(2026, 12, 10);
    final options = await ComposerService(
      runtime.container,
      readChat: (id) async => Conversation(
        id: id,
        title: 'Tide tables',
        createdAt: now,
        updatedAt: now,
      ),
    ).options(const ComposerOptionsQuery(chatId: 'c-tides'));
    check(options.attachmentRoute?.destination).equals('pending');
    check(options.directLimits).isNull();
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

  test('a Hermes chat that is not the app\'s, asked for with no model, keeps '
      'its files\' way to the gateway', () async {
    final selection = runtime.container.read(selectedModelProvider.notifier);
    final previous = runtime.container.read(selectedModelProvider);
    addTearDown(() => selection.set(previous));
    final agent = hermesSyntheticModel();
    selection.set(agent);
    final now = DateTime.utc(2026, 12, 10);
    final chat = markNativeHermesConversation(
      Conversation(
        id: '${kHermesSessionConversationIdPrefix}harbour-2',
        title: 'Tide tables',
        createdAt: now,
        updatedAt: now,
        metadata: const <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': 'harbour-2',
        },
      ),
    );
    final options = await ComposerService(
      runtime.container,
      readChat: (_) async => chat,
    ).options(ComposerOptionsQuery(chatId: chat.id));
    final expected = attachmentRouteForChat(
      runtime.container,
      chat: chat,
      model: agent,
      // No gateway is set up here.
      hermesTakesFiles: false,
    );
    check(expected.sendRefusal).not((it) => it.equals(ChatSendRefusal.noModel));
    check(options.attachmentRoute?.destination)
        .equals(expected.destination.name);
    check(options.attachmentRoute?.sendRefusal)
        .equals(expected.sendRefusal?.name);
  });

  test(
    'a chat deleted with a file held lets it go, here or elsewhere',
    () async {
      for (final elsewhere in <bool>[false, true]) {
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
        letGoAfter(note);
        check(onDisk()).length.equals(1);
        if (elsewhere) {
          // Its server no longer has it: the sync purges it and says so.
          runtime.container.read(chatPurgesProvider).report(started.chatId);
          await pumpEventQueue();
          await files.release(const <String>[]);
        } else {
          final chats = ChatsService(runtime.container)..directFiles = files;
          await chats.delete(started.chatId);
        }
        await refused(
          files.forTurn(
            <String>[note.id],
            model: shown,
            chatId: started.chatId,
          ),
          ConduitErrorCodes.notFound,
        );
        check(onDisk()).isEmpty();
      }
    },
  );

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

  // A Direct model on this computer takes no `#` context: a send that
  // carries some is refused before anything is written or sent, whoever
  // sends it.
  test('context goes to no model that takes none', () async {
    final before = provider.requests.length;
    await refused(
      turns.send(
        SendTurn(
          model: model,
          text: 'What do the tide notes say?',
          knowledge: const <KnowledgeSummary>[
            KnowledgeSummary(id: 'kb-tides', name: 'Tide notes'),
          ],
        ),
      ),
      ConduitErrorCodes.unsupported,
      reason: 'contextNotOffered',
    );
    check(provider.requests.length).equals(before);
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
    // The window shows none (a new chat's pick may be gone): its message would
    // be refused, and no file goes to the selection's service either.
    final unnamed = await composer.options(const ComposerOptionsQuery());
    check(unnamed.attachmentRoute?.destination).equals('pending');
    check(unnamed.directLimits).isNull();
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
