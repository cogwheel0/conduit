import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/tools/providers/tool_sign_in_notices.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('the open chat says which tools a message went out without, as '
      'it comes or once the chat is opened', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedModelProvider.overrideWith(_Selected.new),
          apiServiceProvider.overrideWithValue(null),
          toolsListProvider.overrideWith(_Tools.new),
          activeConversationProvider.overrideWith(_Chat.new),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ModernChatInput)),
    );
    final chat = container.read(activeConversationProvider.notifier) as _Chat;
    chat.open('chat-1');
    final notices = container.read(toolSignInNoticesProvider.notifier);
    notices.sentWithout('chat-1', const [
      Tool(id: 'server:mcp:ferry', name: 'Ferry desk'),
      Tool(id: 'server:mcp:lamp', name: 'Lighthouse'),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    final l10n = AppLocalizationsEn();
    expect(
      find.text(
        [
          l10n.toolSignInMessageSentWithout('Ferry desk'),
          l10n.toolSignInMessageSentWithout('Lighthouse'),
        ].join('\n'),
      ),
      findsOneWidget,
    );
    check(container.read(toolSignInNoticesProvider)).isEmpty();
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();

    // Another chat's waits for that chat to be opened.
    notices.sentWithout('chat-2', const [Tool(id: 'calendar', name: 'Diary')]);
    await tester.pumpAndSettle();
    final diary = find.text(l10n.toolSignInMessageSentWithout('Diary'));
    expect(diary, findsNothing);
    chat.open('chat-2');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(diary, findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => const Model(id: 'm', name: 'M');
}

final class _Chat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;

  /// Signed in nowhere, the app would close the chat.
  @override
  void set(Conversation? conversation) {}

  void open(String id) => state = Conversation(
    id: id,
    title: id,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  );
}

final class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}
