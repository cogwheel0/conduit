import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_context_usage.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_context_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show DatabaseConnection, driftRuntimeOptions;
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final _en = AppLocalizationsEn();

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const <Conversation>[];
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'model-1', name: 'Model 1'),
  ];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const <Folder>[];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[];
}

class _SelectedModel extends SelectedModel {
  @override
  Model? build() => const Model(id: 'model-1', name: 'Model 1');
}

class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const <ChatMessage>[];
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

Conversation _hermesChat() => markNativeHermesConversation(
  Conversation(
    id: 'local:hermes_stored-1',
    title: 'Synthetic picnic',
    createdAt: DateTime.utc(2026, 11, 7),
    updatedAt: DateTime.utc(2026, 11, 7),
    metadata: const {'backend': 'hermes', 'hermesSessionId': 'stored-1'},
  ),
);

/// The session list, recording each change asked of it.
class _Sessions extends HermesSessionsController {
  _Sessions(this.list, this.calls);

  final List<HermesSessionSummary> list;
  final List<String> calls;

  @override
  Future<List<HermesSessionSummary>> build() async => list;

  @override
  Future<void> setPinned(HermesSessionSummary session, bool pinned) async =>
      calls.add('setPinned ${session.id} $pinned');

  @override
  Future<void> setArchived(HermesSessionSummary session, bool archived) async =>
      calls.add('setArchived ${session.id} $archived');

  @override
  Future<bool> setUnread(
    HermesSessionSummary session,
    bool unread, {
    Future<List<DeliveredNotification>>? shown,
    int? asOf,
    bool automatic = false,
  }) async {
    calls.add('setUnread ${session.id} $unread');
    return true;
  }

  @override
  Future<void> rename(String id, String title) async =>
      calls.add('rename $id $title');

  @override
  Future<bool> delete(String id, {void Function()? onAsked}) async {
    calls.add('delete $id');
    return true;
  }
}

/// A Hermes server that lists archived sessions and keeps each change, for
/// the real session list.
final class _Server extends HermesApiService {
  _Server(this.rows)
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'synthetic-key',
        ),
      );

  final Map<String, Map<String, dynamic>> rows;

  /// While set, no list can be read, or not the archived one.
  bool gone = false;
  bool archivedGone = false;

  List<Map<String, dynamic>> _list({required bool archived}) =>
      gone || archived && archivedGone
      ? throw StateError('gone')
      : [
          for (final row in rows.values)
            if ((row['archived'] == true) == archived) row,
        ];

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => _list(archived: false);

  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() async =>
      _list(archived: true);

  @override
  Future<Map<String, dynamic>?> getSession(String id) async => rows[id];

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async {
    rows[id] = {
      ...?rows[id],
      'pinned': ?pinned,
      'archived': ?archived,
      'hidden': ?hidden,
      'unread': ?unread,
    };
  }

  @override
  Future<void> renameSession(String id, String title) async {
    rows[id] = {...?rows[id], 'title': title};
  }

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async {
    rows.remove(id);
  }
}

_Server _archivedUnreadServer() => _Server({
  'stored-1': {
    'id': 'stored-1',
    'title': 'Synthetic picnic',
    'archived': true,
    'unread': true,
  },
});

HermesSessionSummary _session({
  bool pinned = false,
  bool archived = false,
  bool? unread = true,
}) => HermesSessionSummary(
  id: 'stored-1',
  title: 'Synthetic picnic',
  pinned: pinned,
  archived: archived,
  unread: unread,
);

void main() {
  late bool previousWarning;
  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning;
  });

  late AppDatabase db;
  setUp(
    () => db = AppDatabase(
      DatabaseConnection(
        NativeDatabase.memory(),
        closeStreamsSynchronously: true,
      ),
    ),
  );
  tearDown(() => db.close());

  /// The chat page on the Hermes chat of [session], and the calls made of
  /// its session list; with [server], the real session lists over it.
  Future<(ProviderContainer, List<String>)> mountPage(
    WidgetTester tester,
    HermesSessionSummary session, {
    _Server? server,
  }) async {
    final rest =
        server ??
        HermesApiService(
          config: const HermesConfig(
            enabled: true,
            baseUrl: 'https://hermes.example',
            apiKey: 'synthetic-key',
          ),
        );
    addTearDown(rest.close);
    final calls = <String>[];
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        appSettingsProvider.overrideWith(_Settings.new),
        apiServiceProvider.overrideWithValue(null),
        isAuthenticatedProvider2.overrideWithValue(false),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWith(_SelectedModel.new),
        activeConversationProvider.overrideWith(() => _Active(_hermesChat())),
        chatMessagesProvider.overrideWith(_Messages.new),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        isChatStreamingProvider.overrideWith((ref) => false),
        conversationsProvider.overrideWith(_Conversations.new),
        modelsProvider.overrideWith(_Models.new),
        foldersProvider.overrideWith(_Folders.new),
        toolsListProvider.overrideWith(_Tools.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        userPermissionsProvider.overrideWith((ref) async => const {}),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => Object()),
        hermesApiServiceProvider.overrideWithValue(rest),
        hermesContextReportProvider.overrideWith(
          (ref, key) async => const HermesContextReport(
            totals: HermesTokenTotals(input: 900, output: 300),
          ),
        ),
        if (server == null) ...[
          hermesSessionsProvider.overrideWith(
            () => _Sessions(session.archived ? const [] : [session], calls),
          ),
          hermesArchivedSessionsProvider.overrideWith(
            (ref) async => session.archived ? [session] : const [],
          ),
        ],
      ],
    );
    addTearDown(container.dispose);
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });
    await container.read(userPermissionsProvider.future);
    await container.read(hermesSessionsProvider.future);
    await container
        .read(hermesArchivedSessionsProvider.future)
        .then<void>((_) {}, onError: (_) {});
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChatPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (container, calls);
  }

  Future<void> openOverflow(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
  }

  // The shared cases' Hermes states (`chat_page/more_items.json`): what the
  // open session's More offers of its own.
  final states = <String, (HermesSessionSummary, List<String>, List<String>)>{
    'unread': (
      _session(),
      [_en.pin, _en.archive, _en.markAsRead, _en.rename, _en.delete],
      [_en.unpin, _en.unarchive, _en.markAsUnread],
    ),
    'read': (
      _session(unread: false),
      [_en.pin, _en.archive, _en.markAsUnread, _en.rename, _en.delete],
      [_en.markAsRead],
    ),
    'no read tracking': (
      _session(unread: null),
      [_en.pin, _en.archive, _en.rename, _en.delete],
      [_en.markAsRead, _en.markAsUnread],
    ),
    'pinned': (
      _session(pinned: true, unread: false),
      [_en.unpin, _en.archive, _en.markAsUnread, _en.rename, _en.delete],
      [_en.pin],
    ),
    'archived': (
      _session(archived: true),
      [_en.unarchive, _en.markAsRead, _en.rename, _en.delete],
      [_en.pin, _en.unpin, _en.archive],
    ),
  };
  for (final MapEntry(key: name, value: (session, offered, absent))
      in states.entries) {
    testWidgets('a $name Hermes chat offers its session commands in More', (
      tester,
    ) async {
      await mountPage(tester, session);
      await openOverflow(tester);
      for (final label in offered) {
        expect(find.text(label), findsOneWidget, reason: '$name: $label');
      }
      for (final label in absent) {
        expect(find.text(label), findsNothing, reason: '$name: $label');
      }
    });
  }

  final picks = <String, (HermesSessionSummary, String, String)>{
    'Pin': (_session(), _en.pin, 'setPinned stored-1 true'),
    'Unpin': (_session(pinned: true), _en.unpin, 'setPinned stored-1 false'),
    'Archive': (_session(), _en.archive, 'setArchived stored-1 true'),
    'Unarchive': (
      _session(archived: true),
      _en.unarchive,
      'setArchived stored-1 false',
    ),
    'Mark as Read': (_session(), _en.markAsRead, 'setUnread stored-1 false'),
    'Mark as Unread': (
      _session(unread: false),
      _en.markAsUnread,
      'setUnread stored-1 true',
    ),
  };
  for (final MapEntry(key: name, value: (session, label, call))
      in picks.entries) {
    testWidgets('$name runs on the session', (tester) async {
      final (_, calls) = await mountPage(tester, session);
      await openOverflow(tester);
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(calls, [call]);
    });
  }

  testWidgets('Rename asks for the name and saves it on the session', (
    tester,
  ) async {
    final (_, calls) = await mountPage(tester, _session());
    await openOverflow(tester);
    await tester.tap(find.text(_en.rename));
    await tester.pumpAndSettle();
    expect(find.text(_en.hermesSessionRenameTitle), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'Lakeside lunch');
    await tester.tap(find.text(_en.save).last);
    await tester.pumpAndSettle();
    expect(calls, ['rename stored-1 Lakeside lunch']);
  });

  testWidgets('Delete asks first, then the page leaves the deleted chat', (
    tester,
  ) async {
    final (container, calls) = await mountPage(tester, _session());
    await openOverflow(tester);
    await tester.tap(find.text(_en.delete));
    await tester.pumpAndSettle();
    expect(find.text(_en.hermesSessionDeleteTitle), findsOneWidget);
    await tester.tap(find.text(_en.delete).last);
    await tester.pumpAndSettle();
    expect(calls, ['delete stored-1']);
    expect(container.read(activeConversationProvider), isNull);
  });

  group('an archived session over the real session list', () {
    setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
    tearDown(PreferencesStore.debugReset);

    Future<ProviderContainer> mountArchived(WidgetTester tester) async {
      final (container, _) = await mountPage(
        tester,
        _session(archived: true),
        server: _archivedUnreadServer(),
      );
      return container;
    }

    Future<void> pick(WidgetTester tester, String label) async {
      await openOverflow(tester);
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    testWidgets('Mark as Read, then More offers Mark as Unread', (
      tester,
    ) async {
      await mountArchived(tester);
      await pick(tester, _en.markAsRead);
      await openOverflow(tester);
      expect(find.text(_en.markAsUnread), findsOneWidget);
      expect(find.text(_en.markAsRead), findsNothing);
    });

    testWidgets('More follows a change Hermes confirmed though no list can be '
        'read since', (tester) async {
      final server = _Server({
        'stored-1': {'id': 'stored-1', 'title': 'Synthetic chat'},
      });
      final (container, _) = await mountPage(tester, _session(), server: server);
      server.gone = true;
      container
        ..invalidate(hermesSessionsProvider)
        ..invalidate(hermesArchivedSessionsProvider);
      await tester.pumpAndSettle();
      await container
          .read(hermesSessionsProvider.notifier)
          .setArchived(_session(), true);
      await tester.pumpAndSettle();
      expect(container.read(hermesSessionsProvider).hasError, isTrue);
      expect(container.read(hermesArchivedSessionsProvider).hasError, isTrue);
      await openOverflow(tester);
      expect(find.text(_en.unarchive), findsOneWidget);
      expect(find.text(_en.archive), findsNothing);
    });

    testWidgets('More keeps its actions for a chat archived while the '
        'archived list was never read', (tester) async {
      final server = _Server({
        'stored-1': {'id': 'stored-1', 'title': 'Synthetic chat'},
      })..archivedGone = true;
      await mountPage(tester, _session(), server: server);
      await openOverflow(tester);
      await tester.tap(find.text(_en.archive));
      await tester.pumpAndSettle();
      await openOverflow(tester);
      expect(find.text(_en.unarchive), findsOneWidget);
      expect(find.text(_en.rename), findsOneWidget);
    });

    testWidgets('Rename, then Rename offers the new name', (tester) async {
      await mountArchived(tester);
      await pick(tester, _en.rename);
      await tester.enterText(find.byType(TextField).last, 'Lakeside lunch');
      await tester.tap(find.text(_en.save).last);
      await tester.pumpAndSettle();
      await pick(tester, _en.rename);
      expect(
        tester.widget<TextField>(find.byType(TextField).last).controller?.text,
        'Lakeside lunch',
      );
    });

    testWidgets('Unarchive, then More offers Archive and Pin', (tester) async {
      await mountArchived(tester);
      await pick(tester, _en.unarchive);
      await openOverflow(tester);
      expect(find.text(_en.archive), findsOneWidget);
      expect(find.text(_en.pin), findsOneWidget);
      expect(find.text(_en.unarchive), findsNothing);
    });

    testWidgets('Delete leaves the page', (tester) async {
      final container = await mountArchived(tester);
      await pick(tester, _en.delete);
      await tester.tap(find.text(_en.delete).last);
      await tester.pumpAndSettle();
      expect(container.read(activeConversationProvider), isNull);
    });
  });
}
