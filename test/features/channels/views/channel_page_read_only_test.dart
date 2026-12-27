import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/chat/widgets/mention_text_controller.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show takePickedFile;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../channel_connection.dart';

const _me = User(
  id: 'ash',
  username: 'ash',
  email: 'ash@example.test',
  name: 'Ash',
  role: 'user',
);

/// A direct message with Birch, archived or not.
Map<String, dynamic> _dm({required bool birchArchived}) => {
  'id': 'dm-1',
  'name': '',
  'type': 'dm',
  'user_id': 'ash',
  'is_manager': true,
  'write_access': !birchArchived,
  'users': [
    {'id': 'ash', 'name': 'Ash'},
    {
      'id': 'birch',
      'name': 'Birch',
      if (birchArchived) 'archived_at': 1700000000,
    },
  ],
};

class _Api extends ApiService {
  _Api(this.channel)
    : super(
        serverConfig: const ServerConfig(
          id: 'test-server',
          name: 'Test Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final Future<Map<String, dynamic>> channel;

  /// Answers a post; refused when null.
  Future<Map<String, dynamic>> Function()? onPost;
  final posted = <({String content, String? replyToId})>[];

  @override
  Future<String> uploadFile(
    String filePath,
    String fileName, {
    String? contentType,
    Map<String, dynamic>? metadata,
    CancelToken? cancelToken,
    ApiAuthSnapshot? authSnapshot,
  }) async => 'file-1';

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) => channel;

  @override
  Future<Map<String, dynamic>> postChannelMessage(
    String channelId, {
    required String content,
    String? tempId,
    String? replyToId,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    posted.add((content: content, replyToId: replyToId));
    return await (onPost?.call() ?? (throw StateError('refused')));
  }

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => [];

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => [
    {
      'id': 'm-1',
      'channel_id': 'dm-1',
      'user_id': 'birch',
      'content': 'See you at the tide pools',
      'user': {'id': 'birch', 'name': 'Birch'},
    },
  ];
}

/// The chat left open behind the channel, as the test sets it.
class _ChatBehind extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  @override
  void setMessages(List<ChatMessage> messages) => state = messages;
}

class _Listed extends ChannelsList {
  _Listed(this.channels);

  final List<Channel> channels;

  @override
  Future<List<Channel>> build() async => channels;
}

Future<_Api> _pump(
  WidgetTester tester, {
  required Future<Map<String, dynamic>> channel,
  List<Channel> listed = const [],
  Widget home = const ChannelPage(channelId: 'dm-1'),
  Object? files,
}) async {
  final api = _Api(channel);
  final container = ProviderContainer(
    overrides: [
      apiServiceProvider.overrideWithValue(api),
      currentUserProvider.overrideWith((ref) async => _me),
      currentUserProvider2.overrideWithValue(_me),
      ...channelConnection(),
      userPermissionsProvider.overrideWith(
        (ref) async => const <String, dynamic>{},
      ),
      channelsListProvider.overrideWith(() => _Listed(listed)),
      if (files != null) fileAttachmentServiceProvider.overrideWithValue(files),
      openChatAnswersProvider.overrideWithValue(const {}),
      chatMessagesProvider.overrideWith(_ChatBehind.new),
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
        home: home,
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 1));
  return api;
}

/// A camera that has just taken [photo].
class _Camera {
  _Camera(this.photo);

  final File photo;

  Future<LocalAttachment?> takePhoto() async =>
      LocalAttachment(file: photo, displayName: 'shore.png');
}

Finder get _notice =>
    find.byKey(const ValueKey<String>('channel-read-only-notice'));

List<String> _messageActions(WidgetTester tester) => tester
    .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
    .actions
    .map((action) => action.label)
    .toList();

void main() {
  testWidgets('the page says who is typing', (tester) async {
    await _pump(tester, channel: Future.value(_dm(birchArchived: false)));
    await tester.pump(const Duration(milliseconds: 1));
    final typing = ProviderScope.containerOf(
      tester.element(find.byType(ChannelPage)),
    ).read(channelTypingUsersProvider.notifier);
    final shared = jsonDecode(
      File(
        'packages/conduit_core/test/fixtures/channel_typing.json',
      ).readAsStringSync(),
    ) as Map<String, dynamic>;
    for (final raw in shared['cases'] as List<dynamic>) {
      final wanted = raw as Map<String, dynamic>;
      typing.clear();
      for (final name in (wanted['typing'] as List<dynamic>).cast<String>()) {
        typing.setTyping(name, name);
      }
      await tester.pump();
      final expected = wanted['expected'] as String?;
      expect(
        [
          for (final text in tester.widgetList<Text>(
            find.textContaining('typing…'),
          ))
            text.data,
        ],
        [?expected],
        reason: wanted['name'] as String,
      );
    }
  });

  testWidgets('while the channel loads, its list row says it is read-only', (
    tester,
  ) async {
    await _pump(
      tester,
      channel: Completer<Map<String, dynamic>>().future,
      listed: [Channel.fromJson(_dm(birchArchived: true))],
    );
    await tester.pump();

    expect(_notice, findsOneWidget);
    expect(find.byType(ModernChatInput), findsNothing);
  });

  testWidgets('with neither the channel nor its list row, the composer '
      'takes no input and offers no attachment', (tester) async {
    await _pump(tester, channel: Completer<Map<String, dynamic>>().future);
    await tester.pump();

    expect(_notice, findsNothing);
    final input = tester.widget<ModernChatInput>(find.byType(ModernChatInput));
    expect(input.enabled, isFalse);
    expect(input.overflowButtonBuilder, isNull);
    // Nothing to reply from either.
    await tester.pump();
    expect(_messageActions(tester), isNot(contains('Reply')));
  });

  testWidgets('a channel that could not be read still takes posts', (
    tester,
  ) async {
    final channel = Completer<Map<String, dynamic>>();
    await _pump(tester, channel: channel.future);
    channel.completeError(StateError('offline'));
    await tester.pumpAndSettle();

    expect(_notice, findsNothing);
    final input = tester.widget<ModernChatInput>(find.byType(ModernChatInput));
    expect(input.enabled, isTrue);
    expect(input.overflowButtonBuilder, isNotNull);
    expect(_messageActions(tester), contains('Reply'));
  });

  testWidgets('starting and cancelling a reply keeps the draft and focus', (
    tester,
  ) async {
    await _pump(tester, channel: Future.value(_dm(birchArchived: false)));
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(EditableText),
    );
    await tester.enterText(field, 'Low tide at six');
    await tester.pump();

    void expectDraft(String when) {
      final editable = tester.widget<EditableText>(field);
      expect(editable.controller.text, 'Low tide at six', reason: when);
      expect(editable.focusNode.hasFocus, isTrue, reason: when);
    }

    final reply = tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
        .actions
        .singleWhere((action) => action.label == 'Reply');
    await reply.onSelected();
    await tester.pumpAndSettle();
    expect(find.text('Replying to Birch'), findsOneWidget);
    expectDraft('after Reply');

    await tester.tap(find.bySemanticsLabel('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Replying to Birch'), findsNothing);
    expectDraft('after cancelling it');
  });

  testWidgets('a message the server refuses stays in the composer, with its '
      'mention and its reply; one it takes leaves what was typed since', (
    tester,
  ) async {
    final api = await _pump(
      tester,
      channel: Future.value(_dm(birchArchived: false)),
    );
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(EditableText),
    );
    final text =
        tester.widget<EditableText>(field).controller
            as MentionTextEditingController;
    Future<void> send() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    await tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
        .actions
        .singleWhere((action) => action.label == 'Reply')
        .onSelected();
    await tester.enterText(field, '@Tern low tide at six');
    text.addMention(0, 5, id: 'tern', label: 'Tern');
    await tester.pump();

    const sent = (content: '<@M:tern|Tern> low tide at six', replyToId: 'm-1');
    await send();
    await tester.pumpAndSettle();
    expect(api.posted, [sent]);
    expect(text.text, '@Tern low tide at six');
    expect(find.text('Replying to Birch'), findsOneWidget);

    // Sent again, whole, while the next message is begun behind it.
    final answer = Completer<Map<String, dynamic>>();
    api.onPost = () => answer.future;
    await send();
    expect(api.posted, [sent, sent]);
    await tester.enterText(field, '@Tern low tide at six bring boots');
    answer.complete({
      'id': 'm-2',
      'user_id': 'ash',
      'content': sent.content,
      'created_at': 2,
    });
    await tester.pumpAndSettle();
    expect(text.text, 'bring boots');
    expect(find.text('Replying to Birch'), findsNothing);
  });

  testWidgets('words typed anew while a post is out stay whole, also when they '
      'begin with the ones sent', (tester) async {
    final api = await _pump(
      tester,
      channel: Future.value(_dm(birchArchived: false)),
    );
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(EditableText),
    );
    await tester.enterText(field, 'hello');
    await tester.pump();
    final answer = Completer<Map<String, dynamic>>();
    api.onPost = () => answer.future;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(api.posted, hasLength(1));

    for (final text in ['', 'h', 'hello', 'hello again']) {
      await tester.enterText(field, text);
      await tester.pump();
    }
    answer.complete({
      'id': 'm-2',
      'user_id': 'ash',
      'content': 'hello',
      'created_at': 2,
    });
    await tester.pumpAndSettle();

    expect(tester.widget<EditableText>(field).controller.text, 'hello again');
  });

  for (final inThread in [false, true]) {
    testWidgets('a ${inThread ? 'thread' : 'channel'} that becomes read-only '
        'while a message is out keeps the words the server refused', (
      tester,
    ) async {
      final api = await _pump(
        tester,
        channel: Future.value({
          'id': 'dm-1',
          'name': 'harbour',
          'write_access': true,
        }),
        home: inThread
            ? Scaffold(
                body: ThreadPanel(
                  channelId: 'dm-1',
                  parentMessage: const ChannelMessage(
                    id: 'a',
                    channelId: 'dm-1',
                    content: 'Thread a',
                  ),
                  onClose: () {},
                  onReactionTap: (_, _) {},
                ),
              )
            : const ChannelPage(channelId: 'dm-1'),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ModernChatInput)),
      );
      final field = find.descendant(
        of: find.byType(ModernChatInput),
        matching: find.byType(EditableText),
      );
      await tester.enterText(field, 'Low tide at six');
      await tester.pump();
      final answer = Completer<Map<String, dynamic>>();
      api.onPost = () => answer.future;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(api.posted, hasLength(1));

      container
          .read(activeChannelProvider.notifier)
          .set(
            Channel.fromJson(const {
              'id': 'dm-1',
              'name': 'harbour',
              'write_access': false,
            }),
          );
      await tester.pump();
      answer.completeError(StateError('refused'));
      await tester.pumpAndSettle();

      expect(_notice, findsOneWidget);
      expect(find.text('Low tide at six'), findsOneWidget);

      // Nothing is sent or put in there any more, by the buttons or the keys.
      expect(
        find.byKey(const ValueKey('composer-overflow-button')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await tester.tap(field);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(api.posted, hasLength(1));
      expect(find.text('Low tide at six'), findsOneWidget);

      // With the words gone, only the notice is left.
      await tester.enterText(field, '');
      await tester.pumpAndSettle();
      expect(_notice, findsOneWidget);
      expect(find.byType(ModernChatInput), findsNothing);
    });
  }

  testWidgets('a chat that answers behind the channel gets none of its words, '
      'and is not stopped from there', (tester) async {
    final api = await _pump(
      tester,
      channel: Future.value(_dm(birchArchived: false)),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ModernChatInput)),
    );
    // Opening a channel leaves the chat open.
    final now = DateTime(2026, 12, 20);
    container
        .read(selectedModelProvider.notifier)
        .set(const Model(id: 'kestrel', name: 'Kestrel'));
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'chat-1',
            title: 'Tides',
            createdAt: now,
            updatedAt: now,
          ),
        );
    container.read(chatMessagesProvider.notifier).setMessages([
      ChatMessage(
        id: 'q',
        role: 'user',
        content: 'When is low tide?',
        timestamp: now,
      ),
      ChatMessage(
        id: 'a',
        role: 'assistant',
        content: 'Low tide',
        timestamp: now,
        isStreaming: true,
      ),
    ]);
    final field = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(EditableText),
    );
    await tester.enterText(field, 'See you at six');
    await tester.pump();
    final busy = container.read(composerBusyFactsProvider);
    expect(busy, (
      answering: true,
      stop: true,
      queue: true,
      hermes: ComposerBusyHermes.none,
    ));

    expect(find.byKey(const ValueKey('primary-btn-stop')), findsNothing);
    expect(find.byKey(const ValueKey('composer-busy-controls')), findsNothing);
    api.onPost = () async => {
      'id': 'm-2',
      'user_id': 'ash',
      'content': 'See you at six',
      'created_at': 2,
    };
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(container.read(chatDraftQueueProvider), isEmpty);
    expect(api.posted.single.content, 'See you at six');
  });

  testWidgets('the expanded editor, which holds its own copy of the words, '
      'cannot be opened while they are being posted', (tester) async {
    final api = await _pump(
      tester,
      channel: Future.value(_dm(birchArchived: false)),
    );
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(EditableText),
    );
    final expand = find.byKey(const ValueKey('composer-expand-button'));
    Future<void> send() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 500));
    }

    await tester.enterText(field, 'Low tide\nat six\nby the\nold pier');
    await tester.pump(const Duration(milliseconds: 500));
    expect(expand, findsOneWidget);
    final answer = Completer<Map<String, dynamic>>();
    api.onPost = () => answer.future;
    await send();
    expect(api.posted, hasLength(1));
    expect(expand, findsNothing);

    // Refused: the words are the user's again, and so is the editor.
    answer.completeError(StateError('refused'));
    await tester.pumpAndSettle();
    expect(expand, findsOneWidget);
  });

  testWidgets(
    'a thread, like its channel, shows that it is read-only where the '
    'user may only read',
    (tester) async {
      await _pump(
        tester,
        channel: Future.value({
          'id': 'dm-1',
          'name': 'harbour',
          'write_access': false,
        }),
      );
      await tester.pumpAndSettle();
      expect(_notice, findsOneWidget);
      expect(find.byType(ModernChatInput), findsNothing);

      await tester
          .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
          .actions
          .singleWhere((action) => action.label == 'Thread')
          .onSelected();
      await tester.pumpAndSettle();
      final thread = find.byType(ThreadPanel);
      expect(find.descendant(of: thread, matching: _notice), findsOneWidget);
      expect(find.byType(ModernChatInput), findsNothing);
    },
  );

  testWidgets('a reply taken while another thread shows leaves its own thread, '
      'and only what was typed behind it stays there', (tester) async {
    ChannelMessage parent(String id) =>
        ChannelMessage(id: id, channelId: 'dm-1', content: 'Thread $id');
    final shown = ValueNotifier(parent('a'));
    addTearDown(shown.dispose);
    final api = await _pump(
      tester,
      channel: Future.value(_dm(birchArchived: false)),
      home: Scaffold(
        body: ValueListenableBuilder(
          valueListenable: shown,
          builder: (_, message, _) => ThreadPanel(
            channelId: 'dm-1',
            parentMessage: message,
            onClose: () {},
            onReactionTap: (_, _) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byType(ModernChatInput),
      matching: find.byType(EditableText),
    );
    final text =
        tester.widget<EditableText>(field).controller
            as MentionTextEditingController;
    Future<void> show(String id) async {
      shown.value = parent(id);
      await tester.pumpAndSettle();
    }

    for (final (behind, left) in [('', ''), (' bring boots', 'bring boots')]) {
      final answer = Completer<Map<String, dynamic>>();
      api.onPost = () => answer.future;
      await tester.enterText(field, 'Low tide at six');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.enterText(field, 'Low tide at six$behind');
      await show('b');
      await tester.enterText(field, 'Elsewhere');
      answer.complete({
        'id': 'r$left',
        'user_id': 'ash',
        'content': 'Low tide at six',
        'parent_id': 'a',
        'created_at': 2,
      });
      await tester.pumpAndSettle();
      expect(text.text, 'Elsewhere');
      await show('a');
      expect(text.text, left);
    }
  });

  testWidgets('a read-only direct message offers no Reply', (tester) async {
    for (final archived in [true, false]) {
      await _pump(tester, channel: Future.value(_dm(birchArchived: archived)));
      await tester.pumpAndSettle();

      expect(_notice, archived ? findsOneWidget : findsNothing);
      expect(_messageActions(tester).contains('Reply'), !archived);
      expect(
        tester
            .widgetList<ModernChatInput>(find.byType(ModernChatInput))
            .map((input) => input.enabled),
        archived ? isEmpty : [true],
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('the app\'s copy of a photo goes with its message, posted or '
      'refused', (tester) async {
    for (final posted in [true, false]) {
      final photo = (await tester.runAsync(() async {
        final folder = await Directory.systemTemp.createTemp('camera-');
        addTearDown(() => folder.delete(recursive: true));
        final taken = File('${folder.path}/shore.png')..writeAsStringSync('x');
        return takePickedFile(taken.path);
      }))!;
      final api = await _pump(
        tester,
        channel: Future.value(_dm(birchArchived: false)),
        files: _Camera(photo),
      );
      await tester.pumpAndSettle();
      if (posted) {
        api.onPost = () async => {
          'id': 'm-2',
          'user_id': 'ash',
          'content': '',
          'created_at': 2,
        };
      }
      await tester.tap(find.bySemanticsLabel('Attach'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Camera'));
      for (var tries = 0; tries < 200 && photo.existsSync(); tries++) {
        // Files are read and deleted outside the test's own time.
        await tester.runAsync(() => pumpEventQueue(times: 5));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(api.posted, hasLength(1));
      expect(photo.existsSync(), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
