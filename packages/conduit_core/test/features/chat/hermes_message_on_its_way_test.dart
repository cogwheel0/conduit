/// A message sent to a Hermes agent, which has not answered before the app ended:
/// where its words are after the next start. No chat of Hermes is stored here.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sent_words.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart'
    show answerGoesAgain;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/composer/left_in_box.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopHttpException;
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart' show keptFile;
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _harbour = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example',
  apiKey: 'key',
  sessionKey: 'memory',
  connectionId: 'harbour',
);

const _connections = [
  HermesConnectionProfile(
    id: 'harbour',
    name: 'Harbour',
    documentTrustPrincipalId: 'principal',
    baseUrl: 'https://hermes.example',
  ),
];

/// What the connection says it is.
var _mode = HermesBackendMode.responsesApi;

final class _Config extends HermesConfigController {
  @override
  HermesConfig build() => _harbour.copyWith(mode: _mode);

  @override
  List<HermesConnectionProfile> get connections => _connections;

  @override
  String documentTrustPrincipalId() => 'principal';

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

/// Takes a message, and answers once it is let.
abstract base class _Hermes extends HermesApiService {
  _Hermes() : super(config: _harbour, dio: Dio());

  /// Done once it was sent the next message.
  var asked = Completer<void>();
  final said = <String>[];

  /// Completes as Hermes answers that it has it, or fails as it refuses it.
  var answer = Completer<void>();

  Future<void> take(
    String input,
    String? sessionId, {
    int? cutBefore,
  }) async {
    said.add(input);
    arrives = () {
      final rows = stored[sessionId ?? stored.keys.last]!
        ..removeWhere((row) => cutBefore != null && row['id'] as int >= cutBefore);
      for (final (role, content) in [('user', input), ('assistant', 'At six.')]) {
        rows.add({'id': ++_rows, 'role': role, 'content': content});
      }
    };
    asked.complete();
    await answer.future;
    arrives();
  }

  /// It has what it was sent last, whether or not its answer comes.
  late void Function() arrives;
  var _rows = 0;

  /// What it stores of each session.
  final stored = <String, List<Map<String, dynamic>>>{};
  var _sessions = 0;

  bool refusesSessions = false;

  String newSession() {
    if (refusesSessions) throw StateError('No session.');
    final id = 'session-${++_sessions}';
    stored[id] = [];
    return id;
  }

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async => switch (stored[id]) {
    _ when away => throw const HermesDesktopHttpException(502),
    final rows? => [...rows],
    null => throw const HermesDesktopHttpException(404),
  };

  /// Nothing can be read there now.
  bool away = false;

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => newSession();
}

/// Over the API server.
final class _ApiServer extends _Hermes {
  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    await take(input, sessionId);
    return 'run-${said.length}';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => Stream.fromIterable(const [
    HermesTokenDelta('Low at six.'),
    HermesRunDone(),
  ]);

  /// A question with pictures, which makes a session of its own.
  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    final session = newSession();
    await take('', session);
    return HermesResponseStream(
      sessionId: session,
      events: Stream.fromIterable(const [
        HermesTokenDelta('Low at six.'),
        HermesRunDone(),
      ]),
    );
  }
}

/// Over the Desktop Gateway.
final class _Gateway extends _Hermes implements HermesDesktopTurnService {
  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(String id) =>
      getSessionMessages(id);

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async => newSession();

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async {
    await take(
      (input as HermesTextChatInput).text,
      sessionId,
      cutBefore: truncateBeforeRowId,
    );
    return HermesResponseStream(
      sessionId: sessionId ?? 'session-1',
      promptAccepted: () => true,
      events: Stream.fromIterable(const [
        HermesTokenDelta('Low at six.'),
        HermesRunDone(),
      ]),
    );
  }
}

final class _Selected extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

final class _OpenAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _Storage extends NoNativeShareStaging {
  _Storage(this.kept);

  final Directory kept;

  @override
  Future<Directory?> keptRoot() async => kept;
}

final class _Off extends WebSearchEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoImages extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoCode extends CodeInterpreterEnabledNotifier {
  @override
  bool build() => false;
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  for (final (kind, make) in <(String, _Hermes Function())>[
    ('the API server', _ApiServer.new),
    ('the Desktop Gateway', _Gateway.new),
  ]) {
    group('over $kind', () {
      late AppDatabase onDevice;
      late AppDatabase account;
      late _Hermes hermes;
      late ProviderContainer app;

      /// The files that a draft or a message names.
      Future<List<String>> named() async => [
        for (final item in await onDevice.composerItemsDao.everyPayload())
          ...StoredComposerItem.fileNames(item),
      ];

      void start() {
        app = ProviderContainer(
          overrides: [
            openWebUiDatabaseAccessProvider.overrideWith(_OpenAccess.new),
            appDatabaseProvider.overrideWithValue(account),
            directLocalDatabaseProvider.overrideWithValue(onDevice),
            apiServiceProvider.overrideWithValue(null),
            socketServiceProvider.overrideWithValue(null),
            hermesConfigProvider.overrideWith(_Config.new),
            hermesActiveConnectionIdProvider.overrideWithValue('harbour'),
            hermesConnectionsProvider.overrideWithValue(_connections),
            hermesApiServiceProvider.overrideWithValue(hermes),
            selectedModelProvider.overrideWith(_Selected.new),
            reviewerModeProvider.overrideWithValue(false),
            webSearchEnabledProvider.overrideWith(_Off.new),
            imageGenerationEnabledProvider.overrideWith(_NoImages.new),
            codeInterpreterEnabledProvider.overrideWith(_NoCode.new),
            storedFileNamesProvider.overrideWithValue(
              () async => {...await named()},
            ),
          ],
        )
          ..read(hermesConfigProvider)
          ..listen(chatMessagesProvider, (_, _) {});
      }

      ComposerDraftContext box() => app.read(composerDraftContextProvider);

      Future<String> draft() async =>
          await box().store!.read(box().scope, box().chatId) ?? '';

      setUp(() {
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        onDevice = AppDatabase(NativeDatabase.memory());
        account = AppDatabase(NativeDatabase.memory());
        hermes = make();
        start();
      });

      tearDown(() async {
        app.dispose();
        await onDevice.close();
        await account.close();
        PreferencesStore.debugReset();
      });

      test('the words are in the message box again', () async {
        durableSend(app, 'When is the tide low?', null).ignore();
        await hermes.asked.future;

        app.dispose();
        start();

        check(await draft()).contains('When is the tide low?');
        check(hermes.said).length.equals(1);
      });

      test('so are those of a message whose send had not begun', () async {
        pressMessage(app, 'When is the tide low?');
        await box().store!.save(box().scope, box().chatId, '');
        app.dispose();
        start();
        check(await draft()).contains('When is the tide low?');
      });

      for (final whole in [true, false]) {
        test('a message that failed before its run '
            '${whole ? 'stands in its chat alone' : 'is the message box\'s again '
                      'where only that has its file'}', () async {
          final folder = await Directory.systemTemp.createTemp('tides');
          addTearDown(() => folder.delete(recursive: true));
          final file = await File('${folder.path}/tides.txt').writeAsString('Low.');
          final state = FileUploadState(
            file: file,
            fileName: 'tides.txt',
            fileSize: 4,
            progress: 1,
            status: FileUploadStatus.completed,
            fileId: '${kHermesLocalDocumentIdPrefix}tides',
          );
          if (hermes is _Gateway) {
            app.dispose();
            _mode = HermesBackendMode.desktopGateway;
            addTearDown(() => _mode = HermesBackendMode.responsesApi);
            start();
          }
          hermes
            ..refusesSessions = true
            ..answer.future.ignore()
            ..answer.completeError(StateError('Signed out.'));
          ChatSendPlaceholderHandle? handle;
          await pressMessage(app, 'What does it say?')
              .during(
                () => durableSend(
                  app,
                  'What does it say?',
                  whole ? null : [state.fileId!],
                  attachmentStates: [if (!whole) state],
                  onAssistantPlaceholderCreated: (placed) => handle = placed,
                ),
              )
              .then((_) {}, onError: (Object _) {});
          check(app.read(chatMessagesProvider).last.error).isNotNull();

          // Over the API server a text goes along with its message.
          final back = !whole && hermes is _Gateway;
          check(handle!.backInBox).equals(back);
          check(handle!.isInChat).equals(!back);
          check(answerGoesAgain(app.read(chatMessagesProvider), 1)).equals(!back);
          await box().store!.flush();
          app.dispose();
          start();
          // Nothing had stored it in its box again when the app ended.
          check('What does it say?'.allMatches(await draft())).length.equals(1);
        });
      }

      test('but not once Hermes had them', () async {
        final from = box();
        final send = durableSend(app, 'When is the tide low?', null);
        await hermes.asked.future;
        hermes.answer.complete();
        await send;

        await from.store!.flush();
        app.dispose();
        start();

        check(await draft()).isEmpty();
      });

      // The message box lets go of a message as its run starts. One that never got
      // that far is in the box still, and in its chat.
      for (final edited in [false, true]) {
        test('what the message box kept of one that failed is out of it once that '
            'was answered, ${edited ? 'but not what was written since' : 'not '
                      'before'}', () async {
          const words = '{"v":1,"text":"When is the tide low?"}';
          final from = box();
          await from.store!.save(from.scope, from.chatId, words);
          var takes = 0;
          Future<void> ask(Future<void> Function() send, {bool fails = true}) async {
            hermes
              ..asked = Completer<void>()
              ..answer = Completer<void>();
            final sending = send().catchError((Object _) {});
            await hermes.asked.future;
            fails
                ? hermes.answer.completeError(StateError('Signed out.'))
                : hermes.answer.complete();
            await sending;
          }

          await ask(() => durableSend(app, 'When is the tide low?', null));
          final sent = app
              .read(chatMessagesProvider)
              .firstWhere((message) => message.role == 'user');
          app.read(leftInBoxProvider).left(sent.id, () {
            takes++;
            from.store!
                .clearIfUnchanged(from.scope, from.chatId, words)
                .ignore();
          });
          Future<void> again() => regenerateHistoricalMessageById(
            app,
            app.read(chatMessagesProvider).last.id,
          );
          await ask(again);
          check(takes, because: 'it failed again').equals(0);
          hermes
            ..asked = Completer<void>()
            ..answer = Completer<void>();
          final failed = app.read(chatMessagesProvider).last;
          check(failed.error).isNotNull();
          final stopped = again().catchError((Object _) {});
          await hermes.asked.future;
          check(app.read(chatMessagesProvider).last.error).isNull();
          await app.read(stopGenerationSettledProvider)();
          hermes.answer.completeError(StateError('Stopped.'));
          await stopped;
          final left = app.read(chatMessagesProvider).last;
          check(left.isStreaming).isFalse();
          // Only a gateway says that it never got it: what was there is back then.
          kind == 'the Desktop Gateway'
              ? check(left).equals(failed)
              : check(left.error).isNull();
          check(takes, because: 'stopped before its first word').equals(0);
          if (edited) {
            await from.store!.save(from.scope, from.chatId, 'And high?');
          }
          await ask(again, fails: false);
          check(takes).equals(1);
          await from.store!.flush();
          check(await from.store!.read(from.scope, from.chatId) ?? '')
              .equals(edited ? 'And high?' : '');
        });
      }

      /// The next run, with the chat of [from] read from Hermes: its draft there.
      Future<String?> draftAfterRestart(ComposerDraftContext from) async {
        app.dispose();
        start();
        final store = ComposerDraftStore(onDevice);
        await settleHermesEdits(
          app,
          hermes,
          hermesSessionConnectionIdentity(hermes, 'principal').connectionIdentity,
          'session-1',
        );
        return store.read(from.scope, from.chatId);
      }

      Future<ComposerDraftContext> asked() async {
        hermes.answer.complete();
        await durableSend(app, 'When is the tide low?', null);
        await box().store!.flush();
        return box();
      }

      Future<void> edit(
        String text, {
        bool Function()? isCancelled,
        void Function(String question, String answer)? onShown,
      }) {
        hermes
          ..asked = Completer<void>()
          ..answer = Completer<void>();
        return resendEditedUserMessage(
          app,
          messageId: app.read(chatMessagesProvider).first.id,
          newText: text,
          isCancelled: isCancelled,
          onShown: onShown,
        ).then<void>((_) {}, onError: (Object _) {});
      }

      test('an edit says so once it and its answer are shown', () async {
        await asked();
        final shown = <String>[];
        edit(
          'And when is it high?',
          onShown: (question, answer) {
            shown.addAll([question, answer]);
            check([for (final it in app.read(chatMessagesProvider)) it.id])
                .deepEquals(shown);
          },
        ).ignore();
        await hermes.asked.future;
        check(shown).length.equals(2);
      });

      test('an edit that Hermes has not got is behind what is in the message box',
          () async {
        final from = await asked();
        await from.store!.save(
          from.scope,
          from.chatId,
          '{"v":1,"text":"Pack the kite."}',
        );
        edit('And when is it high?').ignore();
        await hermes.asked.future;
        await from.store!.flush();

        final draft = check(await draftAfterRestart(from)).isNotNull();
        draft.contains(r'Pack the kite.\n\nAnd when is it high?');
      });

      Future<void> storesIn(Directory folder) async {
        final host = ShareStagingPort.hostDefault;
        ShareStagingPort.hostDefault = _Storage(folder);
        addTearDown(() async {
          ShareStagingPort.hostDefault = host;
          await folder.delete(recursive: true);
        });
      }

      // More than is read at a time.
      final tide = List.generate(400000, (i) => i % 251);
      final picture = {
        'type': 'image',
        'name': 'tide.png',
        'url': 'data:image/png;base64,${base64.encode(tide)}',
      };

      test('an edit that Hermes has not got has its question\'s pictures in the '
          'message box, and nothing else of it', () async {
        await storesIn(await Directory.systemTemp.createTemp('conduit_support_'));
        final from = await asked();
        final question = app.read(chatMessagesProvider).first.copyWith(
          files: [
            picture,
            {'type': 'image', 'url': 'data:image/jpeg;base64,AQID'},
            {'type': 'image', 'url': 'https://hermes.example/moon.png'},
            {'type': 'image', 'url': 'data:image/png,broken'},
            {'type': 'file', 'source': 'hermes_local', 'name': 'log.pdf'},
          ],
        );
        final kept = keepEditedMessage(app, 'And high?', question: question)!
          ..goesOut(question.id, const EditPlace.inside(row: 999, seen: 1000));
        await kept.told;

        check(await draftAfterRestart(from)).isNotNull().contains('And high?');
        final files = [
          for (final item in await ComposerDraftStore(
            onDevice,
          ).readItems(from.scope, from.chatId))
            StoredComposerItem.decode(item)! as StoredComposerFile,
        ];
        check([
          for (final file in files) (file.name, file.size, file.isImage),
        ]).deepEquals([('tide.png', tide.length, true), ('image-2.jpg', 3, true)]);
        final List<int> stored = await (await keptFile(
          files.first.kept!,
        ))!.readAsBytes();
        check(stored).deepEquals(tide);
      });

      test('an edit goes out once the pictures of its question are kept, and '
          'nothing is once it is answered', () async {
        final folder = await Directory.systemTemp.createTemp('conduit_support_');
        await storesIn(folder);
        final from = await asked();
        List<String> files() => [
          for (final file in folder.listSync(recursive: true).whereType<File>())
            file.uri.pathSegments.last,
        ];
        app
            .read(chatMessagesProvider.notifier)
            .updateMessageById(
              app.read(chatMessagesProvider).first.id,
              (question) => question.copyWith(files: [picture]),
            );
        final editing = edit('And when is it high?');
        await hermes.asked.future;
        check(await named()).length.equals(1);
        check(files()).deepEquals(await named());
        final kept = app
            .read(sentMessagesProvider)
            .of(app.read(chatMessagesProvider).first.id)!;
        hermes.answer.complete();
        await editing;
        await from.store!.flush();
        check(await named()).isEmpty();
        await kept.safe();
        check(files()).isEmpty();
      });

      test('nor is it lost when its chat cannot be read yet', () async {
        final from = await asked();
        edit('And when is it high?').ignore();
        await hermes.asked.future;
        await from.store!.flush();
        app.dispose();
        start();

        final store = ComposerDraftStore(onDevice);
        check(await store.read(from.scope, from.chatId)).isNull();
        check(await store.hasUnsettledEdits(from.scope, from.chatId)).isTrue();
        hermes.away = true;
        check(await draftAfterRestart(from)).isNull();
        check(await store.hasUnsettledEdits(from.scope, from.chatId)).isTrue();

        // Its session, and the one made for the edit, are gone.
        hermes
          ..away = false
          ..stored.clear();
        check(await draftAfterRestart(from)).isNotNull().contains('high?');
      });

      test('one given up leaves the edit before it, which failed, there again',
          () async {
        final from = await asked();
        final editing = edit('And when is it high?');
        await hermes.asked.future;
        hermes.answer.completeError(StateError('Signed out.'));
        await editing;
        var times = 0;
        await edit('And at noon?', isCancelled: () => ++times > 1);
        check(hermes.said).length.equals(2);
        await from.store!.flush();

        check(await draftAfterRestart(from))
            .isNotNull()
            .contains('And when is it high?');
      });

      test('an edit heard to be taken late is that one, not the next', () async {
        final from = await asked();
        final first = edit('And when is it high?');
        await hermes.asked.future;
        final late = hermes.answer;
        first.ignore();
        app.read(stopGenerationSettledProvider)().ignore();
        await pumpEventQueue();
        final second = box();
        edit('And at noon?').ignore();
        await hermes.asked.future;
        late.complete();
        await pumpEventQueue();
        await from.store!.flush();
        app.dispose();
        start();

        final left = [
          for (final place in {from.chatId, second.chatId})
            ...(await onDevice.unsettledEdits(
              from.scope,
              place,
              going: const {},
            )).values.map((words) => words.text),
        ];
        check(left).contains('And at noon?');
      });

      const tides = HermesPreparedDocument(
        id: 'hdoc_1',
        name: 'tides.txt',
        mimeType: 'text/plain',
        size: 8,
        extractedText: 'Low: six',
        truncated: false,
      );
      for (final document in ['', '\n\n${tides.renderForPrompt()}']) {
        test('one that Hermes has${document.isEmpty ? '' : ', with a document'}, though '
            'nobody heard so, is in its chat alone', () async {
          final from = await asked();
          edit('And when is it high?').ignore();
          await hermes.asked.future;
          await from.store!.flush();
          hermes.arrives();
          final row = hermes.stored.values
              .expand((rows) => rows)
              .lastWhere((row) => row['role'] == 'user');
          row['content'] = '${row['content']}$document';

          check(await draftAfterRestart(from)).isNull();
          check(
            await ComposerDraftStore(
              onDevice,
            ).hasUnsettledEdits(from.scope, from.chatId),
          ).isFalse();
        });
      }

      // Refused, its editor has the words, but only until the app ends. The API
      // server may have it all the same: it stands in its chat then, with a Retry.
      for (final how in [
        'taken',
        'refused',
        'refused and given up',
        'sent again',
        'cancelled',
      ]) {
        test('an edit that was $how is ${how == 'refused' ? 'there again' : 'not '
                      'there'}', () async {
          final from = await asked();
          var times = 0;
          final editing = edit(
            'And when is it high?',
            // Asked once more before its answer shows.
            isCancelled: how == 'cancelled' ? () => ++times > 1 : null,
          );
          if (how != 'cancelled') await hermes.asked.future;
          if (how == 'taken') hermes.answer.complete();
          if (how.startsWith('refused') || how == 'sent again') {
            hermes.answer.completeError(StateError('Signed out.'));
          }
          await editing;
          final last = app.read(chatMessagesProvider).last;
          if (how == 'sent again' && last.error != null) {
            hermes
              ..asked = Completer<void>()
              ..answer = (Completer<void>()..complete());
            await regenerateHistoricalMessageById(app, last.id);
          } else if (how == 'sent again') {
            final again = edit('And when is it high?');
            await hermes.asked.future;
            hermes.answer.complete();
            await again;
          }
          if (how == 'refused and given up') {
            giveUpRefusedEdit(
              app,
              app
                  .read(chatMessagesProvider)
                  .lastWhere((message) => message.role == 'user')
                  .id,
            );
          }
          await from.store!.flush();
          check(
            await from.store!.read(from.scope, from.chatId),
            because: 'its chat shows it',
          ).isNull();

          check(hermes.said).length.equals(switch (how) {
            'cancelled' => 1,
            'sent again' => 3,
            _ => 2,
          });
          final draft = await draftAfterRestart(from);
          how == 'refused'
              ? check(draft).isNotNull().contains('And when is it high?')
              : check(draft).isNull();
        });
      }

      for (final first in ['taken', 'refused']) {
        test('of two edits in a row, the first $first, the second is there',
            () async {
          final from = await asked();
          final editing = edit('And when is it high?');
          await hermes.asked.future;
          first == 'taken'
              ? hermes.answer.complete()
              : hermes.answer.completeError(StateError('Signed out.'));
          await editing;
          final second = box();
          edit('And at noon?').ignore();
          await hermes.asked.future;
          await from.store!.flush();
          app.dispose();
          start();

          final left = <String>[
            for (final place in {from.chatId, second.chatId})
              for (final words
                  in (await onDevice.unsettledEdits(
                    from.scope,
                    place,
                    going: const {},
                  )).values)
                words.text,
          ];
          check(left).deepEquals(['And at noon?']);
        });
      }

      // A Desktop Gateway keeps those that wait itself.
      if (kind == 'the API server') {
        test('messages that wait are in the message box again, in their order',
            () async {
          durableSend(app, 'When is the tide low?', null).ignore();
          await hermes.asked.future;
          app.listen(activeChatDraftQueueProvider, (_, _) {});
          final queue = app.read(chatDraftQueueProvider.notifier)
            ..enqueue('And high?')
            ..enqueue('Where to stand?');
          final (:scope, :chatId, store: _, owner: _, temporary: _) = box();
          await queue.keptOf(app.read(activeChatDraftQueueProvider)!);

          app.dispose();
          start();

          check(await ComposerDraftStore(onDevice).read(scope, chatId))
              .isNotNull()
              .contains(r'And high?\n\nWhere to stand?');
          check(hermes.said).length.equals(1);
        });
      }

      test('nor once they were sent again', () async {
        final from = box();
        final send = durableSend(app, 'When is the tide low?', null);
        await hermes.asked.future;
        hermes.answer.completeError(
          DioException.connectionError(
            requestOptions: RequestOptions(path: '/v1/runs'),
            reason: 'refused',
          ),
        );
        await send.catchError((Object _) {});
        hermes
          ..asked = Completer<void>()
          ..answer = (Completer<void>()..complete());
        await regenerateHistoricalMessageById(
          app,
          app.read(chatMessagesProvider).last.id,
        );

        await from.store!.flush();
        app.dispose();
        start();

        check(hermes.said).length.equals(2);
        check(await draft()).isEmpty();
      });
    });
  }
}
