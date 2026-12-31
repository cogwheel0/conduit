import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/user_message_bubble.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/settings_service.dart'
    show streamingHapticsEnabledProvider;
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _InactiveTts extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

Map<String, dynamic> _text(String words) => {
  'type': 'message',
  'id': 'm-$words',
  'role': 'assistant',
  'content': [
    {'type': 'output_text', 'text': words},
  ],
};

Map<String, dynamic> _compaction(String status, [String? summary]) => {
  'type': 'open_webui:context_compaction',
  'id': 'cc',
  'status': status,
  'summary': ?summary,
};

ChatMessage _answer(
  List<Map<String, dynamic>> output, {
  bool streaming = false,
  String id = 'answer',
}) => ChatMessage(
  id: id,
  role: 'assistant',
  content: renderStructuredOutputBlocks(parseOpenWebUIStructuredOutput(output)),
  timestamp: DateTime.utc(2026, 12, 26),
  isStreaming: streaming,
  output: output,
);

/// Open WebUI's compactions in Flutter's transcript.
void main() {
  Future<void> show(WidgetTester tester, Widget message) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          streamingHapticsEnabledProvider.overrideWithValue(false),
          textToSpeechControllerProvider.overrideWith(_InactiveTts.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: SingleChildScrollView(child: message)),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
  }

  Finder words(String text) => find.textContaining(text, findRichText: true);
  double top(WidgetTester tester, String text) =>
      tester.getTopLeft(words(text).first).dy;

  Widget answer(ChatMessage message) => AssistantMessageWidget(
    message: message,
    isStreaming: message.isStreaming,
    animateOnMount: false,
  );

  testWidgets('a compaction in an answer stands between the words before and '
      'after it, and opens to its summary as plain text', (tester) async {
    await show(
      tester,
      answer(
        _answer([
          _text('Tides first.'),
          _compaction('completed', '**Earlier**, in short.'),
          _text('Then the ferry.'),
        ]),
      ),
    );
    check(top(tester, 'Tides first.'))
        .isLessThan(top(tester, 'Context compacted'));
    check(top(tester, 'Context compacted'))
        .isLessThan(top(tester, 'Then the ferry.'));
    check(words('in short.').evaluate()).isEmpty();

    await tester.tap(find.text('Context compacted'));
    await tester.pump();
    check(find.text('**Earlier**, in short.').evaluate()).length.equals(1);

    await tester.tap(find.text('Context compacted'));
    await tester.pump();
    check(words('in short.').evaluate()).isEmpty();
  });

  testWidgets('a compaction says that it runs, and that it failed', (
    tester,
  ) async {
    await show(
      tester,
      answer(
        _answer([
          _text('Tides first.'),
          _compaction('in_progress'),
        ], streaming: true),
      ),
    );
    check(words('Compacting context…').evaluate()).isNotEmpty();

    await show(
      tester,
      answer(
        _answer([
          _text('Tides first.'),
          _compaction('failed'),
          _text('Then the ferry.'),
        ]),
      ),
    );
    check(words('Compacting context…').evaluate()).isEmpty();
    check(words('Context compaction failed').evaluate()).isNotEmpty();
  });

  testWidgets('a line stays open when the one before it goes', (tester) async {
    final output = [
      _text('Tides first.'),
      _compaction('in_progress'),
      _compaction('completed', 'Earlier, in short.'),
    ];
    await show(tester, answer(_answer(output, streaming: true)));
    await tester.tap(find.text('Context compacted'));
    await tester.pump();
    check(words('in short.').evaluate()).isNotEmpty();

    // Finished: the one that never ended is hidden.
    await show(tester, answer(_answer(output)));
    check(words('Compacting context…').evaluate()).isEmpty();
    check(words('in short.').evaluate()).isNotEmpty();
  });

  testWidgets("another answer in its place has none of the last one's lines", (
    tester,
  ) async {
    await show(
      tester,
      answer(
        _answer([
          _text('Tides first.'),
          _compaction('completed', 'Earlier, in short.'),
        ], streaming: true),
      ),
    );
    check(words('Context compacted').evaluate()).isNotEmpty();

    await show(
      tester,
      answer(
        _answer([_text('Tides first.')], streaming: true, id: 'another'),
      ),
    );
    check(words('Tides first.').evaluate()).isNotEmpty();
    check(words('Context compacted').evaluate()).isEmpty();
  });

  testWidgets('a summary stays open as the server gives its answer another id', (
    tester,
  ) async {
    final output = [
      _text('Tides first.'),
      _compaction('completed', 'Earlier, in short.'),
    ];
    await show(tester, answer(_answer(output, id: 'local')));
    final messages = ProviderScope.containerOf(
      tester.element(find.byType(AssistantMessageWidget)),
    ).read(chatMessagesProvider.notifier)
      ..setMessages([_answer(output, id: 'local')]);
    await tester.tap(find.text('Context compacted'));
    await tester.pump();
    check(words('in short.').evaluate()).isNotEmpty();

    messages.renameMessage('local', 'server');
    await show(tester, answer(_answer(output, id: 'server')));
    check(words('in short.').evaluate()).isNotEmpty();
  });

  for (final role in ['user', 'assistant']) {
    testWidgets('the $role message the chat was compacted at stands under the '
        'line for it', (tester) async {
      final message = ChatMessage(
        id: 'checkpoint',
        role: role,
        content: 'When does it leave?',
        timestamp: DateTime.utc(2026, 12, 26),
        contextSummary: 'Tides, in short.',
      );
      await show(
        tester,
        role == 'user'
            ? UserMessageBubble(message: message, isUser: true)
            : answer(message),
      );
      check(top(tester, 'Context compacted'))
          .isLessThan(top(tester, 'When does it leave?'));
      await tester.tap(find.text('Context compacted'));
      await tester.pump();
      check(find.text('Tides, in short.').evaluate()).length.equals(1);
    });
  }
}
