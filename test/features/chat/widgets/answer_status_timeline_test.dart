import 'package:conduit/features/chat/widgets/tool_left_out_line.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/direct_connections/services/direct_left_out_attachments.dart'
    show kAttachmentsLeftOutAction;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _Tools extends ToolsList {
  static Tool _ferry({required bool needsSignIn}) => Tool(
    id: 'server:mcp:ferry',
    name: 'Ferry desk',
    needsSignIn: needsSignIn,
    signedIn: !needsSignIn,
  );

  @override
  Future<List<Tool>> build() async => [_ferry(needsSignIn: true)];

  void signIn() => state = AsyncData([_ferry(needsSignIn: false)]);
}

void main() {
  testWidgets('an answer that went without a tool says so, and the sign-in until '
      'the user has signed in', (tester) async {
    final container = ProviderContainer(
      overrides: [toolsListProvider.overrideWith(_Tools.new)],
    );
    addTearDown(container.dispose);
    await container.read(toolsListProvider.future);
    const line = "Failed to connect to MCP server 'ferry'";
    Future<void> show(String answerId) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: AnswerStatusTimeline(
                answerId: answerId,
                updates: const [
                  ChatStatusUpdate(
                    action: 'tool_connection',
                    description: line,
                    done: true,
                  ),
                ],
                isStreaming: false,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await show('a1');
    expect(
      find.text('Ferry desk needs you to sign in, so your message was sent '
          'without it.'),
      findsOneWidget,
    );
    (container.read(toolsListProvider.notifier) as _Tools).signIn();
    await tester.pump();
    expect(find.text('Your message was sent without Ferry desk.'), findsOneWidget);
    // Scrolled away and back.
    await tester.pumpWidget(const SizedBox());
    await show('a1');
    expect(find.text('Your message was sent without Ferry desk.'), findsOneWidget);
    // Somebody signed in can find the tool out of reach.
    await show('a2');
    expect(find.text(line), findsOneWidget);
  });

  testWidgets('what the request left out shows beside the last step of the '
      'answer, which would take its place in the timeline', (tester) async {
    const note = "The model didn't get heron.png from an earlier message.";
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AnswerStatusTimeline(
              answerId: 'a1',
              updates: [
                ChatStatusUpdate(
                  action: kAttachmentsLeftOutAction,
                  description: note,
                  done: true,
                ),
                ChatStatusUpdate(description: 'Read the notes', done: true),
              ],
              isStreaming: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text(note), findsOneWidget);
    expect(find.text('Read the notes'), findsOneWidget);
  });
}
