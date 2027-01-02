import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/hermes/widgets/hermes_shown_lines.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatMessagesNotifier, chatMessagesProvider;
import 'package:conduit_core/features/hermes/providers/hermes_is_here.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/hermes/services/hermes_tool_details.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/settings_service.dart'
    show streamingHapticsEnabledProvider;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _page = 'https://tides.example.com/today';
const _server = 'http://localhost:3000/tides';
const _file = '/srv/demo/tides.html';

class _Messages extends ChatMessagesNotifier {
  _Messages(this.messages);

  final List<ChatMessage> messages;

  @override
  List<ChatMessage> build() => messages;
}

class _Silent extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

ChatMessage _answer(
  String words,
  List<String> shown, {
  required bool ofHermes,
}) => ChatMessage(
  id: 'a1',
  role: 'assistant',
  content: words,
  timestamp: DateTime.utc(2026),
  metadata: {if (ofHermes) 'transport': kHermesTransport},
  statusHistory: [
    for (final url in shown)
      ChatStatusUpdate(
        action: 'hermes_tool_desktop_preview',
        description: 'desktop_preview',
        done: true,
        items: [
          hermesToolArgumentsItem({
            'action': 'open',
            'url': url,
            'label': 'Tide table',
          })!,
          hermesToolResultItem(
            HermesToolDetail.result,
            '{"success": true}',
            sensitiveValues: const [],
          )!,
        ],
      ),
  ],
);

void main() {
  Future<({List<String> opened, List<String> copied})> pump(
    WidgetTester tester, {
    required bool hermesIsHere,
    bool ofHermes = true,
  }) async {
    final opened = <String>[];
    final copied = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [hermesIsHereProvider.overrideWithValue(hermesIsHere)],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: HermesShownLines(
              onOpen: opened.add,
              message: _answer('', const [
                _page,
                _server,
                _file,
              ], ofHermes: ofHermes),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (opened: opened, copied: copied);
  }

  testWidgets('only a web page opens, on a tap, and each address is copied', (
    tester,
  ) async {
    final did = await pump(tester, hermesIsHere: false);
    check(did.opened).isEmpty();
    for (final target in [_page, _server, _file]) {
      await tester.tap(find.text(target));
    }
    check(did.opened).deepEquals([_page]);

    final l10n = AppLocalizations.of(
      tester.element(find.byType(HermesShownLines)),
    )!;
    final copy = find.byWidgetPredicate(
      (widget) => widget is ConduitIconButton && widget.tooltip == l10n.copy,
    );
    check(copy.evaluate()).length.equals(3);
    for (final at in [0, 1, 2]) {
      await tester.tap(copy.at(at));
    }
    await tester.pumpAndSettle(const Duration(seconds: 5));
    check(did.copied).deepEquals([_page, _server, _file]);
  });

  testWidgets('a server of a Hermes on this device opens', (tester) async {
    final did = await pump(tester, hermesIsHere: true);
    for (final target in [_page, _server, _file]) {
      await tester.tap(find.text(target));
    }
    check(did.opened).deepEquals([_page, _server]);
  });

  testWidgets('the address is read out before the words for it', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pump(tester, hermesIsHere: false);
    check(tester.getSemantics(find.text(_page)).label)
        .startsWith('$_page\nTide table');
    semantics.dispose();
  });

  testWidgets('an answer that isn\'t Hermes\'s says nothing of it', (
    tester,
  ) async {
    await pump(tester, hermesIsHere: false, ofHermes: false);
    check(find.byType(Text).evaluate()).isEmpty();
  });

  testWidgets('it stands under the whole answer', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(_Silent.new),
          streamingHapticsEnabledProvider.overrideWithValue(false),
          hermesIsHereProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AssistantMessageWidget(
              message: _answer('I opened the tide table.', const [
                _file,
              ], ofHermes: true),
              showFollowUps: false,
              animateOnMount: false,
              onCopy: () {},
              onRegenerate: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    final words = find.textContaining('I opened', findRichText: true).first;
    check(tester.getTopLeft(find.text(_file)).dy)
        .isGreaterThan(tester.getTopLeft(words).dy);
  });

  testWidgets('once the chat is opened again it stands under the words that '
      'Hermes stores after the tool', (tester) async {
    final tools = _answer('', const [_file], ofHermes: true);
    final words = tools.copyWith(
      id: 'a2',
      content: 'The tides are on the board.',
      statusHistory: const [],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hermesIsHereProvider.overrideWithValue(false),
          chatMessagesProvider.overrideWith(() => _Messages([tools, words])),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Column(
              children: [
                // As the page puts them together.
                for (final (message, ids) in [
                  (tools, const <String>[]),
                  (words, const ['a1', 'a2']),
                ])
                  HermesShownLines(
                    key: ValueKey(message.id),
                    message: message,
                    answerIds: ids,
                    onOpen: (_) {},
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Finder lineOf(String id) => find.descendant(
      of: find.byKey(ValueKey(id)),
      matching: find.text(_file),
    );
    check(lineOf('a1').evaluate()).isEmpty();
    check(lineOf('a2').evaluate()).length.equals(1);
  });
}
