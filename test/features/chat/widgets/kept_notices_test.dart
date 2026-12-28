import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/chat/services/chat_refusal_notices.dart';
import 'package:conduit/features/chat/widgets/temporary_chat_refused_notice.dart';
import 'package:conduit/features/notes/utils/note_delete_refused.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/shared/services/flutter_ui_requests.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Open extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// The app's own notices, through its port and its notice functions, while
/// Settings lies over the app on the iPhone.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final en = AppLocalizationsEn();
  final bridge = NativeSheetBridge.instance;
  late ProviderContainer container;
  late Object owner;
  late BuildContext page;

  Future<void> start(WidgetTester tester, {bool settings = true}) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    bridge.debugSettingsSheetOpen = settings;
    addTearDown(() => bridge.debugSettingsSheetOpen = false);
    owner = 'account-a';
    container = ProviderContainer(
      overrides: [
        chatRefusalOwnerProvider.overrideWith((ref) => owner),
        activeConversationProvider.overrideWith(_Open.new),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const Scaffold(body: SizedBox.expand()),
        ),
      ),
    );
    page = tester.element(find.byType(SizedBox).first);
  }

  Future<void> close(WidgetTester tester) async {
    bridge.onDismissed();
    await tester.pump();
  }

  Future<void> next(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
  }

  void openChat(String id) => container
      .read(activeConversationProvider.notifier)
      .set(
        Conversation(
          id: id,
          title: 'Herons',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      );

  final notSent = en.temporaryChatNotAllowed;
  final lost = en.chatGoneFromServer('Herons');
  final kept = en.noteDeleteRefused('Tide log');

  for (final (what, meanwhile, said)
      in <(String, void Function(), List<String>)>[
        ('nothing happened', () {}, [notSent, lost, kept]),
        ('another chat was opened', () => openChat('chat-2'), [lost, kept]),
        (
          'another account is in use',
          () {
            owner = 'account-b';
            container.invalidate(chatRefusalOwnerProvider);
          },
          [],
        ),
      ]) {
    testWidgets(
      'are said in their order once Settings has closed, when $what',
      (tester) async {
        await start(tester);
        Object inUse() => container.read(chatRefusalOwnerProvider);
        showTemporaryChatRefused(
          page,
          const TemporaryChatNotAllowedException(),
        );
        final refusals = ChatRefusalNotices(
          requests: const FlutterUiRequests(),
          owner: inUse,
        );
        addTearDown(refusals.dispose);
        refusals.add(ChatRefusal.gone, 'Herons');
        await tester.pump(const Duration(seconds: 3));
        final asked = inUse();
        showNoteDeleteRefused(
          const FlutterUiRequests(),
          'Tide log',
          whileMeant: () => inUse() == asked,
        );
        await next(tester);
        for (final sentence in [notSent, lost, kept]) {
          expect(find.text(sentence), findsNothing);
        }

        meanwhile();
        await close(tester);
        for (final sentence in said) {
          expect(find.text(sentence), findsOneWidget);
          await next(tester);
        }
        for (final sentence in [notSent, lost, kept]) {
          expect(find.text(sentence), findsNothing);
        }
      },
    );
  }

  testWidgets("a tool's words take four lines at most, the app's own all they "
      'need', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(320, 568);
    addTearDown(tester.view.reset);
    await start(tester, settings: false);
    final words = 'Herons ${'wade slowly at dusk ' * 20}';
    for (final foreign in [true, false]) {
      const FlutterUiRequests().notify(
        UiNoticeLevel.info,
        words,
        foreignWords: foreign,
      );
      await tester.pump();
      final said = find.textContaining('Herons');
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: said, matching: find.byType(RichText)),
      );
      final lines =
          paragraph.size.height /
          paragraph.getFullHeightForCaret(const TextPosition(offset: 0));
      expect(lines, foreign ? closeTo(4, 0.5) : greaterThan(8));
      expect(tester.widget<Text>(said).data, foreign ? endsWith('…') : words);
      await next(tester);
    }
  });
}
