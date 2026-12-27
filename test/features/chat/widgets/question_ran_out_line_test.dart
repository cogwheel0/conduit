import 'package:conduit/features/chat/widgets/question_ran_out_line.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_ran_out_questions.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('stands under the answer whose question ran out, and not in a '
      'copy of the chat', (tester) async {
    final container = ProviderContainer(
      overrides: [appDatabaseProvider.overrideWithValue(null)],
    );
    addTearDown(container.dispose);
    void opens(String id) => container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: id,
            title: 'Harbour',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        );
    opens('chat-1');
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Column(
              children: [
                QuestionRanOutLine(answerId: 'a1'),
                QuestionRanOutLine(answerId: 'a2'),
              ],
            ),
          ),
        ),
      ),
    );
    final line = find.text('This question ran out before you answered.');
    expect(line, findsNothing);

    final questions = container.read(openWebUiRanOutQuestionsProvider.notifier);
    await questions.note('chat-1', 'a2');
    await tester.pump();
    expect(line, findsOneWidget);
    expect(
      find.ancestor(
        of: line,
        matching: find.byWidgetPredicate(
          (it) => it is QuestionRanOutLine && it.answerId == 'a2',
        ),
      ),
      findsOneWidget,
    );

    opens('copy-1');
    await tester.pump();
    expect(line, findsNothing);
  });
}
