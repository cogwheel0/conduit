import 'package:checks/checks.dart';
import 'package:conduit/features/channels/widgets/channel_message_content.dart';
import 'package:conduit/features/chat/widgets/server_written_rows.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart'
    show AdaptiveProgressIndicator;
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit/shared/widgets/web_embed_scope.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, kChatStorageKindMetadataKey;
import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/features/web_embed/web_embed_media_account.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart'
    show InAppWebViewPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart'
    show MaterialApp, Scaffold, SizedBox, Widget;

import '../../support/pages_of_height.dart';
import '../../support/rule_waits.dart';

/// The rule a server's admin sets for embedded pages, on the phones.
void main() {
  const rule = "script-src 'none'";
  final unable = find.textContaining("couldn't reach the server");

  late RuleWaits waits;
  setUp(() => waits = RuleWaits());

  Future<ProviderContainer> show(
    WidgetTester tester, {
    ChatStorageKind? keeper,
    String source = '<p>Tides</p>',
    String? transport,
    bool open = true,
    Widget? shown,
    bool reallyWaits = false,
  }) async {
    final container = ProviderContainer(
      overrides: [
        webEmbedServerRuleProvider.overrideWith((ref) => ref.watch(_rule)),
        if (reallyWaits) ...[
          isOnlineProvider.overrideWithValue(true),
          openWebUiAuthSessionEpochProvider.overrideWithValue('harbour'),
        ] else
          webEmbedServerRuleWaitProvider.overrideWithValue(waits),
        activeConversationProvider.overrideWith(() => _Open(keeper)),
        webEmbedMediaAccountProvider.overrideWithValue(null),
        primaryAccountKindProvider.overrideWith((ref) => ref.watch(_inCharge)),
        activeServerProvider.overrideWith(
          (ref) async => ServerConfig(
            id: ref.watch(_server),
            name: 'Harbour',
            url: 'https://chat.example.test',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body:
                shown ??
                AnswerEmbedScope(
                  message: _answer(transport),
                  child: WebContentEmbed(
                    source: source,
                    deferUntilExpanded: !open,
                    debugTreatAsSupported: true,
                  ),
                ),
          ),
        ),
      ),
    );
    for (var frame = 0; frame < 3; frame++) {
      await tester.pump();
    }
    return container;
  }

  testWidgets('a page only loads while the rule is asked for, and says that '
      'the server is away once that came to nothing', (tester) async {
    final webViews = _installPages();
    waits.unanswered = false;
    for (final (what, shown) in [
      ('a page', null),
      (
        'a chart',
        AnswerEmbedScope(
          message: _answer(null),
          child: const ConduitMarkdownWidget(
            data: '```html\n<canvas id="tides"></canvas>\n'
                '<script>new Chart(tides, {type: "bar"})</script>\n```',
          ),
        ),
      ),
    ]) {
      waits.unanswered = false;
      await show(tester, keeper: ChatStorageKind.openWebUi, shown: shown);
      check(because: what, waits.pages).equals(1);
      check(because: what, unable.evaluate()).isEmpty();
      check(
        because: what,
        find.byType(AdaptiveProgressIndicator).evaluate(),
      ).isNotEmpty();

      waits.unanswered = true;
      await tester.pump();
      await tester.pump();
      check(because: what, unable.evaluate()).isNotEmpty();
      check(
        because: what,
        find.byType(AdaptiveProgressIndicator).evaluate(),
      ).isEmpty();
      check(because: what, webViews.pages).isEmpty();
      await tester.pumpWidget(const SizedBox());
      check(because: what, waits.pages).equals(0);
    }
  });

  testWidgets('a page is not shown before the rule is known, then under it, '
      'and again under another', (tester) async {
    final webViews = _installPages();
    final container = await show(tester, keeper: ChatStorageKind.openWebUi);
    check(webViews.pages).isEmpty();
    check(unable.evaluate()).isNotEmpty();
    check(waits.pages).equals(1);

    container.read(_rule.notifier).set(rule);
    await tester.pump();
    await tester.pump();
    await tester.pump();
    check(unable.evaluate()).isEmpty();
    check(waits.pages).equals(0);
    check(webViews.pages.single.document)
        .isNotNull()
        .contains('script-src &amp;#39;none&amp;#39;');

    container.read(_rule.notifier).set('');
    await tester.pump();
    await tester.pump();
    await tester.pump();
    check(webViews.pages).length.equals(2);
    check(webViews.pages.last.document)
        .isNotNull()
        .not((it) => it.contains('Content-Security-Policy'));
  });

  for (final (next, server, kind) in [
    ("another account's server", 'quay', PrimaryAccountKind.openWebUi),
    ('LibreChat', 'harbour', PrimaryAccountKind.libreChat),
  ]) {
    testWidgets('a page still on screen as $next takes over is not under that '
        "one's rule, and goes, waiting for nothing", (tester) async {
      final webViews = _installPages();
      final container = await show(
        tester,
        keeper: ChatStorageKind.openWebUi,
        open: false,
        reallyWaits: true,
      );
      container.read(_rule.notifier).set(rule);
      await tester.pump();
      await tester.tap(find.text('Open Preview'));
      for (var frame = 0; frame < 3; frame++) {
        await tester.pump();
      }
      check(webViews.pages).length.equals(1);
      check(find.byKey(pageOfHeightKey).evaluate()).isNotEmpty();

      container.read(_server.notifier).set(server);
      container.read(_inCharge.notifier).set(kind);
      container.read(_rule.notifier).set('');
      for (var frame = 0; frame < 3; frame++) {
        await tester.pump();
      }
      check(find.byKey(pageOfHeightKey).evaluate()).isEmpty();
      check(webViews.pages).length.equals(1);
      check(unable.evaluate()).isNotEmpty();
      check(find.byType(AdaptiveProgressIndicator).evaluate()).isEmpty();
    });
  }

  for (final (what, shown) in [
    ("a channel's message", const ChannelMessageContent(content: 'Tides')),
    (
      'a report the server wrote',
      const ServerWrittenRows(
        rows: [
          ServerWrittenRow(
            kind: ServerWrittenKind.subagent,
            title: 'Harbour',
            body: 'Tides',
          ),
        ],
      ),
    ),
  ]) {
    testWidgets("the rule holds: $what, whatever chat is open", (tester) async {
      await show(tester, keeper: ChatStorageKind.directLocal, shown: shown);
      if (shown is ServerWrittenRows) {
        await tester.tap(find.textContaining('Harbour'));
        await tester.pumpAndSettle();
      }
      final scope = WebEmbedServerScope.of(
        tester.element(find.byType(ConduitMarkdownWidget)),
      );
      check(scope).isNotNull()
        ..has((it) => it.underRule, 'underRule').isTrue()
        ..has((it) => it.server, 'server').equals('harbour')
        ..has((it) => it.playsMedia, 'playsMedia').isFalse();
    });
  }

  for (final (what, keeper, transport, source, under) in [
    (
      "a temporary chat of the server's, answered last by this device",
      null,
      null,
      '<p>Tides</p>',
      true,
    ),
    (
      'a connection of this device answered in an Open WebUI chat',
      ChatStorageKind.openWebUi,
      'direct',
      '<p>Tides</p>',
      true,
    ),
    (
      'a chat kept on this device',
      ChatStorageKind.directLocal,
      'direct',
      '<p>Tides</p>',
      false,
    ),
    (
      'a page at an address',
      ChatStorageKind.openWebUi,
      null,
      'https://example.com/cam',
      false,
    ),
  ]) {
    testWidgets('the rule ${under ? 'holds' : 'has no say'}: $what', (
      tester,
    ) async {
      final webViews = _installPages();
      await show(tester, keeper: keeper, transport: transport, source: source);
      check(webViews.pages.isEmpty).equals(under);
    });
  }
}

final _inCharge = NotifierProvider<_InCharge, PrimaryAccountKind>(
  _InCharge.new,
);

class _InCharge extends Notifier<PrimaryAccountKind> {
  @override
  PrimaryAccountKind build() => PrimaryAccountKind.openWebUi;
  void set(PrimaryAccountKind kind) => state = kind;
}

final _server = NotifierProvider<_Server, String>(_Server.new);

class _Server extends Notifier<String> {
  @override
  String build() => 'harbour';
  void set(String id) => state = id;
}

final _rule = NotifierProvider<_Rule, String?>(_Rule.new);

class _Rule extends Notifier<String?> {
  @override
  String? build() => null;
  void set(String? rule) => state = rule;
}

ChatMessage _answer(String? transport) => ChatMessage(
  id: 'answer',
  role: 'assistant',
  content: '',
  timestamp: DateTime.utc(2026),
  metadata: {'transport': ?transport},
);

class _Open extends ActiveConversationNotifier {
  _Open(this._keeper);

  /// Where the chat is kept: nowhere, for a temporary one.
  final ChatStorageKind? _keeper;

  @override
  Conversation? build() => Conversation(
    id: _keeper == null ? 'local:tides' : 'tides',
    title: 'Tides',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    messages: [_answer(null), if (_keeper == null) _answer('direct')],
    metadata: _keeper == null
        ? const {'backend': 'direct'}
        : {kChatStorageKindMetadataKey: _keeper.name},
  );
}

/// Plays the web view plugin until the test is over.
PagesOfHeight _installPages() {
  final webViews = PagesOfHeight();
  final previous = InAppWebViewPlatform.instance;
  InAppWebViewPlatform.instance = webViews;
  addTearDown(() {
    if (previous != null) InAppWebViewPlatform.instance = previous;
  });
  return webViews;
}
