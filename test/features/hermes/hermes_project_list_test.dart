import 'package:checks/checks.dart';
import 'package:conduit/features/hermes/widgets/hermes_session_tile.dart';
import 'package:conduit/features/hermes/widgets/hermes_sessions_tab.dart';
import 'package:conduit/features/navigation/widgets/conversation_tile.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_project.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Where Hermes says that the chats are, with the switch on.
class _Places extends HermesProjects {
  _Places(this.places, {this.old = false});

  final HermesProjectPlaces places;
  final bool old;

  @override
  HermesProjectsState build() =>
      !ref.watch(appSettingsProvider.select((s) => s.hermesGroupByProject))
      ? const HermesProjectsState()
      : old
      ? const HermesProjectsState(tooOld: true)
      : HermesProjectsState(places: places);
}

class _Chats extends HermesSessionsController {
  _Chats(this.chats);

  final List<HermesSessionSummary> chats;

  @override
  Future<List<HermesSessionSummary>> build() async => hermesReadFrom(
    ref.watch(hermesApiServiceProvider)!,
    chats,
  );
}

HermesSessionSummary _chat(String title, {bool? unread, bool pinned = false}) =>
    HermesSessionSummary(
      id: title.toLowerCase().replaceAll(' ', '-'),
      title: title,
      unread: unread,
      pinned: pinned,
    );

void main() {
  final l10n = AppLocalizationsEn();
  const harbour = HermesProject(id: 'p1', name: 'Harbour', color: '#3b82f6');
  const garden = HermesProject(id: '/srv/garden', name: 'garden');

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
  });

  Future<ProviderContainer> pump(
    WidgetTester tester,
    List<HermesSessionSummary> chats,
    HermesProjectPlaces places, {
    bool on = true,
    bool old = false,
    TextScaler scale = TextScaler.noScaling,
  }) async {
    final service = HermesDesktopApiService(
      config: const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        connectionId: 'conn-1',
        mode: HermesBackendMode.desktopGateway,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(service),
        hermesSessionsProvider.overrideWith(() => _Chats(chats)),
        hermesArchivedSessionsProvider.overrideWith(
          (ref) async => hermesReadFrom(service, <HermesSessionSummary>[]),
        ),
        hermesProjectsProvider.overrideWith(() => _Places(places, old: old)),
        hermesBotsProvider.overrideWith((ref) async => const <HermesBot>[]),
        hermesRoomCapabilitiesProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(service.close);
    addTearDown(container.dispose);
    if (on) {
      await container
          .read(appSettingsProvider.notifier)
          .setHermesGroupByProject(true);
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: scale),
              child: const Scaffold(body: HermesSessionsTab()),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  /// What stands in the list, from top to bottom, of [titles].
  List<String> order(WidgetTester tester, List<String> titles) {
    final found = [
      for (final title in titles)
        if (find.text(title).evaluate().isNotEmpty)
          (title, tester.getTopLeft(find.text(title).first).dy),
    ]..sort((a, b) => a.$2.compareTo(b.$2));
    return [for (final (title, _) in found) title];
  }

  final chats = [
    _chat('Packing list', pinned: true),
    _chat('Just begun'),
    _chat('Ferry times', unread: true),
    _chat('Seed order', unread: false),
    _chat('Map colours', unread: false),
    _chat('Neap tide', unread: false),
  ];
  final HermesProjectPlaces places = {
    'packing-list': harbour,
    'ferry-times': harbour,
    'map-colours': harbour,
    'seed-order': garden,
    'neap-tide': null,
  };
  final all = [
    l10n.pinned,
    l10n.hermesConversationsTitle,
    for (final chat in chats) chat.title,
    'Harbour',
    'garden',
    l10n.hermesNoProject,
  ];

  testWidgets('the chats stand under their projects, one without a place above '
      'them, and the pinned ones where they were', (tester) async {
    await pump(tester, chats, places);
    check(order(tester, all)).deepEquals([
      l10n.pinned,
      'Packing list',
      l10n.hermesConversationsTitle,
      'Just begun',
      'Harbour',
      'Ferry times',
      'Map colours',
      'garden',
      'Seed order',
      l10n.hermesNoProject,
      'Neap tide',
    ]);
  });

  testWidgets('a closed project shows that something in it is unread, and is '
      'closed at the next start, too', (tester) async {
    final spoken = tester.ensureSemantics();
    try {
      await pump(tester, chats, places);
      check(find.byType(SidebarUnreadDot).evaluate()).length.equals(1);
      check(find.bySemanticsLabel('Harbour, 2').evaluate()).length.equals(1);
      await tester.tap(find.text('Harbour'));
      await tester.tap(find.text('garden'));
      await tester.pumpAndSettle();
      for (var start = 0; start < 2; start++) {
        check(order(tester, all)).deepEquals([
          l10n.pinned,
          'Packing list',
          l10n.hermesConversationsTitle,
          'Just begun',
          'Harbour',
          'garden',
          l10n.hermesNoProject,
          'Neap tide',
        ]);
        final dot = find.byType(SidebarUnreadDot);
        check(dot.evaluate()).length.equals(1);
        check(tester.getCenter(dot).dy)
            .isCloseTo(tester.getCenter(find.text('Harbour')).dy, 2);
        await tester.pumpWidget(const SizedBox.shrink());
        await pump(tester, chats, places);
      }
      final heading = find.semantics.byLabel(
        'Harbour, 2, ${l10n.chatUnreadState}',
      );
      check(heading.evaluate()).length.equals(1);
      tester.semantics.tap(heading);
      await tester.pumpAndSettle();
      check(find.text('Ferry times').evaluate()).isNotEmpty();
    } finally {
      spoken.dispose();
    }
  });

  testWidgets('a closed project has no dot for a chat whose own row has none', (
    tester,
  ) async {
    final container = await pump(tester, chats, places);
    await tester.tap(find.text('Harbour'));
    await tester.pumpAndSettle();
    final dot = find.byType(SidebarUnreadDot);
    check(dot.evaluate()).length.equals(1);

    final now = DateTime(2026);
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'local:hermes_ferry-times',
            title: 'Ferry times',
            createdAt: now,
            updatedAt: now,
          ),
        );
    await tester.pumpAndSettle();
    // It opened for the chat, and is closed over it.
    check(find.text('Ferry times').evaluate()).isNotEmpty();
    await tester.tap(find.text('Harbour'));
    await tester.pumpAndSettle();
    check(find.text('Ferry times').evaluate()).isEmpty();
    check(dot.evaluate()).isEmpty();
  });

  testWidgets('the menu over the chats switches it on and off', (tester) async {
    final container = await pump(tester, chats, places, on: false);
    check(find.text('Harbour').evaluate()).isEmpty();
    for (final on in [true, false]) {
      await tester.tap(find.byKey(const ValueKey('hermes-sessions-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.hermesGroupByProject));
      await tester.pumpAndSettle();
      check(container.read(appSettingsProvider).hermesGroupByProject)
          .equals(on);
      check(find.text('Harbour').evaluate().isNotEmpty).equals(on);
    }
  });

  testWidgets('a gateway that is too old says so, over the chats as they were',
      (tester) async {
    await pump(tester, chats, places, old: true);
    check(find.text(l10n.hermesProjectsTooOld).evaluate()).isNotEmpty();
    check(order(tester, all)).deepEquals([
      l10n.pinned,
      'Packing list',
      l10n.hermesConversationsTitle,
      for (final chat in chats.skip(1)) chat.title,
    ]);
  });

  testWidgets('of sixty projects, those on the screen are made', (tester) async {
    final many = [for (var i = 0; i < 100; i++) _chat('Chat $i')];
    await pump(tester, many, {
      for (final (index, chat) in many.indexed)
        chat.id: HermesProject(id: 'p${index % 60}', name: 'Repo ${index % 60}'),
    });
    check(find.byType(HermesSessionTile, skipOffstage: false).evaluate())
        .has((it) => it.length, 'chats made')
        .isLessThan(30);
  });

  testWidgets('a long name is cut, at the largest text, too', (tester) async {
    tester.view.physicalSize = const Size(320 * 3, 700 * 3);
    addTearDown(tester.view.reset);
    await pump(
      tester,
      [_chat('Ferry times', unread: true)],
      {
        'ferry-times': HermesProject(
          id: 'p1',
          name: 'The harbour site with its many maps ' * 4,
          color: '#3b82f6',
        ),
      },
      scale: const TextScaler.linear(3),
    );
    check(tester.takeException()).isNull();
  });
}
