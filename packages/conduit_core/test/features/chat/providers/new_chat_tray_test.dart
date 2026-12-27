import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _serverModel = Model(id: 'server-model', name: 'Server model');

final class _FixedHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'key',
    sessionKey: 'memory',
  );
}

final class _Selected extends SelectedModel {
  _Selected(this.initial);

  final Model initial;

  @override
  Model? build() => initial;
}

FileUploadState _file(
  String name, {
  FileUploadStatus status = FileUploadStatus.pending,
}) => FileUploadState(
  file: File('/synthetic/tray/$name'),
  fileName: name,
  fileSize: 3,
  progress: 0,
  status: status,
  isImage: true,
);

Conversation _chat(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Tides',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.openWebUi,
);

/// The box, with a way to put a finished file in it.
final class _Box extends AttachedFilesNotifier {
  void addFinished(FileUploadState file) => state = [...state, file];
}

final class _Boxes extends MessageBoxes {
  bool typed = false;

  @override
  bool get typedInNewChat => typed;
}

/// Files belong to the draft their words belong to.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  late ProviderContainer container;
  late _Boxes boxes;
  var connection = () => 'agent';

  _Box box() => container.read(attachedFilesProvider.notifier) as _Box;
  List<String> shown() => [
    for (final file in container.read(attachedFilesProvider)) file.fileName,
  ];
  void attach(String name) => box().addFinished(_file(name));
  void open(String id) {
    container.read(draftBoxesProvider).opening(_chat(id));
    container.read(activeConversationProvider.notifier).set(_chat(id));
    // The composer shows it.
    container.read(attachedFilesProvider);
    container.read(contextAttachmentsProvider);
  }

  ContextAttachmentsNotifier beside() =>
      container.read(contextAttachmentsProvider.notifier);
  void note(String id) => beside().addNote(noteId: id, displayName: id);
  List<String> notes() => [
    for (final note in container.read(contextAttachmentsProvider)) note.id,
  ];

  void newChat() => startNewChat(container);
  void pick(Model model) {
    container.read(isManualModelSelectionProvider.notifier).set(true);
    container.read(selectedModelProvider.notifier).set(model);
  }

  /// A container whose default model restore picks [defaultModel].
  void start(Model selected, {Model? defaultModel}) {
    boxes = _Boxes();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
        hermesActiveConnectionIdProvider.overrideWith((ref) => connection()),
        messageBoxesProvider.overrideWithValue(boxes),
        attachedFilesProvider.overrideWith(_Box.new),
        selectedModelProvider.overrideWith(() => _Selected(selected)),
        // A named default keeps the restore off device storage.
        appSettingsProvider.overrideWithValue(
          const AppSettings(defaultModel: 'default-model'),
        ),
        defaultModelProvider.overrideWith((ref) async {
          await Future<void>.value();
          if (defaultModel != null) {
            ref.read(selectedModelProvider.notifier).set(defaultModel);
          }
          return defaultModel;
        }),
      ],
    );
    addTearDown(container.dispose);
    container.read(attachedFilesProvider);
    container.read(contextAttachmentsProvider);
  }

  test('each chat keeps its files, and a new chat its own', () {
    start(_serverModel);
    attach('new.png');
    open('a');
    check(shown()).isEmpty();
    attach('a.png');
    open('b');
    check(shown()).isEmpty();
    attach('b.png');
    check(container.read(draftBoxesProvider).held<FileUploadState>())
        .length
        .equals(3);

    // Asked of a chat by itself, shown or not.
    final holds = container.read(draftBoxesProvider).holds;
    check([
      for (final id in ['a', 'b', 'c']) holds(conversationScopedId(_chat(id))),
    ]).deepEquals([true, true, false]);

    newChat();
    check(shown()).deepEquals(['new.png']);
    open('a');
    check(shown()).deepEquals(['a.png']);
    open('b');
    check(shown()).deepEquals(['b.png']);
  });

  test('a file whose chat is left goes on, and comes back as it is by then', () {
    start(_serverModel);
    open('a');
    final waiting = _file('a.png');
    box().addFinished(waiting);
    open('b');

    final done = _file('a.png', status: FileUploadStatus.completed);
    box().updateFileState(waiting.file.path, done, of: waiting);
    check(shown()).isEmpty();
    check(box().latest(waiting)).identicalTo(done);

    open('a');
    check(container.read(attachedFilesProvider).single).identicalTo(done);
  });

  test('a chat a send makes keeps what was added meanwhile, and so does one '
      'that goes on under another id', () {
    start(_serverModel);
    attach('next.png');
    final chats = container.read(activeConversationProvider.notifier);
    chats.set(_chat('local-1'));
    check(shown()).deepEquals(['next.png']);
    chats.remapIdInPlace(fromId: 'local-1', toId: 'server-1');
    check(shown()).deepEquals(['next.png']);
    // Its store is known a moment later than the chat.
    chats.set(
      withChatStorageProvenance(_chat('server-1'), ChatStorageKind.directLocal),
    );
    check(shown()).deepEquals(['next.png']);
    chats.set(_chat('server-1'));
    check(shown()).deepEquals(['next.png']);

    newChat();
    check(shown()).isEmpty();
    open('server-1');
    check(shown()).deepEquals(['next.png']);
  });

  for (final made in [true, false]) {
    test('a chat made by a message from elsewhere, as a call\'s, leaves the '
        'files of New Chat there${made ? '' : ', also when it makes none'}',
        () async {
      start(_serverModel);
      attach('new.png');
      final chats = container.read(activeConversationProvider.notifier);
      await container.read(draftBoxesProvider).apart(() async {
        if (made) chats.set(_chat('call'));
      });
      check(shown()).deepEquals([if (!made) 'new.png']);

      // The next message is the box's own.
      if (made) newChat();
      check(shown()).deepEquals(['new.png']);
      chats.set(_chat('typed'));
      check(shown()).deepEquals(['new.png']);
      await pumpEventQueue();
    });
  }

  test('a chat once opened is told apart from one that is made', () {
    start(_serverModel);
    open('a');
    newChat();
    attach('next.png');
    note('next');
    container.read(activeConversationProvider.notifier).set(_chat('a'));
    check(shown()).deepEquals(['next.png']);
    check(notes()).deepEquals(['next']);
  });

  // The boxes' notifiers are kept as their provider is worked out anew.
  test('a message from elsewhere is sent once, and ends its state, though a '
      'box cannot be worked out', () async {
    start(_serverModel);
    attach('new.png');
    container.invalidate(attachedFilesProvider);
    container.invalidate(contextAttachmentsProvider);
    connection = () => throw StateError('No connection.');
    addTearDown(() => connection = () => 'agent');
    var sent = 0;
    await container.read(draftBoxesProvider).apart(() async {
      sent++;
      pick(hermesSyntheticModel());
    });
    check(sent).equals(1);

    pick(_serverModel);
    check(shown()).deepEquals(['new.png']);
    container.read(activeConversationProvider.notifier).set(_chat('typed'));
    check(shown()).deepEquals(['new.png']);
  });

  test('a chat that could not be stored gives New Chat its files, one from the '
      'server once', () {
    start(_serverModel);
    final table = FileInfo(
      id: 'tides',
      filename: 'tides.csv',
      originalFilename: 'tides.csv',
      size: 3,
      mimeType: 'text/csv',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    box().addRemoteFile(table);
    attach('sent.png');
    final made = _chat('local:made');
    container.read(activeConversationProvider.notifier).set(made);
    check(shown()).deepEquals(['tides.csv', 'sent.png']);

    newChat();
    box().addRemoteFile(table);
    attach('typed.png');
    container.read(draftBoxesProvider).notStored(made);
    check(shown()).deepEquals(['tides.csv', 'sent.png', 'typed.png']);
  });

  test('files follow a chat that gets its id while another is open', () {
    start(_serverModel);
    open('local-1');
    attach('a.png');
    open('b');
    container.read(draftBoxesProvider).moved(
      conversationScopedId(_chat('local-1')),
      conversationScopedId(_chat('server-1')),
    );
    open('server-1');
    check(shown()).deepEquals(['a.png']);

    // And one that is shown.
    container.read(draftBoxesProvider).moved(
      conversationScopedId(_chat('server-1')),
      conversationScopedId(_chat('server-2')),
    );
    container
        .read(activeConversationProvider.notifier)
        .set(_chat('server-2'));
    check(shown()).deepEquals(['a.png']);
  });

  test('a deleted chat takes its files along, shown or not', () {
    start(_serverModel);
    final forgotten = <String>[];
    box().onForgotten = (files) =>
        forgotten.addAll(files.map((file) => file.fileName));
    open('a');
    attach('a.png');
    open('b');
    attach('b.png');

    container.read(draftBoxesProvider).forgetSelection('a');
    container.read(draftBoxesProvider).forget(conversationScopedId(_chat('b')));
    check(forgotten).deepEquals(['a.png', 'b.png']);
    check(shown()).isEmpty();
    open('a');
    check(shown()).isEmpty();
  });

  test('a temporary new chat\'s files stay out of an ordinary one', () {
    start(_serverModel);
    container.read(temporaryChatEnabledProvider.notifier).set(true);
    attach('quiet.png');
    open('a');

    newChat();
    check(container.read(temporaryChatEnabledProvider)).isFalse();
    check(shown()).isEmpty();

    open('a');
    container.read(activeConversationProvider.notifier).clear();
    container.read(temporaryChatEnabledProvider.notifier).set(true);
    check(shown()).deepEquals(['quiet.png']);
  });

  // The words are back as the switch is turned; the files were not.
  test('the files of a temporary new chat are back once the switch is on '
      'again, beside those there', () {
    start(_serverModel);
    final temporary = container.read(temporaryChatEnabledProvider.notifier);
    temporary.set(true);
    attach('quiet.png');
    open('a');
    newChat();
    check(shown()).isEmpty();
    attach('open.png');

    temporary.set(true);
    check(shown()).deepEquals(['quiet.png', 'open.png']);
    temporary.set(false);
    check(shown()).deepEquals(['quiet.png', 'open.png']);
  });

  // New Chat pressed again turns the switch back, which nobody asked for these.
  test('nothing goes from a temporary new chat to one that is stored unless '
      'the person turns the switch', () {
    start(_serverModel);
    final temporary = container.read(temporaryChatEnabledProvider.notifier);
    temporary.set(true);
    attach('quiet.png');
    note('quiet');

    newChat();
    check(container.read(temporaryChatEnabledProvider)).isFalse();
    check(shown()).isEmpty();
    check(notes()).isEmpty();

    temporary.set(true);
    check(shown()).deepEquals(['quiet.png']);
    check(notes()).deepEquals(['quiet']);
    temporary.set(false);
    check(shown()).deepEquals(['quiet.png']);
    check(notes()).deepEquals(['quiet']);
  });

  // The words have a draft of their own for a new chat with a Hermes model.
  test('files leave with the words when a Hermes model is picked, and come '
      'back with the other', () {
    start(_serverModel);
    attach('chart.png');
    pick(hermesSyntheticModel());
    check(shown()).isEmpty();
    attach('agent.png');
    pick(_serverModel);
    check(shown()).deepEquals(['chart.png']);
    pick(hermesSyntheticModel());
    check(shown()).deepEquals(['agent.png']);
  });

  // The default model is chosen after the chat begins. A share put in
  // meanwhile is the chat's, unless words typed there stay behind.
  for (final typed in [false, true]) {
    test('a default of Hermes that comes late ${typed ? 'leaves' : 'takes'} a '
        'share ${typed ? 'with the words typed' : 'along'}', () async {
      start(_serverModel, defaultModel: hermesSyntheticModel());
      attach('old.png');
      open('a');
      newChat();
      check(shown()).deepEquals(['old.png']);
      // Its upload goes on meanwhile.
      final old = container.read(attachedFilesProvider).single;
      box().updateFileState(old.file.path, _file('old.png'), of: old);
      attach('receipt.png');
      boxes.typed = typed;
      await container.read(defaultModelProvider.future);
      await Future<void>.value();

      check(isHermesModel(container.read(selectedModelProvider)!)).isTrue();
      check(shown()).deepEquals([if (!typed) 'receipt.png']);
    });
  }

  test('a folder\'s new chat has files of its own', () {
    start(_serverModel);
    attach('new.png');
    container.read(pendingFolderIdProvider.notifier).set('folder');
    check(shown()).isEmpty();
    attach('folder.png');
    newChat();
    check(shown()).deepEquals(['new.png']);
  });

  test('the temporary switch follows the model again once the box is emptied, '
      'and not as files are put aside', () {
    start(_serverModel);
    final files = container.read(draftBoxesProvider);
    var emptied = 0;
    files.whenEmpty(() => emptied++);
    attach('a.png');
    note('a');
    check(files.heldInNewChat).isTrue();
    open('a');
    check(shown()).isEmpty();
    check(files.heldInNewChat).isFalse();
    check(emptied).equals(0);
    newChat();
    check(shown()).deepEquals(['a.png']);
    check(notes()).deepEquals(['a']);
    box().removeFile('/synthetic/tray/a.png');
    check(emptied).equals(0);
    beside().remove('a');
    check(emptied).equals(1);
  });

  // Web pages, notes and knowledge were cleared as another chat was opened.
  test('notes stay with their chat as files do, and go with it', () {
    start(_serverModel);
    note('new');
    open('a');
    check(notes()).isEmpty();
    note('a');
    open('b');
    note('b');
    newChat();
    check(notes()).deepEquals(['new']);
    open('a');
    check(notes()).deepEquals(['a']);

    container.read(draftBoxesProvider).forgetSelection('b');
    open('b');
    check(notes()).isEmpty();
    beside().clearEverywhere();
    open('a');
    check(notes()).isEmpty();
  });

  test('what a message took leaves its own chat, whichever is open', () {
    start(_serverModel);
    open('a');
    note('sent');
    final sent = container.read(contextAttachmentsProvider);
    note('next');
    open('b');
    note('b');
    beside().removeTaken(sent);
    check(notes()).deepEquals(['b']);
    open('a');
    check(notes()).deepEquals(['next']);
  });

  // Hermes takes none: along with it, they would only keep Send from going.
  test('a default of Hermes that comes late leaves notes in the draft', () async {
    start(_serverModel, defaultModel: hermesSyntheticModel());
    newChat();
    note('packing');
    attach('receipt.png');
    await container.read(defaultModelProvider.future);
    await Future<void>.value();
    check(shown()).deepEquals(['receipt.png']);
    check(notes()).isEmpty();
    pick(_serverModel);
    check(notes()).deepEquals(['packing']);
  });
}
