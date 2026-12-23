import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/tools/providers/tool_sign_in_notices.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('the chat says which tools a message went out without', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedModelProvider.overrideWith(_Selected.new),
          apiServiceProvider.overrideWithValue(null),
          toolsListProvider.overrideWith(_Tools.new),
          chatPicksSessionProvider.overrideWith(_Chat.new),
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
    await container.read(toolsListProvider.future);

    container.read(toolSignInNoticesProvider.notifier).messageSent([
      'server:mcp:ferry',
      'server:mcp:lamp',
      'plain',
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
  });
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => const Model(id: 'm', name: 'M');
}

final class _Chat extends ChatPicksSession {
  @override
  Object build() => Object();
}

final class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [
    Tool(id: 'server:mcp:ferry', name: 'Ferry desk', needsSignIn: true),
    Tool(id: 'server:mcp:lamp', name: 'Lighthouse', needsSignIn: true),
    Tool(id: 'plain', name: 'Plain'),
  ];
}
