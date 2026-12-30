import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/knowledge_cache_provider.dart';
import 'package:conduit_core/models/knowledge_base.dart';
import 'package:conduit_core/models/knowledge_base_file.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final _empty = KnowledgeBase(
  id: 'base-garden',
  name: 'Garden Notes',
  description: 'Planting dates',
  createdAt: DateTime.utc(2026, 11, 1),
  updatedAt: DateTime.utc(2026, 11, 1),
);

void main() {
  // A base is attached whole without choosing any of its files, so it can be
  // attached however many files it has, none included. A failed file list
  // is stored as an empty one, which hid the row too.
  testWidgets('a knowledge base with no files can still be attached whole', (
    tester,
  ) async {
    final container = await _pumpComposer(tester);

    await tester.enterText(find.byType(TextField), '#');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.tap(find.text('Browse Knowledge Base'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Garden Notes'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Entire Knowledge Base'));
    await tester.pumpAndSettle();

    final attached = container.read(contextAttachmentsProvider).single;
    expect(attached.isKnowledgeBase, isTrue);
    expect(attached.id, 'base-garden');
    expect(find.text('Entire Knowledge Base'), findsNothing);
  });

  for (final (read, words) in [
    (true, 'No items to display'),
    (false, 'Something went wrong. Please try again.'),
  ]) {
    testWidgets(
      'without a base to browse, says ${read ? 'that there is none' : 'that they could not be read'}',
      (tester) async {
        await _pumpComposer(tester, cache: () => _NoBases(read: read));
        await tester.enterText(find.byType(TextField), '#');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        await tester.tap(find.text('Browse Knowledge Base'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.text(words), findsOneWidget);
        expect(find.byType(VerticalDivider), findsNothing);
        await tester.pump(const Duration(seconds: 5));
        await tester.pump(const Duration(seconds: 1));
      },
    );
  }

  testWidgets('a # search that failed says so, until typing on asks again', (
    tester,
  ) async {
    final api = _SearchlessApi()..fails = true;
    await _pumpComposer(tester, api: api);
    Future<void> type(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }

    final failed = find.text('Something went wrong. Please try again.');
    await type('#t');
    expect(failed, findsOneWidget);
    expect(find.text('Browse Knowledge Base'), findsOneWidget);
    api.fails = false;
    await type('#ti');
    expect(failed, findsNothing);
    expect(find.text('Browse Knowledge Base'), findsOneWidget);
  });

  testWidgets('a screen reader hears which row of the # list Return takes', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final api = _SearchlessApi()
      ..found = const [
        {'id': 'tides', 'name': 'Tide Tables'},
        {'id': 'seeds', 'name': 'Seed Lists'},
      ];
    await _pumpComposer(tester, api: api);
    await tester.enterText(find.byType(TextField), '#');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    for (final name in ['Tide Tables', 'Seed Lists']) {
      expect(
        tester.getSemantics(find.text(name)),
        isSemantics(
          isButton: true,
          isSelected: name == 'Tide Tables',
          hasTapAction: true,
        ),
      );
    }
    semantics.dispose();
  });

  testWidgets('an open # list closes when the account may add no files any '
      'more', (tester) async {
    final container = await _pumpComposer(tester);
    await tester.enterText(find.byType(TextField), '#');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text('Browse Knowledge Base'), findsOneWidget);

    container.read(_permissions.notifier).noFiles();
    await tester.pumpAndSettle();
    expect(find.text('Browse Knowledge Base'), findsNothing);
  });
}

final _permissions = NotifierProvider<_Permissions, Map<String, dynamic>>(
  _Permissions.new,
);

final class _Permissions extends Notifier<Map<String, dynamic>> {
  @override
  Map<String, dynamic> build() => const {};

  void noFiles() => state = const {
    'chat': {'file_upload': false},
  };
}

Future<ProviderContainer> _pumpComposer(
  WidgetTester tester, {
  ApiService? api,
  KnowledgeCacheNotifier Function() cache = _OneEmptyBase.new,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        selectedModelProvider.overrideWith(_SelectedServerModel.new),
        apiServiceProvider.overrideWithValue(api ?? _SearchlessApi()),
        authTokenProvider3.overrideWithValue('token'),
        isAuthenticatedProvider2.overrideWithValue(true),
        isChatStreamingProvider.overrideWithValue(false),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
        knowledgeCacheProvider.overrideWith(cache),
        userPermissionsProvider.overrideWith(
          (ref) async => ref.watch(_permissions),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
      ),
    ),
  );
  await tester.pump();
  return ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
}

final class _SelectedServerModel extends SelectedModel {
  @override
  Model build() => const Model(id: 'server-model', name: 'Server Model');
}

/// One base, whose file list came back empty.
final class _OneEmptyBase extends KnowledgeCacheNotifier {
  @override
  KnowledgeCacheState build() => KnowledgeCacheState(
    bases: [_empty],
    files: {_empty.id: const <KnowledgeBaseFile>[]},
  );

  @override
  Future<bool> ensureBases() async => true;

  @override
  Future<void> fetchFilesForBase(String baseId) async {}
}

/// No base: the server has none, or could not be [read].
final class _NoBases extends KnowledgeCacheNotifier {
  _NoBases({required this.read});

  final bool read;

  @override
  KnowledgeCacheState build() => const KnowledgeCacheState();

  @override
  Future<bool> ensureBases() async => read;
}

/// Finds no base for `#` but [found]: with none, the composer offers to browse
/// the bases.
final class _SearchlessApi extends ApiService {
  _SearchlessApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  bool fails = false;
  List<Map<String, dynamic>> found = const [];

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};

  @override
  Future<List<Map<String, dynamic>>> searchNotes({
    String? query,
    int? page,
  }) async => const [];

  @override
  Future<List<Map<String, dynamic>>> searchKnowledgeBases({
    String? query,
    String? viewOption,
    int? page,
  }) async => fails ? throw StateError('away') : found;

  @override
  Future<List<Map<String, dynamic>>> searchKnowledgeFiles({
    String? query,
    String? viewOption,
    String? orderBy,
    String? direction,
    int page = 1,
  }) async => const [];
}
