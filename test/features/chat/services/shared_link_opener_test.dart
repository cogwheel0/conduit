import 'dart:async';

import 'package:conduit/features/chat/services/shared_link_opener.dart';
import 'package:conduit/features/chat/widgets/shared_link_notice.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatLink;
import 'package:conduit_core/models/conversation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

/// Answers each link with the next of [openings].
class _Selection extends ConversationSelection {
  _Selection(this.openings);

  final List<SharedLinkOpening> openings;
  final asked = <String>[];

  @override
  Future<SharedLinkOpening> selectLink(ChatLink link) async {
    asked.add('${link.url}');
    return openings.removeAt(0);
  }

  @override
  Future<SharedLinkOpening> selectById(String chatId) async {
    asked.add(chatId);
    return openings.removeAt(0);
  }
}

/// Answers once told to, or as soon as the opening is superseded.
class _Slow extends _Selection {
  _Slow() : super([]);

  final answer = Completer<SharedLinkOpening>();

  @override
  Future<SharedLinkOpening> selectLink(ChatLink link) => answer.future;

  @override
  void cancelShared() {
    if (!answer.isCompleted) answer.complete(SharedLinkOpening.canceled);
  }
}

const _link = 'https://home.example.invalid/s/share-1';
const _own = 'https://home.example.invalid/c/chat-1';

void main() {
  final l10n = AppLocalizationsEn();
  late _Selection selection;
  late BuildContext page;

  /// Null while it asks something.
  Future<bool?> open(
    WidgetTester tester,
    List<SharedLinkOpening> openings, {
    String link = _link,
  }) =>
      _pump(tester, selection = _Selection(openings), (context) {
        page = context;
      }).then((_) async {
        bool? handled;
        openTappedChatLink(
          page,
          link,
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
      await openTappedChatLink(
        page,
        'https://home.example.invalid/channels/c1',
        scope: 'test',
      ),
      isFalse,
    );
    expect(selection.asked, [_link]);
  });

  for (final (link, opening, words) in [
    (_own, SharedLinkOpening.unavailable, l10n.chatLinkUnavailable),
    (
      _own,
      SharedLinkOpening.offline,
      l10n.chatLinkNotOnDevice('home.example.invalid'),
    ),
    (_own, SharedLinkOpening.otherAccount, l10n.chatLinkOtherAccountTitle),
    (_link, SharedLinkOpening.otherAccount, l10n.sharedLinkOtherAccountTitle),
    (_link, SharedLinkOpening.unavailable, l10n.sharedLinkUnavailable),
    (
      _link,
      SharedLinkOpening.signedOut,
      l10n.answerErrorSignedOut('home.example.invalid'),
    ),
    (
      _link,
      SharedLinkOpening.offline,
      l10n.answerErrorUnreachable('home.example.invalid'),
    ),
  ]) {
    testWidgets('says why it does not open: ${opening.name} $link', (
      tester,
    ) async {
      expect(
        await open(tester, [opening], link: link),
        opening == SharedLinkOpening.otherAccount ? isNull : isTrue,
      );
      expect(find.text(words), findsOneWidget);
    });
  }

  for (final (meanwhile, pushed, page) in [
    ('/channel/c-1', false, '/channel/c-1'),
    ('/settings', true, '/settings'),
    ('/chat', false, '/chat'),
    (null, false, '/chat'),
  ]) {
    testWidgets('tapped in a note, with ${meanwhile ?? 'nothing'} opened '
        'before it answers, leaves $page on screen', (tester) async {
      final router = GoRouter(
        initialLocation: '/notes/n-1',
        routes: [
          for (final path in ['/chat', '/notes/:id', '/channel/:id'])
            GoRoute(path: path, builder: (_, _) => const SizedBox()),
          GoRoute(path: '/settings', builder: (_, _) => const SizedBox()),
        ],
      );
      addTearDown(router.dispose);
      NavigationService.attachRouter(router);
      addTearDown(NavigationService.detachRouter);
      late BuildContext tapped;
      final slow = _Slow();
      await _pump(tester, slow, (context) => tapped = context, router: router);
      await tester.pumpAndSettle();
      final opening = openTappedChatLink(tapped, _link, scope: 'test');
      if (meanwhile != null) {
        pushed ? unawaited(router.push(meanwhile)) : router.go(meanwhile);
        await tester.pumpAndSettle();
      }
      if (!slow.answer.isCompleted) {
        slow.answer.complete(SharedLinkOpening.opened);
      }
      expect(await opening, isTrue);
      await tester.pumpAndSettle();
      expect(NavigationService.topMatchedLocation, page);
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
  ValueChanged<BuildContext> onContext, {
  GoRouter? router,
}) => tester.pumpWidget(
  ProviderScope(
    overrides: [conversationSelectionProvider.overrideWith(() => selection)],
    child: router != null
        ? MaterialApp.router(
            routerConfig: router,
            builder: (context, child) {
              onContext(context);
              return child!;
            },
          )
        : MaterialApp(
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
