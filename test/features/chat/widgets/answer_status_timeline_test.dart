import 'package:conduit/features/chat/widgets/tool_left_out_line.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/direct_connections/services/direct_left_out_attachments.dart'
    show kAttachmentsLeftOutAction;
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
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
