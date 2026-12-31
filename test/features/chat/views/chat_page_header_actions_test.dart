import 'dart:async';

import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/platform/android_assistant_handler.dart';
import 'package:conduit/features/chat/widgets/live_connection_button.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kMessageAuthorMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/models/shared_chat.dart'
    show kChatWriteAccessMetadataKey;
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  void show(List<ChatMessage> messages) => state = messages;
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// Says which chat is being opened, and opens none.
class _Opening extends ConversationSelection {
  void set(String? id, {String? title}) {
    state = ConversationSelectionState(
      pendingConversationId: id,
      pendingTitle: title,
      isLoading: id != null,
    );
    ref.read(isLoadingConversationProvider.notifier).set(id != null);
  }
}

/// Saves a temporary chat once [saved] says as what.
class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'header',
          name: 'Example server',
          url: 'https://header.example.test',
        ),
        workerManager: WorkerManager(),
      );

  Completer<Conversation> saved = Completer();

  @override
  Future<Conversation> createConversation({
    required String title,
    required List<ChatMessage> messages,
    String? model,
    bool onDirectConnection = false,
    String? systemPrompt,
    String? folderId,
    Map<String, dynamic>? chatParams,
  }) => saved.future;
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'fixture-model', name: 'Fixture model'),
  ];
}

class _SelectedModel extends SelectedModel {
  @override
  Model? build() => const Model(id: 'fixture-model', name: 'Fixture model');
}

class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const [];
}

class _NoModel extends SelectedModel {
  @override
  Model? build() => null;
}

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

class _Speech extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _Connectivity extends Fake implements ConnectivityService {
  @override
  Stream<ConnectivityStatus> get statusStream => const Stream.empty();
  @override
  ConnectivityStatus get currentStatus => ConnectivityStatus.online;
  @override
  bool get isOnline => true;
  @override
  bool get isAppForeground => true;
  @override
  int get lastLatencyMs => 0;
}

final _firstTurn = [
  ChatMessage(
    id: 'turn-user',
    role: 'user',
    content: 'Which herbs grow well on a sunny windowsill?',
    timestamp: DateTime.utc(2026, 10, 1),
    model: 'fixture-model',
  ),
];

final _conversation = Conversation(
  id: 'herb-chat',
  title: 'Windowsill herbs',
  createdAt: DateTime.utc(2026, 10, 1),
  updatedAt: DateTime.utc(2026, 10, 1),
);

typedef _PageWords = ({
  String? title,
  String label,
  bool bare,
  String? hint,
});

final class _Pending extends Notifier<bool> {
  @override
  bool build() => true;

  void known() => state = false;
}

Future<ProviderContainer> _pumpChatPage(
  WidgetTester tester, {
  EdgeInsets? safePadding,
  bool android = false,
  Size size = const Size(402, 874),
  double textScale = 1,
  bool models = true,
  bool signedIn = false,
  Future<Model?>? Function()? defaultModel,
  User? user,
  Override? more,
}) async {
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final platform = android ? TargetPlatform.android : TargetPlatform.iOS;
  PlatformUiCapabilities.debugPlatformOverride = platform;
  PlatformUiCapabilities.debugIOSMajorVersionOverride = android ? null : 26;
  PlatformUiCapabilities.debugNativeIOS26Override = !android;
  addTearDown(PlatformUiCapabilities.resetDebugOverrides);

  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      apiServiceProvider.overrideWithValue(_Api()),
      conversationSelectionProvider.overrideWith(_Opening.new),
      activeConversationProvider.overrideWith(_Active.new),
      openWebUiChatImportOfferedProvider.overrideWithValue(true),
      openWebUiChatSettingsMenuEntryProvider.overrideWith(
        (ref) => OpenWebUiChatSettingsMenuEntry.none,
      ),
      appDatabaseProvider.overrideWith((ref) => null),
      connectivityServiceProvider.overrideWithValue(_Connectivity()),
      isAuthenticatedProvider2.overrideWithValue(signedIn),
      if (user != null) currentUserProvider2.overrideWithValue(user),
      ?more,
      reviewerModeProvider.overrideWithValue(false),
      selectedModelProvider.overrideWith(
        models ? _SelectedModel.new : _NoModel.new,
      ),
      if (!models) defaultModelProvider.overrideWith((ref) => defaultModel?.call()),
      chatMessagesProvider.overrideWith(_Messages.new),
      optimizedStorageServiceProvider.overrideWithValue(_Storage()),
      isChatStreamingProvider.overrideWith(
        (ref) => ref
            .watch(chatMessagesProvider)
            .any((message) => message.isStreaming),
      ),
      conversationsProvider.overrideWith(_Conversations.new),
      modelsProvider.overrideWith(models ? _Models.new : _NoModels.new),
      foldersProvider.overrideWith(_Folders.new),
      toolsListProvider.overrideWith(_Tools.new),
      textToSpeechControllerProvider.overrideWith(_Speech.new),
      liveConnectionDisconnectedProvider.overrideWith(
        (ref) => Stream.value(false),
      ),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat)
            .copyWith(platform: platform),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: safePadding == null
            ? null
            : (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(padding: safePadding, viewPadding: safePadding),
                child: child!,
              ),
        home: const ChatPage(),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  return container;
}

List<Object> _barActions(WidgetTester tester) => [
  for (final item
      in tester
          .widget<ConduitToolbarActionCluster>(
            find.byType(ConduitToolbarActionCluster),
          )
          .items)
    item.id,
];

Future<void> _tearDown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 2));
}

void main() {
  test('the first send holds a new chat\'s actions until its chat exists', () {
    // Nothing sent: no hold.
    expect(
      chatHeaderHoldsNewChatActions(
        hasMessages: false,
        hasSettledConversation: false,
        holdExpired: false,
      ),
      isFalse,
    );
    // The first message is on its way, its conversation not made yet.
    expect(
      chatHeaderHoldsNewChatActions(
        hasMessages: true,
        hasSettledConversation: false,
        holdExpired: false,
      ),
      isTrue,
    );
    // The conversation exists: the chat's own actions.
    expect(
      chatHeaderHoldsNewChatActions(
        hasMessages: true,
        hasSettledConversation: true,
        holdExpired: false,
      ),
      isFalse,
    );
    // It took too long: show the chat's actions anyway.
    expect(
      chatHeaderHoldsNewChatActions(
        hasMessages: true,
        hasSettledConversation: false,
        holdExpired: true,
      ),
      isFalse,
    );
  });

  testWidgets('a refused request to summarize the screen is said once, and '
      'goes to no chat opened later', (tester) async {
    final container = await _pumpChatPage(tester, android: true, models: false);
    final said = find.text('No models available');
    container.read(screenRequestProvider.notifier).ask('Sowing dates');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(said, findsOneWidget);
    expect(container.read(screenRequestProvider), isNull);
    await _tearDown(tester);
  });

  testWidgets('a request to summarize the screen goes to no other chat', (
    tester,
  ) async {
    Future<Model?>? found;
    final container = await _pumpChatPage(
      tester,
      android: true,
      models: false,
      defaultModel: () => found,
    );
    final said = find.text(
      "Your screen wasn't sent. Open the chat you want and ask again.",
    );
    final requests = container.read(screenRequestProvider.notifier);
    void open(String id) => container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: id,
            title: id,
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        );

    // Another chat is opened before the page tries it.
    requests.ask('Sowing dates');
    open('orchard');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(said, findsOneWidget);
    expect(container.read(screenRequestProvider), isNull);
    for (var second = 0; second < 8; second++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(said, findsNothing);

    // And while it waits for a model.
    final model = Completer<Model?>();
    found = model.future;
    container.read(activeConversationProvider.notifier).set(null);
    container.invalidate(defaultModelProvider);
    requests.ask('Sowing dates');
    await tester.pump();
    expect(container.read(screenRequestProvider), isNotNull);
    open('meadow');
    model.complete(const Model(id: 'fixture-model', name: 'Fixture model'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(said, findsOneWidget);
    expect(container.read(screenRequestProvider), isNull);
    expect(container.read(chatMessagesProvider), isEmpty);
    await _tearDown(tester);
  });

  // The page can't take the request yet at any of these moments.
  for (final moment in [
    'is opening',
    'is being saved',
    'gets its first message',
    'gets another request',
  ]) {
    for (final leaves in [false, true]) {
      testWidgets(
          'a request to summarize the screen, asked while its chat $moment, '
          '${leaves ? 'goes to no other' : 'goes there'}', (tester) async {
        final container = await _pumpChatPage(
          tester,
          android: true,
          signedIn: true,
        );
        final requests = container.read(screenRequestProvider.notifier);
        final active = container.read(activeConversationProvider.notifier);
        final opening =
            container.read(conversationSelectionProvider.notifier) as _Opening;
        final other = _conversation.copyWith(id: 'other-chat');

        switch (moment) {
          case 'is opening':
            opening.set(conversationScopedId(_conversation));
            requests.ask('Sowing dates');
            await tester.pump();
            if (leaves) opening.set(conversationScopedId(other));
            active.set(leaves ? other : _conversation);
            opening.set(null);
          case 'is being saved':
            active.set(_conversation.copyWith(id: 'local:herbs'));
            (container.read(chatMessagesProvider.notifier) as _Messages)
                .show(_firstTurn);
            container.read(temporaryChatEnabledProvider.notifier).set(true);
            await tester.pump();
            await tester.pump(const Duration(seconds: 1));
            await tester.tap(find.byIcon(Icons.save_alt));
            requests.ask('Sowing dates');
            await tester.pump();
            if (leaves) active.set(other);
            (container.read(apiServiceProvider)! as _Api).saved.complete(
              _conversation,
            );
          default:
            container.read(temporaryChatEnabledProvider.notifier).set(true);
            if (moment == 'gets another request') {
              requests.ask('Pruning hours');
              tester.binding.addPostFrameCallback((_) {
                requests.ask('Sowing dates');
                if (leaves) active.set(other);
              });
              await tester.pump();
              break;
            }
            tester
                .widget<ModernChatInput>(find.byType(ModernChatInput))
                .onSendMessage('Which herbs grow well?');
            requests.ask('Sowing dates');
            if (leaves) active.set(other);
        }
        final notSent = find.text(
          "Your screen wasn't sent. Open the chat you want and ask again.",
        );
        var said = false;
        // Behind "Chat saved", which comes in either case.
        for (var i = 0; i < 45; i++) {
          await tester.pump(const Duration(milliseconds: 200));
          said |= notSent.tryEvaluate();
        }

        expect(container.read(screenRequestProvider), isNull);
        expect(said, leaves);
        expect(
          container
              .read(chatMessagesProvider)
              .where((message) => message.content.contains('Sowing dates')),
          leaves ? isEmpty : hasLength(1),
        );
        await _tearDown(tester);
      });
    }
  }

  test('a screen asked about again is its own request', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final requests = container.read(screenRequestProvider.notifier)
      ..ask('Sowing dates');
    final first = container.read(screenRequestProvider)!;
    requests
      ..ask('Sowing dates')
      ..end(first);
    expect(container.read(screenRequestProvider)?.text, 'Sowing dates');
  });

  testWidgets(
    'a first send changes the bar actions once, to New Chat and More',
    (tester) async {
      final container = await _pumpChatPage(tester);
      expect(_barActions(tester), ['temporary-chat']);
      expect(find.byKey(const ValueKey('chat-sidebar-toggle')), findsOneWidget);

      final seen = <String>[_barActions(tester).join(',')];
      void record() {
        final current = _barActions(tester).join(',');
        if (current != seen.last) seen.add(current);
      }

      // The message lands before its conversation is made, then a local
      // placeholder stands in until the server's chat replaces it.
      (container.read(chatMessagesProvider.notifier) as _Messages).show(
        _firstTurn,
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        record();
      }
      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              _conversation.copyWith(id: 'local:herb-chat'),
              ChatStorageKind.openWebUi,
            ),
          );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        record();
      }
      container.read(activeConversationProvider.notifier).set(_conversation);
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        record();
      }

      // Exactly one change, never through "toggle and New Chat" or "New Chat
      // alone".
      expect(seen, ['temporary-chat', 'new-chat,more']);
      await _tearDown(tester);
    },
  );

  testWidgets('an open temporary chat offers Save Chat, though the switch is '
      'off', (tester) async {
    final container = await _pumpChatPage(tester);
    container
        .read(activeConversationProvider.notifier)
        .set(_conversation.copyWith(id: 'local:herb-chat'));
    (container.read(chatMessagesProvider.notifier) as _Messages).show(
      _firstTurn,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(container.read(temporaryChatEnabledProvider), isFalse);
    expect(_barActions(tester), contains('save-chat'));
    await _tearDown(tester);
  });

  testWidgets("on Android the bar's icon buttons are named", (tester) async {
    final semantics = tester.ensureSemantics();
    final container = await _pumpChatPage(tester, android: true);
    void named(String label) => expect(
      tester.getSemantics(find.bySemanticsLabel(label)),
      isSemantics(label: label, isButton: true, hasTapAction: true),
    );
    named('Temporary Chat');

    container
        .read(activeConversationProvider.notifier)
        .set(_conversation.copyWith(id: 'local:herb-chat'));
    (container.read(chatMessagesProvider.notifier) as _Messages).show(
      _firstTurn,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    named('Save Chat');
    named('New Chat');

    container.read(activeConversationProvider.notifier).set(_conversation);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    named('More');
    semantics.dispose();
    await _tearDown(tester);
  });

  testWidgets('Save Chat waits for the answer that is being written', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final container = await _pumpChatPage(tester, android: true);
    container
        .read(activeConversationProvider.notifier)
        .set(_conversation.copyWith(id: 'local:herb-chat'));
    final messages =
        container.read(chatMessagesProvider.notifier) as _Messages;
    for (final answering in [true, false]) {
      messages.show([
        ..._firstTurn,
        ChatMessage(
          id: 'turn-answer',
          role: 'assistant',
          content: 'Basil and thyme.',
          timestamp: DateTime.utc(2026, 10, 1),
          model: 'fixture-model',
          isStreaming: answering,
        ),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        tester.getSemantics(find.bySemanticsLabel('Save Chat')),
        isSemantics(
          label: 'Save Chat',
          isButton: true,
          isEnabled: !answering,
          hasTapAction: !answering,
        ),
      );
    }
    semantics.dispose();
    await _tearDown(tester);
  });

  testWidgets('without a conversation the hold ends after a moment', (
    tester,
  ) async {
    final container = await _pumpChatPage(tester);
    (container.read(chatMessagesProvider.notifier) as _Messages).show(
      _firstTurn,
    );
    await tester.pump(const Duration(milliseconds: 16));
    expect(_barActions(tester), ['temporary-chat']);
    await tester.pump(kChatHeaderNewChatActionsHold);
    await tester.pump(const Duration(milliseconds: 16));
    // What a chat without a conversation offers: the toggle and New Chat.
    expect(_barActions(tester), ['temporary-chat', 'new-chat']);
    // The send has read the setting, so until its chat exists the toggle
    // changes nothing; past the hold it shows as disabled.
    final toggle = tester
        .widget<ConduitToolbarActionCluster>(
          find.byType(ConduitToolbarActionCluster),
        )
        .items
        .firstWhere((item) => item.id == 'temporary-chat')
        .action;
    expect(toggle.onPressed, isNull);
    expect(toggle.enabled, isFalse);
    expect(container.read(temporaryChatEnabledProvider), isFalse);
    await _tearDown(tester);
  });

  testWidgets('the header has the chat\'s title alone until it is known which '
      'model the chat is on', (tester) async {
    final pending = NotifierProvider<_Pending, bool>(_Pending.new);
    final container = await _pumpChatPage(
      tester,
      more: openChatModelShownProvider.overrideWith(
        (ref) => (pending: ref.watch(pending), own: null),
      ),
    );
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'ferry',
            title: 'The ferry list',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        );
    await tester.pump();
    ConduitAdaptiveAppBarModelSelector pill() =>
        tester.widget(find.byType(ConduitAdaptiveAppBarModelSelector));
    final model = container.read(selectedModelProvider)!.name;
    expect((pill().title, pill().label), (null, 'The ferry list'));

    container.read(pending.notifier).known();
    await tester.pump();
    expect((pill().title, pill().label), ('The ferry list', model));
    await _tearDown(tester);
  });

  testWidgets('from the press on a chat until it is open, header and message '
      'box name it and no model', (tester) async {
    final container = await _pumpChatPage(
      tester,
      more: appSettingsProvider.overrideWithBuild(
        (_, _) => const AppSettings(showModelNameInComposer: true),
      ),
    );
    final opening =
        container.read(conversationSelectionProvider.notifier) as _Opening;
    _PageWords read() {
      final pill = tester.widget<ConduitAdaptiveAppBarModelSelector>(
        find.byType(ConduitAdaptiveAppBarModelSelector),
      );
      return (
        title: pill.title,
        label: pill.label,
        bare: pill.isLoading,
        hint: tester
            .widget<ModernChatInput>(find.byType(ModernChatInput))
            .placeholder,
      );
    }

    final model = container.read(selectedModelProvider)!.name;
    final before = read();
    expect(before.label, model);
    expect(before.hint, contains(model));

    opening.set('ferry', title: 'The ferry list');
    await tester.pump();
    expect(read(), (
      title: null,
      label: 'The ferry list',
      bare: false,
      hint: null,
    ));

    // From a link: nothing here knows its title.
    opening.set('pier');
    await tester.pump();
    expect(read(), (title: null, label: 'Loading', bare: true, hint: null));

    opening.set(null);
    await tester.pump();
    expect(read(), before);
    await _tearDown(tester);
  });

  testWidgets('the model pill starts beside the sidebar button and may take '
      'the room up to the trailing actions', (tester) async {
    final container = await _pumpChatPage(tester);
    final pill = find.byType(ConduitAdaptiveAppBarModelSelector);
    final sidebar = find.byKey(const ValueKey('chat-sidebar-toggle'));
    // The bar's 8 pt gap after the sidebar button.
    expect(
      tester.getTopLeft(pill).dx - tester.getTopRight(sidebar).dx,
      closeTo(kConduitBarTitleGap, 0.5),
    );
    // A new chat: everything between the sidebar button and the one
    // trailing circle (402 - 2 * 16 - 44 - 44 - 2 * 8).
    expect(
      tester.widget<ConduitAdaptiveAppBarModelSelector>(pill).maxWidth,
      266,
    );

    container.read(activeConversationProvider.notifier).set(_conversation);
    (container.read(chatMessagesProvider.notifier) as _Messages).show(
      _firstTurn,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(_barActions(tester), ['new-chat', 'more']);
    expect(
      tester.getTopLeft(pill).dx - tester.getTopRight(sidebar).dx,
      closeTo(kConduitBarTitleGap, 0.5),
    );
    // A chat's title may run up to the two-glyph group, 8 pt clear
    // (402 - 2 * 16 - 44 - 103 - 2 * 8), rather than twice the room from
    // the centre line to the nearer control.
    final maxWidth = tester
        .widget<ConduitAdaptiveAppBarModelSelector>(pill)
        .maxWidth;
    expect(maxWidth, 207);
    await _tearDown(tester);
  });

  testWidgets('the header keeps clear of a side safe area, and the model '
      'pill gives up that room', (tester) async {
    // iPhone Duo's front display: the status bar runs down the right edge.
    await _pumpChatPage(
      tester,
      safePadding: const EdgeInsets.only(top: 24, right: 54),
    );
    final pill = find.byType(ConduitAdaptiveAppBarModelSelector);
    final sidebar = find.byKey(const ValueKey('chat-sidebar-toggle'));
    final actions = find.byType(ConduitToolbarActionCluster);
    expect(tester.getTopLeft(sidebar).dx, Spacing.inputPadding);
    expect(tester.getTopRight(actions).dx, 402 - 54 - Spacing.inputPadding);
    // 266 without the strip, less its 54 pt.
    expect(
      tester.widget<ConduitAdaptiveAppBarModelSelector>(pill).maxWidth,
      212,
    );
    await _tearDown(tester);
  });

  testWidgets('a tap on the Temporary Chat glyph turns it on and off at once', (
    tester,
  ) async {
    final container = await _pumpChatPage(tester);
    ConduitToolbarClusterItem toggle() => tester
        .widget<ConduitToolbarActionCluster>(
          find.byType(ConduitToolbarActionCluster),
        )
        .items
        .single;
    expect(toggle().id, 'temporary-chat');
    expect(container.read(temporaryChatEnabledProvider), isFalse);

    toggle().action.onPressed!();
    await tester.pumpAndSettle();
    // No popover stands between the tap and the setting: it is on, and the
    // empty chat says so.
    expect(container.read(temporaryChatEnabledProvider), isTrue);
    expect(
      find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == 'CupertinoSwitch',
      ),
      findsNothing,
    );
    expect(find.text("This chat won't appear in history"), findsOneWidget);

    // Hermes and LibreChat keep every chat: nothing says it stays out.
    final pick = container.read(selectedModelProvider.notifier);
    final harbor = container.read(selectedModelProvider);
    for (final model in [
      hermesSyntheticModel(),
      libreChatCatalog(
        startupConfig: const {},
        endpoints: const {
          'Harbour': {'order': 1, 'type': 'custom'},
        },
        models: const {
          'Harbour': ['heron'],
        },
      ).single,
    ]) {
      pick.set(model);
      await tester.pumpAndSettle();
      expect(container.read(temporaryChatEnabledProvider), isTrue);
      expect(find.text("This chat won't appear in history"), findsNothing);
      expect(toggle().id, 'temporary-chat');
    }
    pick.set(harbor);
    await tester.pumpAndSettle();
    expect(find.text("This chat won't appear in history"), findsOneWidget);

    toggle().action.onPressed!();
    await tester.pumpAndSettle();
    expect(container.read(temporaryChatEnabledProvider), isFalse);
    expect(find.text("This chat won't appear in history"), findsNothing);
    await _tearDown(tester);
  });

  test('the composer asks the chat\'s model, or Conduit without one', () {
    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(
      chatComposerPlaceholder(l10n, modelName: 'GPT-5 mini'),
      'Ask GPT-5 mini',
    );
    // A name split over lines still reads as one.
    expect(
      chatComposerPlaceholder(l10n, modelName: ' Research\n Assistant '),
      'Ask Research Assistant',
    );
    // A long name is cut short; the header's pill shows it whole.
    final long = chatComposerPlaceholder(
      l10n,
      modelName: 'research-assistant-with-a-long-name-v2-instruct',
    );
    expect(long, 'Ask research-assistant-with\u2026');
    expect(
      long!.substring('Ask '.length).characters.length,
      kChatComposerPlaceholderMaxNameLength,
    );
    // Whole characters only: an emoji is never split.
    expect(
      chatComposerPlaceholder(
        l10n,
        modelName: '\u{1F469}\u200D\u{1F52C} ${'a' * 30}',
      ),
      'Ask \u{1F469}\u200D\u{1F52C} ${'a' * 21}\u2026',
    );
    // No name: the composer keeps "Ask Conduit".
    expect(chatComposerPlaceholder(l10n, modelName: null), isNull);
    expect(chatComposerPlaceholder(l10n, modelName: '  '), isNull);
  });

  testWidgets('the composer names the selected model only once the setting '
      'is on', (tester) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final container = await _pumpChatPage(tester);
    String? placeholder() => tester
        .widget<ModernChatInput>(find.byType(ModernChatInput))
        .placeholder;

    // Off by default: the composer keeps its own "Ask Conduit".
    expect(container.read(appSettingsProvider).showModelNameInComposer, false);
    expect(placeholder(), isNull);
    expect(
      tester
          .widget<CupertinoTextField>(find.byType(CupertinoTextField))
          .placeholder,
      contains('Ask Conduit'),
    );

    await container
        .read(appSettingsProvider.notifier)
        .setShowModelNameInComposer(true);
    await tester.pump();
    expect(placeholder(), 'Ask Fixture model');

    await container
        .read(appSettingsProvider.notifier)
        .setShowModelNameInComposer(false);
    await tester.pump();
    expect(placeholder(), isNull);
    await _tearDown(tester);
  });

  for (final (where, size, textScale) in [
    ('a phone', const Size(402, 874), 1.0),
    ('a small phone at 2x text', const Size(320, 568), 2.0),
    ('a tablet', const Size(1180, 820), 1.0),
  ]) {
    for (final android in [true, false]) {
      testWidgets('a shared chat on $where (android: $android) has its title, '
          'who shared it and Clone Chat, and no message box', (tester) async {
        final container = await _pumpChatPage(
          tester,
          android: android,
          size: size,
          textScale: textScale,
        );
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation.copyWith(
                id: 'shared:herbs',
                userId: 'avery',
                metadata: const {'openwebui_shared_link_owner': 'Avery'},
              ),
            );
        (container.read(chatMessagesProvider.notifier) as _Messages).show(
          _firstTurn,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        expect(tester.takeException(), isNull);
        expect(find.byType(ModernChatInput), findsNothing);
        expect(
          find.text(
            'Avery shared this chat. Only its owner can send messages.',
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('shared-chat-clone')).hitTestable(),
          findsOneWidget,
        );
        expect(find.text('Fixture model'), findsNothing);
        final bar = tester.widget<ConduitAdaptiveAppBarModelSelector>(
          find.byType(ConduitAdaptiveAppBarModelSelector),
        );
        expect(bar.label, 'Windowsill herbs');
        expect(bar.showChevron, isFalse);
        await _tearDown(tester);
      });
    }
  }

  testWidgets('a chat shared with Allow replies has the message box in place '
      'of the notice, and says who asked what', (tester) async {
    final container = await _pumpChatPage(
      tester,
      user: const User(
        id: 'robin',
        username: 'Robin',
        email: 'robin@example.test',
        role: 'user',
      ),
    );
    final open = container.read(activeConversationProvider.notifier);
    final shared = _conversation.copyWith(userId: 'avery');
    open.set(shared);
    (container.read(chatMessagesProvider.notifier) as _Messages).show([
      _firstTurn.single.copyWith(
        metadata: const {
          kMessageAuthorMetadataKey: {'id': 'avery', 'name': 'Avery'},
        },
      ),
      _firstTurn.single.copyWith(
        id: 'turn-own',
        content: 'And on the balcony?',
        metadata: const {
          kMessageAuthorMetadataKey: {'id': 'robin', 'name': 'Robin'},
        },
      ),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ModernChatInput), findsNothing);

    open.set(
      shared.copyWith(metadata: const {kChatWriteAccessMetadataKey: true}),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    expect(find.byType(ModernChatInput), findsOneWidget);
    expect(find.text('Avery'), findsOneWidget);
    expect(find.text('Robin'), findsNothing);
    await _tearDown(tester);
  });
}
