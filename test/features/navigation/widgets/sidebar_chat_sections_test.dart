import 'package:clock/clock.dart';
import 'package:conduit/features/navigation/widgets/conversation_tile.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'sidebar_page_test_support.dart';

Conversation _chat(
  String id,
  DateTime updatedAt, {
  bool pinned = false,
  String? folderId,
}) => Conversation(
  id: id,
  title: id,
  createdAt: updatedAt,
  updatedAt: updatedAt,
  lastReadAt: updatedAt,
  pinned: pinned,
  folderId: folderId,
  messages: const [],
);

final _noon = DateTime(2026, 11, 8, 12);

Finder _section(String key) =>
    find.byKey(ValueKey<String>('chats-section-$key'));

void main() {
  final l10n = AppLocalizationsEn();

  testWidgets('lists the other chats under date headers, newest first, only '
      'those with chats, and without dates on the rows', (tester) async {
    await withClock(Clock.fixed(_noon), () async {
      await tester.pumpWidget(
        sidebarTestBuildHarness(
          controllers: SidebarTestSidebarHarnessControllers(),
          slidingSidebarEnabled: false,
          conversations: [
            _chat('Fresh chat', DateTime(2026, 11, 8, 9)),
            _chat('Morning chat', DateTime(2026, 11, 8, 7)),
            _chat('Last week chat', DateTime(2026, 11, 4, 18)),
            _chat('Old chat', DateTime(2026, 9, 20, 18)),
          ],
        ),
      );
      await tester.pumpAndSettle();
    });

    final expectedOrder = [
      _section('today'),
      find.text('Fresh chat'),
      find.text('Morning chat'),
      _section('previous7Days'),
      find.text('Last week chat'),
      _section('2026-09'),
      find.text('Old chat'),
    ];
    for (final finder in expectedOrder) {
      expect(finder, findsOneWidget, reason: '$finder');
    }
    for (var i = 1; i < expectedOrder.length; i++) {
      expect(
        tester.getTopLeft(expectedOrder[i]).dy,
        greaterThan(tester.getTopLeft(expectedOrder[i - 1]).dy),
        reason: '${expectedOrder[i]} below ${expectedOrder[i - 1]}',
      );
    }
    for (final empty in ['yesterday', 'previous30Days']) {
      expect(_section(empty), findsNothing, reason: empty);
    }
    expect(find.text(l10n.recent), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('conversation-updated-stamp')),
      findsNothing,
    );
  });

  testWidgets('a Today chat moves to Yesterday at midnight, and on coming '
      'back to the app on a later day', (tester) async {
    var now = DateTime(2026, 11, 8, 23, 50);
    await withClock(Clock(() => now), () async {
      await tester.pumpWidget(
        sidebarTestBuildHarness(
          controllers: SidebarTestSidebarHarnessControllers(),
          slidingSidebarEnabled: false,
          conversations: [_chat('Late chat', DateTime(2026, 11, 8, 23, 40))],
        ),
      );
      await tester.pumpAndSettle();
      expect(_section('today'), findsOneWidget);

      now = DateTime(2026, 11, 9, 0, 5);
      await tester.pump(const Duration(minutes: 15));
      expect(_section('today'), findsNothing);
      expect(_section('yesterday'), findsOneWidget);

      // Back after two days away, before the next midnight's timer is due.
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      now = DateTime(2026, 11, 11, 8);
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      expect(_section('yesterday'), findsNothing);
      expect(_section('previous7Days'), findsOneWidget);
      expect(find.text('Late chat'), findsOneWidget);
    });
  });

  testWidgets('section titles and chat titles start on the row content edge', (
    tester,
  ) async {
    await withClock(Clock.fixed(_noon), () async {
      await tester.pumpWidget(
        sidebarTestBuildHarness(
          controllers: SidebarTestSidebarHarnessControllers(),
          slidingSidebarEnabled: false,
          conversations: [
            _chat('Pinned chat', _noon, pinned: true),
            _chat('Recent chat', _noon),
          ],
        ),
      );
      await tester.pumpAndSettle();
    });

    for (final text in [l10n.pinned, l10n.today, 'Pinned chat', 'Recent chat']) {
      expect(
        tester.getTopLeft(find.text(text)).dx,
        kSidebarRowContentInset,
        reason: text,
      );
    }
  });

  testWidgets('pinned rows drop the pin glyph and the header collapses them', (
    tester,
  ) async {
    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        conversations: [_chat('Pinned chat', DateTime.now(), pinned: true)],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Pinned chat'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('conversation-pinned-indicator')),
      findsNothing,
    );

    await tester.tap(find.text(l10n.pinned));
    await tester.pumpAndSettle();
    expect(find.text('Pinned chat'), findsNothing);
    expect(find.text(l10n.pinned), findsOneWidget);
  });

  testWidgets('with no folders the Folders header still offers New Folder', (
    tester,
  ) async {
    await withClock(Clock.fixed(_noon), () async {
      await tester.pumpWidget(
        sidebarTestBuildHarness(
          controllers: SidebarTestSidebarHarnessControllers(),
          conversations: [_chat('Loose chat', _noon)],
        ),
      );
      await tester.pumpAndSettle();
    });

    expect(find.text('Loose chat'), findsOneWidget);
    expect(find.text(l10n.folders), findsOneWidget);
    expect(find.bySemanticsLabel(l10n.newFolder), findsOneWidget);
    // Nothing to collapse yet, so no chevron, but the title keeps its
    // column and starts where the other section titles do.
    expect(
      find.byKey(const ValueKey<String>('folders-section-chevron')),
      findsNothing,
    );
    expect(
      tester.getTopLeft(find.text(l10n.folders)).dx,
      tester.getTopLeft(find.text(l10n.today)).dx,
    );
  });

  testWidgets('a Folders group with folders offers New Folder', (tester) async {
    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        conversations: [_chat('Loose chat', DateTime.now())],
        folders: const [Folder(id: 'trips', name: 'Trips')],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(l10n.folders), findsOneWidget);
    expect(find.bySemanticsLabel(l10n.newFolder), findsOneWidget);
    expect(find.text('Trips'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('folders-section-chevron')),
      findsOneWidget,
    );
  });

  testWidgets('the tabbed sidebar has no Chats title over its list', (
    tester,
  ) async {
    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        slidingSidebarEnabled: false,
        conversations: [_chat('Titled chat', DateTime.now())],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Titled chat'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('chats-large-title')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('sidebar-collapsed-title')),
      findsNothing,
    );
  });

  testWidgets('a folder whose only listed chat is pinned still shows its '
      'other chats', (tester) async {
    await tester.pumpWidget(
      sidebarTestBuildHarness(
        controllers: SidebarTestSidebarHarnessControllers(),
        conversations: [
          _chat('Kite plans', DateTime.now(), pinned: true, folderId: 'trips'),
        ],
        folders: const [
          Folder(
            id: 'trips',
            name: 'Trips',
            isExpanded: true,
            conversationIds: ['Kite plans', 'not-on-this-page'],
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    // Under Pinned and in its folder, and the folder's other chat (not on
    // the loaded page) as its stand-in row.
    expect(find.text('Kite plans'), findsNWidgets(2));
    expect(find.text('New Chat'), findsOneWidget);
  });
}
