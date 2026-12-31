import 'dart:async';

import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/chat_branch_actions.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/chat/widgets/transcript_time_line.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/page_touches.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_reading_direction.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const <Conversation>[];
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'model-1', name: 'Model 1'),
  ];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const <Folder>[];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[];
}

class _SelectedModel extends SelectedModel {
  @override
  Model? build() => const Model(id: 'model-1', name: 'Model 1');
}

class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _Messages extends ChatMessagesNotifier {
  _Messages(this.initial, this.kept);

  final List<ChatMessage> initial;

  /// The messages of each transcript the page put in place of the last.
  final List<List<String>>? kept;

  @override
  List<ChatMessage> build() => initial;

  @override
  void setMessages(List<ChatMessage> messages) {
    kept?.add([for (final message in messages) message.id]);
    super.setMessages(messages);
  }
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

// Advanced stays off: the branch switcher does not depend on it.
class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

ApiService _api() => ApiService(
  serverConfig: const ServerConfig(
    id: 'page',
    name: 'page',
    url: 'https://page.example.test',
  ),
  workerManager: WorkerManager(),
);

final _at = DateTime.utc(2026, 7, 13);

ChatMessage _user(
  String id, {
  String? parent,
  List<ChatMessageVersion> versions = const [],
}) => ChatMessage(
  id: id,
  role: 'user',
  content: 'question $id',
  timestamp: _at,
  versions: versions,
  metadata: {'parentId': ?parent},
);

ChatMessage _assistant(String id, {required String parent}) => ChatMessage(
  id: id,
  role: 'assistant',
  content: 'answer $id',
  timestamp: _at,
  model: 'model-1',
  metadata: {'parentId': parent, 'responseDone': true},
);

void main() {
  Future<void> mountPage(
    WidgetTester tester, {
    required List<ChatMessage> messages,
    Map<String, List<String>> siblings = const {},
    bool signedIn = false,
    List<List<String>>? kept,
    ChatTextDirection direction = ChatTextDirection.auto,
  }) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });
    final chat = withChatStorageProvenance(
      Conversation(
        id: 'stored-chat',
        title: 'A chat',
        createdAt: _at,
        updatedAt: _at,
        messages: messages,
      ),
      ChatStorageKind.openWebUi,
    );
    final container = ProviderContainer(
      overrides: [
          chatReadingDirectionProvider.overrideWithValue(direction),
        appSettingsProvider.overrideWith(_Settings.new),
        apiServiceProvider.overrideWithValue(_api()),
        appDatabaseProvider.overrideWith((ref) => null),
        isAuthenticatedProvider2.overrideWithValue(signedIn),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWith(_SelectedModel.new),
        activeConversationProvider.overrideWith(() => _Active(chat)),
        chatMessagesProvider.overrideWith(() => _Messages(messages, kept)),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        isChatStreamingProvider.overrideWith((ref) => false),
        // The app runs one connectivity service everywhere; the fork action
        // only reads whether it is online.
        isOnlineProvider.overrideWithValue(true),
        conversationsProvider.overrideWith(_Conversations.new),
        modelsProvider.overrideWith(_Models.new),
        foldersProvider.overrideWith(_Folders.new),
        toolsListProvider.overrideWith(_Tools.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        // The stored graph is the controller's business and has its own tests;
        // here the page is only asked what it does with an answer.
        chatBranchSiblingsProvider.overrideWith((ref, key) async {
          final ids = siblings[key.messageId];
          return ids == null
              ? null
              : ChatBranchSiblings(messageId: key.messageId, ids: ids);
        }),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChatPage(),
        ),
      ),
    );
    // A page with a transcript keeps scheduling frames, so it never settles:
    // give the sibling reads and the first layout a bounded number of frames.
    for (var frame = 0; frame < 6; frame++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  final switcher = find.byKey(const ValueKey('chat-branch-switcher'));

  testWidgets('long chats expose their complete history to the lazy viewport', (
    tester,
  ) async {
    final messages = List.generate(
      500,
      (index) => index.isEven
          ? _user(
              'synthetic-$index',
              parent: index == 0 ? null : 'synthetic-${index - 1}',
            )
          : _assistant('synthetic-$index', parent: 'synthetic-${index - 1}'),
    );
    await mountPage(tester, messages: messages);
    final viewport = tester.widget<ChatTimelineViewport>(
      find.byType(ChatTimelineViewport),
    );
    expect(viewport.messageIds, messages.map((message) => message.id));
    expect(find.byType(AssistantMessageWidget).evaluate().length, lessThan(25));
  });

  final transcript = <ChatMessage>[
    // A first message has no parent, so its edits are never listed as
    // `versions`: the stored graph decides.
    _user('u1'),
    _assistant('a1', parent: 'u1'),
    // A later message with no edit has nothing to choose between.
    _user('u2', parent: 'a1'),
    _assistant('a2', parent: 'u2'),
  ];

  testWidgets('a line with the time stands above the first message and after '
      'a pause', (tester) async {
    await mountPage(
      tester,
      messages: [
        _user('u1'),
        _assistant('a1', parent: 'u1'),
        _user('u2', parent: 'a1')
            .copyWith(timestamp: _at.add(const Duration(minutes: 50))),
        _user('u3', parent: 'u2')
            .copyWith(timestamp: _at.add(const Duration(minutes: 111))),
      ],
    );
    expect(
      [
        for (final line in tester.widgetList<TranscriptTimeLine>(
          find.byType(TranscriptTimeLine),
        ))
          line.time,
      ],
      [_at, _at.add(const Duration(minutes: 111))],
    );
    expect(
      tester.getTopLeft(find.byType(TranscriptTimeLine).last).dy,
      inExclusiveRange(
        tester.getTopLeft(find.text('question u2')).dy,
        tester.getTopLeft(find.text('question u3')).dy,
      ),
    );
  });

  testWidgets('with Advanced off, a first message with stored edits offers '
      'its versions', (tester) async {
    await mountPage(
      tester,
      messages: transcript,
      siblings: {
        'u1': ['u1', 'u1-edit'],
      },
    );

    expect(find.text('question u1'), findsOneWidget);
    expect(switcher, findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    // It sits under that message, not under the one that was never edited.
    expect(
      find.descendant(of: switcher, matching: find.text('question u2')),
      findsNothing,
    );
  });

  testWidgets('a later edited message offers its versions too', (tester) async {
    await mountPage(
      tester,
      messages: [
        _user('u1'),
        _assistant('a1', parent: 'u1'),
        _user(
          'u2',
          parent: 'a1',
          versions: [
            ChatMessageVersion(
              id: 'u2-first',
              content: 'earlier wording',
              timestamp: _at,
            ),
          ],
        ),
        _assistant('a2', parent: 'u2'),
      ],
      siblings: {
        'u2': ['u2-first', 'u2'],
      },
    );

    expect(switcher, findsOneWidget);
    expect(find.text('2/2'), findsOneWidget);
  });

  testWidgets('messages and the message box read as the account\'s setting '
      'says', (tester) async {
    await mountPage(
      tester,
      messages: transcript,
      direction: ChatTextDirection.rightToLeft,
    );
    expect(
      tester.widget<Text>(find.text('question u1')).textDirection,
      TextDirection.rtl,
    );
    expect(
      Directionality.of(tester.element(find.byType(EditableText).last)),
      TextDirection.rtl,
    );
    // The page itself stays as it is.
    expect(
      Directionality.of(tester.element(find.byType(ChatTimelineViewport))),
      TextDirection.ltr,
    );
  });
  testWidgets('a message with nothing to choose between offers nothing', (
    tester,
  ) async {
    await mountPage(tester, messages: transcript);

    expect(find.text('question u1'), findsOneWidget);
    expect(switcher, findsNothing);
    // Only the first message is even asked (it may have unlisted edits); a
    // later, unedited one is not wrapped at all.
    expect(find.byType(ChatBranchSwitcher), findsOneWidget);
  });

  // The question of the server's own is what the last reply answers.
  for (final (failed, starts) in [('a3', 'a3'), ('a2', 'a1'), ('a1', 'a1')]) {
    testWidgets('Regenerate on $failed of an answer with a report in it starts '
        'at $starts', (tester) async {
      const document = ['direct-local:tides'];
      final kept = <List<String>>[];
      final messages = [
        // Refused either way: the page asks for nothing.
        _user('u1').copyWith(attachmentIds: document),
        _assistant('a1', parent: 'u1'),
        _assistant('a2', parent: 'a1'),
        _user('s1', parent: 'a2')
            .copyWith(serverWritten: 'subagent', attachmentIds: document),
        _assistant('a3', parent: 's1'),
      ];
      await mountPage(tester, signedIn: true, kept: kept, messages: messages);
      final row = tester
          .widgetList<AssistantMessageWidget>(
            find.byType(AssistantMessageWidget),
          )
          .firstWhere((row) => row.message.id == failed);
      kept.clear();
      row.onRegenerate!();
      for (var frame = 0; frame < 6; frame++) {
        await tester.pump(const Duration(milliseconds: 200));
      }

      final ids = [for (final message in messages) message.id];
      expect(kept, [
        if (starts != 'a3') ids.sublist(0, ids.indexOf(starts) + 1),
        // Put back after the refusal.
        ids,
      ]);
    });
  }

  // The page dropped the refusal, so Regenerate looked dead. Under another
  // page it is not said: that page is not about the chat.
  for (final under in [false, true]) {
  testWidgets('Regenerate ${under ? 'under another page is silent' : 'says why'} when a question has a document of this '
      'device', (tester) async {
    await mountPage(
      tester,
      signedIn: true,
      messages: [
        _user('u1').copyWith(attachmentIds: const ['direct-local:tides']),
        _assistant('a1', parent: 'u1'),
      ],
    );

    final regenerate = tester
        .widget<AssistantMessageWidget>(find.byType(AssistantMessageWidget))
        .onRegenerate!;
    if (under) {
      unawaited(
        Navigator.of(tester.element(find.byType(ChatPage))).push(
          MaterialPageRoute<void>(builder: (_) => const Scaffold()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }
    regenerate();
    for (var frame = 0; frame < 6; frame++) {
      await tester.pump(const Duration(milliseconds: 200));
    }

    expect(
      find.text(AppLocalizationsEn().fileRefusalNotRegenerated),
      under ? findsNothing : findsOneWidget,
    );
    expect(
      find.text('answer a1', skipOffstage: false),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 10));
  });
  }

  for (final opened in [true, false]) {
    testWidgets('the last answer ${opened ? 'keeps its top as a page opened in '
              'it grows, until the button to the newest message' : 'is '
              'followed to its end as it grows'}', (tester) async {
      final messages = [
        for (var turn = 0; turn < 8; turn++) ...[
          _user('u$turn', parent: turn == 0 ? null : 'a${turn - 1}'),
          _assistant('a$turn', parent: 'u$turn'),
        ],
      ];
      // Still being written.
      messages.last = messages.last.copyWith(
        isStreaming: true,
        metadata: const {'parentId': 'u7'},
      );
      await mountPage(tester, messages: messages);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatPage)),
      );
      final last = find.byWidgetPredicate(
        (widget) => widget is AssistantMessageWidget && widget.message.id == 'a7',
      );
      final timeline = tester
          .widget<ChatTimelineViewport>(find.byType(ChatTimelineViewport))
          .controller;
      Future<void> settle() async {
        for (var frame = 0; frame < 10; frame++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      timeline.jumpToLatest();
      await settle();
      final top = tester.getTopLeft(last).dy;

      if (opened) {
        const PageOpenedNotification().dispatch(tester.element(last));
        await settle();
        expect(tester.getTopLeft(last).dy, top);
      }
      container.read(chatMessagesProvider.notifier).setMessages([
        ...messages.take(messages.length - 1),
        messages.last.copyWith(content: 'A line of the page.\n\n' * 60),
      ]);
      await settle();
      if (!opened) {
        expect(timeline.liveDistanceFromLatest, lessThan(1));
        return;
      }
      expect(tester.getTopLeft(last).dy, moreOrLessEquals(top, epsilon: 1));
      expect(timeline.liveDistanceFromLatest, greaterThan(100));

      await tester.tap(find.byKey(const ValueKey('scroll_to_bottom')));
      await settle();
      expect(timeline.liveDistanceFromLatest, lessThan(1));
    });
  }

  testWidgets('a part of a page that a tapped link leads to comes under the top '
      'bar, and the chat stays there as the answer grows', (tester) async {
    final messages = [
      _user('u0'),
      _assistant('a0', parent: 'u0')
          .copyWith(content: 'A line of the page.\n\n' * 80),
    ];
    await mountPage(tester, messages: messages);
    final last = find.byWidgetPredicate(
      (widget) => widget is AssistantMessageWidget && widget.message.id == 'a0',
    );
    final viewport = find.byType(ChatTimelineViewport);
    final timeline = tester.widget<ChatTimelineViewport>(viewport);
    final bar = tester.getTopLeft(viewport).dy + timeline.topContentInset;
    double top() => tester.getTopLeft(last).dy;
    Future<void> settle() async {
      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    /// Asks for what stands [down] in the answer.
    Future<void> show(double down) async {
      PagePartNotification(top() + down).dispatch(tester.element(last));
      await settle();
    }

    timeline.controller.jumpToLatest();
    await settle();
    // Upwards, and downwards again.
    for (final down in [300.0, 900.0]) {
      await show(down);
      expect(top() + down, moreOrLessEquals(bar, epsilon: 1));
    }
    final before = top();
    ProviderScope.containerOf(tester.element(find.byType(ChatPage)))
        .read(chatMessagesProvider.notifier)
        .setMessages([
          messages.first,
          messages.last.copyWith(content: 'A line of the page.\n\n' * 100),
        ]);
    await settle();
    expect(top(), moreOrLessEquals(before, epsilon: 1));

    // The end of the page can't come up to the bar: as far as the chat goes.
    await show(tester.getSize(last).height);
    expect(timeline.controller.liveDistanceFromLatest, lessThan(1));
  });
}
