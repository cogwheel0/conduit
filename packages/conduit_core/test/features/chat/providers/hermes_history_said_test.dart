import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_connection_switch_prompt.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The connection in use. The chats are on the other one.
const _harbour = HermesConnectionProfile(
  id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  name: 'Harbour',
  baseUrl: 'https://harbour.example',
  documentTrustPrincipalId: 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
);
const _orchard = HermesConnectionProfile(
  id: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  name: 'Orchard',
  baseUrl: 'https://orchard.example',
  documentTrustPrincipalId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
);

final class _TwoConnections extends HermesConfigController {
  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: _harbour.baseUrl,
    apiKey: 'key',
    connectionId: _harbour.id,
  );

  @override
  String documentTrustPrincipalId() => _harbour.documentTrustPrincipalId;

  @override
  List<HermesConnectionProfile> get connections => [_harbour, _orchard];
}

/// Harbour's gateway, which may answer otherwise after a reconnect.
final class _Gateway extends HermesApiService
    implements HermesSessionHistoryService {
  _Gateway()
    : super(
        config: HermesConfig(
          enabled: true,
          baseUrl: _harbour.baseUrl,
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  var takes = false;

  /// Holds back what it says of itself next.
  Completer<void>? answering;

  /// The words each new session was given.
  final created = <List<String?>>[];

  @override
  Future<bool> takesSessionHistory() async {
    final held = answering;
    answering = null;
    await held?.future;
    return takes;
  }

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    List<Map<String, String>> history = const [],
  }) async {
    created.add([for (final message in history) message['content']]);
    return 'new-${created.length}';
  }

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async => HermesResponseStream(
    events: Stream<HermesRunEvent>.fromIterable(const [
      HermesTokenDelta('At one.'),
      HermesRunDone(),
    ]),
    sessionId: sessionId,
  );
}

final class _HermesModel extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

ChatMessage _answer(String id, String content, {bool streaming = false}) =>
    ChatMessage(
      id: id,
      role: 'assistant',
      content: content,
      timestamp: DateTime.utc(2026, 7, 14),
      isStreaming: streaming,
      metadata: const <String, dynamic>{'transport': kHermesTransport},
    );

ChatMessage _question(String id, String content) => ChatMessage(
  id: id,
  role: 'user',
  content: content,
  timestamp: DateTime.utc(2026, 7, 14),
);

/// A question that was put to the user, and what it said.
final class _Asked {
  _Asked({required this.goesAlong});

  final bool goesAlong;
  final answer = Completer<bool>();
}

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
  });
  tearDown(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  late _Gateway gateway;
  late ProviderContainer root;
  late List<_Asked> asked;
  late Completer<_Asked> asks;

  setUp(() {
    gateway = _Gateway();
    asked = [];
    asks = Completer();
    root = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWithBuild(
          (_, _) => OpenWebUiDatabaseAccessPhase.open,
        ),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        coreStringsLocaleProvider.overrideWithValue('en'),
        hermesConfigProvider.overrideWith(_TwoConnections.new),
        hermesApiServiceProvider.overrideWithValue(gateway),
        selectedModelProvider.overrideWith(_HermesModel.new),
        hermesConnectionSwitchPromptProvider.overrideWithValue((
          name, {
          required removed,
          required withoutHistory,
          required chatId,
        }) {
          final question = _Asked(goesAlong: !withoutHistory);
          asked.add(question);
          asks.complete(question);
          asks = Completer();
          return question.answer.future;
        }),
      ],
    );
  });
  tearDown(() => root.dispose());

  /// Shows [name], a chat of Orchard's, with [messages].
  void open(ChatSessionScope scope, String name, List<ChatMessage> messages) {
    scope.container
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_$name',
              title: name,
              createdAt: DateTime.utc(2026, 7, 14),
              updatedAt: DateTime.utc(2026, 7, 14),
              messages: messages,
              metadata: {
                'hermesSessionId': name,
                kHermesConnectionIdentityMetadataKey:
                    HermesConfigController.connectionIdentityFor(_orchard),
              },
            ),
          ),
        );
    scope.container.read(chatMessagesProvider.notifier).setMessages(messages);
    scope.container
        .read(selectedModelProvider.notifier)
        .set(hermesSyntheticModel());
  }

  for (final (where, sameWindow, sameChat) in [
    ('of another chat in another window', false, false),
    ('of another chat in its window', true, false),
    ('of its own chat in its window', true, true),
  ]) {
    for (final goesAlong in [false, true]) {
      test('a send told that the messages ${goesAlong ? '' : 'do not '}go '
          'along is held to that, whatever a later one $where is '
          'told', () async {
        final first = ChatSessionScope.open(root);
        final second = sameWindow ? first : ChatSessionScope.open(root);
        final other = sameChat ? 'tides' : 'lamps';

        // Asked in the chat [name], and answered: it goes on where it is.
        Future<HermesHistoryQuestion> isAsked(
          ChatSessionScope scope,
          String name,
        ) async {
          open(scope, name, [_answer('$name-1', 'Said in $name')]);
          final question = HermesHistoryQuestion();
          final asking = asks.future;
          final done = offerHermesConnectionSwitchForMixedChatForTest(
            scope.container,
            question: question,
          );
          (await asking).answer.complete(false);
          await done;
          return question;
        }

        Future<void> sends(
          ChatSessionScope scope,
          String name,
          HermesHistoryQuestion question,
        ) async {
          final next = _answer('$name-2', '', streaming: true);
          open(scope, name, [next]);
          await dispatchHermesRunFromChatForTest(
            scope.container,
            assistantMessageId: next.id,
            assistantSeed: next,
            input: 'And then?',
            existingMessages: [_answer('$name-1', 'Said in $name')],
            question: question,
          );
        }

        gateway.takes = goesAlong;
        final toldFirst = await isAsked(first, 'tides');
        // Harbour connected again, and it is another build now.
        gateway.takes = !goesAlong;
        final toldSecond = await isAsked(second, other);
        check([
          for (final question in asked) question.goesAlong,
        ]).deepEquals([goesAlong, !goesAlong]);

        await sends(first, 'tides', toldFirst);
        check(gateway.created).isEmpty();
        check(
          first.container.read(chatMessagesProvider).last.error,
        ).isNotNull();

        await sends(second, other, toldSecond);
        check(gateway.created).deepEquals([
          if (goesAlong) <String?>[] else ['Said in $other'],
        ]);
      });
    }
  }

  test('a send whose question is not finished does not go', () async {
    final scope = ChatSessionScope.open(root);
    open(scope, 'tides', [_answer('tides-1', 'Said in tides')]);
    final answering = gateway.answering = Completer();
    final question = HermesHistoryQuestion();
    final asking = asks.future;
    final done = offerHermesConnectionSwitchForMixedChatForTest(
      scope.container,
      question: question,
    );
    await dispatchHermesRunFromChatForTest(
      scope.container,
      assistantMessageId: 'tides-1',
      input: 'And then?',
      existingMessages: [_answer('tides-0', 'Said before')],
      question: question,
    );
    check(gateway.created).isEmpty();
    answering.complete();
    (await asking).answer.complete(false);
    await done;
  });

  Map<String, dynamic> file(String name) => {
    'type': 'file',
    'source': 'hermes_desktop_file',
    'name': name,
  };
  final words = CoreStrings.of('en');
  for (final (what, content, files, ids, told) in [
    (
      'a picture alone',
      '',
      [
        {
          'type': 'image',
          'url': 'data:image/png;base64,AQID',
          'name': 'pier.png',
        },
      ],
      const <String>[],
      words.attachmentLeftOut('pier.png'),
    ),
    // As a message to Hermes has them: the file by its name, its upload by an id.
    (
      'words and a file',
      'Summarize this.',
      [file('tides.csv')],
      ['upload-1'],
      words.attachmentLeftOut('tides.csv'),
    ),
    (
      'two files that have only names',
      '',
      [file('tides.csv'), file('moon.csv')],
      const <String>[],
      words.attachmentsLeftOut(2),
    ),
    (
      'more files than are looked at',
      '',
      [for (var i = 0; i < 600; i++) file('$i.csv')],
      ['upload-1'],
      words.attachmentsLeftOut(512),
    ),
    // As Open WebUI's are read: `parseConversation` gives these.
    (
      'a picture that Open WebUI has',
      'Which pier?',
      [
        {
          'type': 'image',
          'url': 'https://webui.example/api/v1/files/img-1/content',
          'name': 'pier.png',
        },
      ],
      ['img-1'],
      words.attachmentLeftOut('pier.png'),
    ),
    (
      'a file and one that only has an id',
      'Compare them.',
      [
        {
          'type': 'file',
          'id': 'doc-1',
          'url': '/api/v1/files/doc-1',
          'name': 'tides.csv',
        },
      ],
      ['doc-1', 'doc-2'],
      words.attachmentsLeftOut(2),
    ),
  ]) {
    test('a chat with a question of $what goes on, and the answer says what '
        'didn\'t', () async {
      final scope = ChatSessionScope.open(root);
      open(scope, 'tides', [
        _question('shown', content).copyWith(files: files, attachmentIds: ids),
        _answer('seen', 'A pier.'),
      ]);
      gateway.takes = true;
      final asking = asks.future;
      final sending = durableSend(scope.container, 'And at noon?', null);
      (await asking).answer.complete(false);
      await sending;

      check(gateway.created).deepEquals([
        [
          [
            if (content.isNotEmpty) content,
            kDirectOmittedAttachmentsReplayText,
          ].join('\n\n'),
          'A pier.',
        ],
      ]);
      check([
        for (final status
            in scope.container.read(chatMessagesProvider).last.statusHistory)
          if (status.action == kAttachmentsLeftOutAction) status.description,
      ]).deepEquals([told]);
    });
  }

  test('a file told of at an earlier answer hides no other', () {
    ChatStatusUpdate? told(String name, List<ChatMessage> messages) =>
        attachmentsLeftOutStatus(
          [directAttachmentOf(file(name))!],
          messages: messages,
          words: words,
        );
    final before = [
      _answer('a', 'Six.').copyWith(statusHistory: [told('tides.csv', [])!]),
    ];
    check(told('tides.csv', before)).isNull();
    check(told('moon.csv', before)).isNotNull();
  });

  // Each way a message or a new answer reaches its gateway takes its own
  // question along. One that would replace something in the chat leaves it as
  // it was when it doesn't go.
  for (final (name, act, replaces, later)
      in <(String, Future<void> Function(ProviderContainer), bool, bool)>[
        ('a message', (c) => durableSend(c, 'And then?', null), false, false),
        (
          'a message whose caller asked first',
          (c) async {
            final owner = captureChatSendOwner(c);
            await prepareChatTurnBackend(
              c,
              temporary: owner.temporary,
              question: owner.question,
            );
            await durableSend(
              c,
              'And then?',
              null,
              askedBy: owner,
              backendPrepared: true,
            );
          },
          false,
          false,
        ),
        (
          'an edited message',
          (c) => resendEditedUserMessage(
            c,
            messageId: 'asked',
            newText: 'And at noon?',
          ),
          true,
          true,
        ),
        (
          'the last answer again',
          (c) => c.read(regenerateLastMessageProvider)(),
          true,
          false,
        ),
        (
          'an earlier answer again',
          (c) => regenerateHistoricalMessageById(c, 'told'),
          true,
          true,
        ),
      ]) {
    for (final changes in [false, true]) {
      test('$name ${changes ? 'does not go once' : 'goes while'} what it was '
          'told ${changes ? 'no longer holds' : 'holds'}', () async {
        final scope = ChatSessionScope.open(root);
        open(scope, 'tides', [
          _question('earlier', 'When is low tide?'),
          _answer('earlier-told', 'At six.'),
          _question('asked', 'And high tide?'),
          _answer('told', 'At twelve.'),
          if (later) ...[
            _question('later', 'And tomorrow?'),
            _answer('later-told', 'At one.'),
          ],
        ]);
        List<ChatMessage> shown() =>
            scope.container.read(chatMessagesProvider);
        final before = [for (final message in shown()) message.toJson()];
        Future<Object?> acts({required bool takes}) async {
          final asking = asks.future;
          final acting = act(
            scope.container,
          ).then<Object?>((_) => null, onError: (Object error) => error);
          final question = await asking;
          gateway.takes = takes;
          question.answer.complete(false);
          return acting;
        }

        final outcome = await acts(takes: changes);
        check(asked.single.goesAlong).isFalse();
        check(gateway.created).deepEquals([if (!changes) <String?>[]]);
        if (!changes || !replaces) return;

        check(outcome).isA<ChatSendNotSent>();
        check([for (final message in shown()) message.toJson()])
            .deepEquals(before);
        // The same can be tried again, and is asked about again.
        check(await acts(takes: true)).isNull();
        check(asked.last.goesAlong).isTrue();
        check(gateway.created).length.equals(1);
      });
    }
  }
}
