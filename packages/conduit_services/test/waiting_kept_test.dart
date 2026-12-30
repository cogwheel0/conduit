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
  Completer<void> writes = Completer<void>();
  bool isFull = false;

  /// While set, a look at what all drafts hold waits for it, once it is
  /// [looked].
  Completer<void>? holdsLook;
  Completer<void> looked = Completer<void>();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (holdsLook case final holds?
        when statement.contains('composer_items') &&
            !statement.contains('WHERE')) {
      if (!looked.isCompleted) looked.complete();
      await holds.future;
    }
    return super.runSelect(executor, statement, args);
  }

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('composer_drafts')) {
      if (!writes.isCompleted) writes.complete();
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
  late EventBus events;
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
      events = EventBus(),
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
    await drafts.save(
      DraftSave(
        chatId: chatId,
        text: '',
        items: const [],
        returned: draft.returned,
      ),
    );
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

  /// What a draft holds as the window saves it: [name], with a copy.
  Future<DraftItemDto> attached(String name, String text) async => DraftItemDto(
    file: DraftFileDto(
      name: name,
      size: text.length,
      kept: await items.keep(name, Stream.value(utf8.encode(text))),
      destination: 'device',
    ),
  );
  List<String?> named(Draft draft) => [
    for (final item in draft.items!) item.file?.name,
  ];

  test('a queued message takes only what it has out of a draft that is newer '
      'by then', () async {
    final chatId = await asks();
    final file = await hold(chatId);
    await drafts.save(
      DraftSave(
        chatId: chatId,
        text: 'Something newer',
        items: [
          await attached('heron.txt', 'Herons at dawn.'),
          await attached('jug.txt', 'A jug.'),
        ],
      ),
    );
    await turns.queueAddStored(
      QueueAdd(
        chatId: chatId,
        text: 'Read it',
        fileIds: [file.id],
        fromDraft: true,
      ),
    );
    final draft = await drafts.get(DraftRef(chatId: chatId));
    check(draft.text).equals('Something newer');
    check(named(draft)).deepEquals(['jug.txt']);
    await restart();
    final again = await drafts.get(DraftRef(chatId: chatId));
    check(again.text).equals('Something newer\n\nRead it');
    check(named(again)).deepEquals(['jug.txt', 'heron.txt']);
  });

  test('a name picked in it does not keep it in the draft', () async {
    final chatId = await asks();
    const text = 'Ask @Owl about it';
    await drafts.save(DraftSave(chatId: chatId, text: text));
    await turns.queueAddStored(
      QueueAdd(
        chatId: chatId,
        text: text,
        mentions: const [
          ComposerMentionDto(start: 4, end: 8, id: 'owl', label: 'Owl'),
        ],
        fromDraft: true,
      ),
    );
    await restart();
    check((await drafts.get(DraftRef(chatId: chatId))).text).equals(text);
  });

  // The answer that shows it is lost, or comes once the window can't use it.
  test('what came back is there until a save names it, whatever is stored '
      'meanwhile', () async {
    final chatId = await asks();
    final chat = DraftRef(chatId: chatId);
    final file = await hold(chatId);
    await drafts.save(DraftSave(chatId: chatId, text: 'Half a thought'));
    await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'Read it', fileIds: [file.id]),
    );
    await turns.queuedCopiesMade();
    await restart();
    const back = 'Half a thought\n\nRead it';
    final lost = await drafts.get(chat);
    check(lost.text).equals(back);
    check(named(lost)).deepEquals(['heron.txt']);

    await drafts.save(DraftSave(chatId: chatId, text: 'Half a thought, or'));
    await drafts.save(DraftSave(chatId: chatId, items: const []));
    final again = await drafts.get(chat);
    check(again.text).equals('Half a thought, or\n\nRead it');
    check(named(again)).deepEquals(['heron.txt']);
    check(again.returned).isNotNull().deepEquals(lost.returned!);

    await restart();
    final last = await drafts.get(chat);
    check(last.text).equals(again.text);
    await drafts.save(DraftSave(chatId: chatId, returned: last.returned));
    for (var run = 0; run < 2; run++) {
      final now = await drafts.get(chat);
      check((now.text, now.returned)).equals((again.text, null));
      check(named(now)).deepEquals(['heron.txt']);
      await restart();
    }
    // It is the draft's now.
    await drafts.save(DraftSave(chatId: chatId, text: '', items: const []));
    final none = await drafts.get(chat);
    check(none.text).isEmpty();
    check(none.items).isNotNull().isEmpty();
  });

  test('a save of the files that names it takes one of them out, and leaves the '
      'words', () async {
    final chatId = await asks();
    final chat = DraftRef(chatId: chatId);
    final file = await hold(chatId);
    await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'Read it', fileIds: [file.id]),
    );
    await turns.queuedCopiesMade();
    await restart();
    final back = await drafts.get(chat);
    check(named(back)).deepEquals(['heron.txt']);
    await drafts.save(
      DraftSave(chatId: chatId, items: const [], returned: back.returned),
    );
    final now = await drafts.get(chat);
    check((now.text, now.returned)).equals(('Read it', null));
    check(named(now)).isEmpty();
  });

  test('a save that names it has it in its own words, once', () async {
    final chatId = await asks();
    final chat = DraftRef(chatId: chatId);
    await turns.queueAddStored(QueueAdd(chatId: chatId, text: 'Read it'));
    await restart();
    final back = await drafts.get(chat);
    await drafts.save(
      DraftSave(
        chatId: chatId,
        text: 'Read it, please',
        returned: back.returned,
      ),
    );
    check((await drafts.get(chat)).text).equals('Read it, please');
  });

  test('a save that began before a message came back leaves what that '
      'brought', () async {
    final chatId = await asks();
    final file = await hold(chatId);
    await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'Read it', fileIds: [file.id]),
    );
    await restart();
    disk
      ..looked = Completer<void>()
      ..holdsLook = Completer<void>();
    final saving = drafts.save(DraftSave(chatId: chatId, items: const []));
    await disk.looked.future;
    final back = await drafts.get(DraftRef(chatId: chatId));
    check(named(back)).deepEquals(['heron.txt']);
    disk.holdsLook!.complete();
    disk.holdsLook = null;
    await saving;
    check(named(await drafts.get(DraftRef(chatId: chatId))))
        .deepEquals(['heron.txt']);
  });

  test('a save whose words are still being stored as a message comes back '
      'leaves its file', () async {
    final chatId = await asks();
    final file = await hold(chatId);
    await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'Read it', fileIds: [file.id]),
    );
    await restart();
    final place = await drafts.contextFor(chatId, null);
    disk
      ..writes = Completer<void>()
      ..holds = Completer<void>();
    final saving = drafts.save(
      DraftSave(chatId: chatId, text: 'Half a thought', items: const []),
    );
    await disk.writes.future;
    // A window that reads the draft is in line right behind those words.
    final back = place.store!.readAll(place.scope, place.chatId);
    disk.holds!.complete();
    disk.holds = null;
    await [saving, back].wait;
    final draft = await drafts.get(DraftRef(chatId: chatId));
    check(draft.text).equals('Half a thought\n\nRead it');
    check(named(draft)).deepEquals(['heron.txt']);
  });

  test('of two saves on their way at once, the draft holds what the last '
      'says', () async {
    final chatId = await asks();
    final one = await attached('heron.txt', 'Herons at dawn.');
    final two = await attached('jug.txt', 'A jug.');
    Future<void> save(List<DraftItemDto> items) =>
        drafts.save(DraftSave(chatId: chatId, items: items));
    await [
      save([one]),
      save([one, two]),
    ].wait;
    check(named(await drafts.get(DraftRef(chatId: chatId))))
        .deepEquals(['heron.txt', 'jug.txt']);
    await [
      save([two]),
      save(const []),
    ].wait;
    await [
      save([one]),
      save(const []),
    ].wait;
    check(named(await drafts.get(DraftRef(chatId: chatId)))).isEmpty();
  });

  test('of two saves at once, one with files, the words are the last '
      'ones', () async {
    final chatId = await asks();
    final one = await attached('heron.txt', 'Herons at dawn.');
    await [
      drafts.save(DraftSave(chatId: chatId, text: 'Half', items: [one])),
      drafts.save(DraftSave(chatId: chatId, text: 'Half a thought')),
    ].wait;
    final draft = await drafts.get(DraftRef(chatId: chatId));
    check(draft.text).equals('Half a thought');
    check(named(draft)).deepEquals(['heron.txt']);
  });

  test('a file that waits in two messages has one copy, which goes with the '
      'last', () async {
    final chatId = await asks();
    final file = await hold(chatId);
    for (final text in ['Read it', 'And again']) {
      await turns.queueAddStored(
        QueueAdd(chatId: chatId, text: text, fileIds: [file.id]),
      );
    }
    await turns.queuedCopiesMade();
    final kept = Directory('${storage.path}/$keptFilesDirectoryName');
    check(kept.listSync()).length.equals(1);
    await restart();
    final draft = await drafts.get(DraftRef(chatId: chatId));
    check(draft.items!).length.equals(1);
    await drafts.save(
      DraftSave(
        chatId: chatId,
        text: '',
        items: const [],
        returned: draft.returned,
      ),
    );
    await items.sweep();
    check(kept.listSync()).isEmpty();
  });

  test('the answer to a queued message tells the queue as it is once that is '
      'stored', () async {
    final chatId = await asks();
    final holds = disk.holds = Completer<void>();
    final adding = turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'And the ebb?'),
    );
    await pumpEventQueue();
    final id = turns.queueGet(chatId).drafts.single.id;
    turns.queueEdit(
      QueueEdit(chatId: chatId, draftId: id, text: 'And the flood?'),
    );
    holds.complete();
    check((await adding).drafts.single.text).equals('And the flood?');
  });

  test('the windows hear of one that can\'t be stored any more after an edit, '
      'and once it can', () async {
    final chatId = await asks();
    await turns.queueAddStored(QueueAdd(chatId: chatId, text: 'And the ebb?'));
    final id = turns.queueGet(chatId).drafts.single.id;
    Future<void> editUntilKeptIs(bool kept, String text) async {
      final told = Completer<void>();
      final done = events.tap((event, _, payload) {
        if (event == ConduitEventSpecs.queueChanged.name &&
            payload['kept'] == kept &&
            !told.isCompleted) {
          told.complete();
        }
      });
      turns.queueEdit(QueueEdit(chatId: chatId, draftId: id, text: text));
      await told.future;
      done();
      check(turns.queueGet(chatId).kept).equals(kept);
    }

    disk.isFull = true;
    await editUntilKeptIs(false, 'And the flood?');
    disk.isFull = false;
    await editUntilKeptIs(true, 'And the moon?');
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
    check(turns.queueGet(chatId).kept).isFalse();
    disk.isFull = false;
    final next = await turns.queueAddStored(
      QueueAdd(chatId: chatId, text: 'And the flood?'),
    );
    check(next.kept).isTrue();
    check(turns.queueGet(chatId).kept).isTrue();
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
    final database = runtime.container.read(directLocalDatabaseProvider);
    final isSent = Completer<void>();
    events.tap((_, _, _) {
      if (turns.queueGet(chatId).drafts.isEmpty && !isSent.isCompleted) {
        isSent.complete();
      }
    });
    final rowGone = database
        .select(database.composerItems)
        .watch()
        .firstWhere((rows) => rows.isEmpty);
    provider.release('tide');
    await isSent.future;
    await rowGone;
    await items.sweep();
    check(kept.listSync()).isEmpty();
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
