@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/database_provider.dart'
    show directLocalDatabaseProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show keptFilesDirectoryName;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';

/// Has a folder for the drafts' copies of files.
final class _KeptIn extends NoNativeShareStaging {
  const _KeptIn(this.root);

  final Directory root;

  @override
  Future<Directory?> keptRoot() async => root;
}

/// A disk that takes its time to store a draft.
final class _SlowDrafts extends QueryInterceptor {
  Completer<void>? holds;
  bool isFull = false;

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('composer_drafts')) {
      await holds?.future;
      if (isFull) throw StateError('full');
    }
    return super.runInsert(executor, statement, args);
  }
}

/// Messages that wait in a window's chat, over a restart of Conduit.
void main() {
  late Directory storage;
  late InMemoryKeyValueStore preferences;
  late InMemorySecureKeyValueStore secrets;
  late ScriptedOpenAi provider;
  late CoreRuntime runtime;
  late TurnsService turns;
  late DirectFilesService files;
  late DraftItemsService items;
  late DraftsService drafts;
  late Future<void> Function() stop;
  late String model;
  late _SlowDrafts disk;

  Future<void> start() async {
    runtime = await startTestCore(
      storage,
      preferences: preferences,
      secureStore: secrets,
      interceptDatabase: (_) => disk,
    );
    final temporary = TemporaryChats();
    files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: Directory('${storage.path}/held')..createSync(),
    );
    turns = TurnsService(
      runtime.container,
      EventBus(),
      directFiles: files,
      temporary: temporary,
    );
    items = DraftItemsService(runtime.container);
    drafts = DraftsService(
      runtime.container,
      temporary: temporary,
      windowsPickModels: true,
      items: items,
    );
    turns
      ..keepsSent = drafts.keepSent
      ..draftItems = items;
    stop = () async {
      stop = () async {};
      await turns.dispose();
      await files.dispose();
      items.dispose();
      await runtime.dispose();
    };
  }

  Future<void> restart() async {
    await stop();
    await start();
  }

  setUp(() async {
    storage = Directory.systemTemp.createTempSync('waiting-kept');
    addTearDown(() => storage.deleteSync(recursive: true));
    Directory('${storage.path}/$keptFilesDirectoryName').createSync();
    final before = ShareStagingPort.hostDefault;
    ShareStagingPort.hostDefault = _KeptIn(storage);
    addTearDown(() => ShareStagingPort.hostDefault = before);
    disk = _SlowDrafts();
    preferences = InMemoryKeyValueStore();
    secrets = InMemorySecureKeyValueStore();
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    await start();
    addTearDown(() => stop());
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const ['scripted-model'],
      ),
    );
    model = DirectModelId.encode(
      saved.connections.single.id,
      'scripted-model',
    );
  });

  /// A chat with an answer that runs until the test ends.
  Future<String> asks({bool temporary = false}) async {
    final running = provider.asked('hold:tide');
    final sent = await turns.send(
      SendTurn(
        model: model,
        text: 'hold:tide The tide is',
        temporary: temporary,
      ),
    );
    await running;
    return sent.chatId;
  }

  Future<UploadedFile> hold(String chatId) async => files.hold(
    name: 'heron.txt',
    bytes: Uint8List.fromList(utf8.encode('Herons at dawn.')),
    model: await turns.modelForTurn(model),
    chatId: chatId,
    chat: (await files.chatOf(chatId)).chat,
    contentType: 'text/plain',
    key: 'heron',
  );

  test('they are in the message box again, in their order and behind what is '
      'there, once, and nothing is sent', () async {
    final chatId = await asks();
    final chat = DraftRef(chatId: chatId);
    final first = await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'And the ebb?'),
    );
    check(first.kept).isTrue();
    check(first.firstInSession).isFalse();
    await turns.queueAddStored(QueueAdd(chatId: chatId, text: 'And the flood?'));
    await drafts.save(DraftSave(chatId: chatId, text: 'Half a thought'));
    check((await drafts.get(chat)).text).equals('Half a thought');

    final asked = provider.requests.length;
    await restart();
    const all = 'Half a thought\n\nAnd the ebb?\n\nAnd the flood?';
    check((await drafts.get(chat)).text).equals(all);
    check(turns.queueGet(chatId).drafts).isEmpty();
    await restart();
    check((await drafts.get(chat)).text).equals(all);
    check(provider.requests).length.equals(asked);
  });

  test('a file kept on this computer is there again, and its copy goes with the '
      'draft', () async {
    final chatId = await asks();
    final file = await hold(chatId);
    await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'Read it', fileIds: [file.id]),
    );
    await turns.queuedCopiesMade();
    await turns.queueAddStored(QueueAdd(chatId: chatId, text: 'And this'));

    await restart();
    final draft = await drafts.get(DraftRef(chatId: chatId));
    final again = draft.items!.single.file!;
    check(again.name).equals('heron.txt');
    check(again.failed).isFalse();
    check(again.destination).equals('device');
    final context = await drafts.contextFor(chatId, null);
    check(utf8.decode(await items.bytes(context, again.kept!)))
        .equals('Herons at dawn.');
    final kept = Directory('${storage.path}/$keptFilesDirectoryName');
    await drafts.save(DraftSave(chatId: chatId, text: '', items: const []));
    await items.sweep();
    check(kept.listSync()).isEmpty();
  });

  test('ended before the copy of its file is made, the words are there, and the '
      'file by its name', () async {
    final chatId = await asks();
    final file = await hold(chatId);
    // No copy can be made here.
    ShareStagingPort.hostDefault = const NoNativeShareStaging();
    await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'Read it', fileIds: [file.id]),
    );
    await turns.queuedCopiesMade();
    await restart();
    final draft = await drafts.get(DraftRef(chatId: chatId));
    check(draft.text).equals('Read it');
    final again = draft.items!.single.file!;
    check(again.name).equals('heron.txt');
    check(again.failed).isTrue();
    check(again.kept).isNull();
  });

  test('ended before the window has emptied its draft, the message is there '
      'once', () async {
    final chatId = await asks();
    await drafts.save(DraftSave(chatId: chatId, text: 'And the ebb?'));
    await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'And the ebb?', fromDraft: true),
    );
    await restart();
    check((await drafts.get(DraftRef(chatId: chatId))).text)
        .equals('And the ebb?');
  });

  test('the window hears that it is queued once it is stored', () async {
    final chatId = await asks();
    final holds = disk.holds = Completer<void>();
    var heard = false;
    final added = turns
        .queueAddStored(QueueAdd(chatId: chatId, text: 'And the ebb?'))
        .whenComplete(() => heard = true);
    await pumpEventQueue(times: 100);
    check(turns.queueGet(chatId).drafts).length.equals(1);
    check(heard).isFalse();
    holds.complete();
    await added;
  });

  test('one that can\'t be stored waits all the same, and the window hears that '
      'it is not kept', () async {
    final chatId = await asks();
    disk.isFull = true;
    final state = await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'And the ebb?'),
    );
    check(state.kept).isFalse();
    check(state.drafts).length.equals(1);
    disk.isFull = false;
    final next = await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'And the flood?'),
    );
    check(next.kept).isTrue();
    await restart();
    check((await drafts.get(DraftRef(chatId: chatId))).text)
        .equals('And the ebb?\n\nAnd the flood?');
  });

  test('one that was sent, and one taken out, are not there again', () async {
    final chatId = await asks();
    final out = await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'Never mind'),
    );
    turns.queueRemove(
      QueueDraftRef(chatId: chatId, draftId: out.drafts.single.id),
    );
    final file = await hold(chatId);
    await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'And the ebb?', fileIds: [file.id]),
    );
    await turns.queuedCopiesMade();
    final kept = Directory('${storage.path}/$keptFilesDirectoryName');
    check(kept.listSync()).length.equals(1);
    final asked = provider.asked('And the ebb?');
    provider.release('tide');
    await asked;
    while (kept.listSync().isNotEmpty) {
      await pumpEventQueue();
    }
    await restart();
    check((await drafts.get(DraftRef(chatId: chatId))).text).isEmpty();
  });

  test('nothing of a temporary chat is stored, and it says so once', () async {
    final chatId = await asks(temporary: true);
    for (final first in [true, false]) {
      final state = await turns.queueAddStored(
        QueueAdd(chatId: chatId, text: 'And the ebb?'),
      );
      check(state.kept).isFalse();
      check(state.firstInSession).equals(first);
    }
    final database = runtime.container.read(directLocalDatabaseProvider);
    check(await database.select(database.composerDrafts).get()).isEmpty();
  });
}
