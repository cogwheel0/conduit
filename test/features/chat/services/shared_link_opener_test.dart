import 'package:conduit/features/chat/services/shared_link_opener.dart';
import 'package:conduit/features/chat/widgets/shared_link_notice.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show SharedChatLink;
import 'package:conduit_core/models/conversation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Answers each link with the next of [openings].
class _Selection extends ConversationSelection {
  _Selection(this.openings);

  final List<SharedLinkOpening> openings;
  final asked = <String>[];

  @override
  Future<SharedLinkOpening> selectShared(SharedChatLink link) async {
    asked.add('${link.url}');
    return openings.removeAt(0);
  }
}

const _link = 'https://home.example.invalid/s/share-1';

void main() {
  final l10n = AppLocalizationsEn();
  late _Selection selection;
  late BuildContext page;

  Future<bool> open(WidgetTester tester, List<SharedLinkOpening> openings) =>
      _pump(tester, selection = _Selection(openings), (context) {
        page = context;
      }).then((_) async {
        late bool handled;
        openTappedSharedLink(
          page,
          _link,
          scope: 'test',
        ).then((value) => handled = value);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        return handled;
      });

  testWidgets('any link but a shared chat\'s, and one no account is on, is '
      'left to the caller', (tester) async {
    expect(await open(tester, [SharedLinkOpening.noAccount]), isFalse);
    expect(
      await openTappedSharedLink(
        page,
        'https://home.example.invalid/channels/c1',
        scope: 'test',
      ),
      isFalse,
    );
    expect(selection.asked, [_link]);
  });

  for (final (opening, words) in [
    (SharedLinkOpening.unavailable, l10n.sharedLinkUnavailable),
    (
      SharedLinkOpening.signedOut,
      l10n.answerErrorSignedOut('home.example.invalid'),
    ),
    (
      SharedLinkOpening.offline,
      l10n.answerErrorUnreachable('home.example.invalid'),
    ),
  ]) {
    testWidgets('says why it does not open: ${opening.name}', (tester) async {
      expect(await open(tester, [opening]), isTrue);
      expect(find.text(words), findsOneWidget);
    });
  }

  test('the notice says who shared it, and that one\'s own is a copy', () {
    Conversation chat({String? owner, String? name}) => Conversation(
      id: 'shared:share-1',
      title: 'Kite repairs',
      userId: owner,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      metadata: {'openwebui_shared_link_owner': ?name},
    );
    String notice(Conversation chat) =>
        sharedLinkNoticeText(l10n, chat, 'riley');
    expect(
      notice(chat(owner: 'avery', name: 'Avery')),
      l10n.sharedChatFrom('Avery'),
    );
    expect(notice(chat(owner: 'avery')), l10n.readOnlySharedChat);
    expect(notice(chat(owner: 'riley', name: 'Riley')), l10n.sharedChatIsYours);
  });
}

Future<void> _pump(
  WidgetTester tester,
  _Selection selection,
  ValueChanged<BuildContext> onContext,
) => tester.pumpWidget(
  ProviderScope(
    overrides: [conversationSelectionProvider.overrideWith(() => selection)],
    child: MaterialApp(
      theme: AppTheme.light(TweakcnThemes.conduit),
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: Builder(
          builder: (context) {
            onContext(context);
            return const SizedBox.expand();
          },
        ),
      ),
    ),
  ),
);
