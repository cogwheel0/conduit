import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/hermes/widgets/hermes_session_tile.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/flutter_secure_key_value_store.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/attached_router.dart';
import '../../support/native_database.dart';

const _session = HermesSessionSummary(id: 'tides', title: 'Tide tables');

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  testWidgets('a session read before it was deleted does not open, and what is '
      'written in it is kept only once it is there again', (tester) async {
    final server = _Server();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
        hermesApiServiceProvider.overrideWithValue(server),
        modelsProvider.overrideWith(_NoModels.new),
        authStateManagerProvider.overrideWith(_SignedOut.new),
        reviewerModeProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final router = GoRouter(
      routes: [
        for (final path in ['/', Routes.chat])
          GoRoute(path: path, builder: (_, _) => const Scaffold()),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<HermesSessionOpenOutcome> open() => openHermesSessionReading(
      tester.element(find.byType(Scaffold)),
      container.read,
      _session,
      invalidate: container.invalidate,
    );
    final drafts = container.read(directLocalDatabaseProvider).composerDraftsDao;
    final identity = hermesSessionConnectionIdentity(
      server,
      container.read(hermesConfigProvider.notifier).documentTrustPrincipalId(),
    ).connectionIdentity!;
    Future<bool> kept() => pumpDatabaseOperation(tester, () async {
      try {
        await drafts.saveDraft(
          scope: 'hermes:$identity',
          chatId: 'local:hermes_tides',
          content: 'Half a thought',
          updatedAt: 1,
        );
        return true;
      } on StateError {
        return false;
      }
    });

    // Asked to be deleted first, so that nothing calls the open off.
    final deleting = deleteHermesSessionLeavingIt(container, _session.id);
    await tester.pump();
    final reading = open();
    await tester.pump();
    check(server.reads).equals(1);
    server.delete.complete();
    await pumpDatabaseOperation(tester, () => deleting);
    server.read.complete();
    check(await reading).equals(HermesSessionOpenOutcome.overtaken);
    check(container.read(activeConversationProvider)).isNull();
    check(await kept()).isFalse();

    // Another Hermes app still had it open, and wrote to it.
    check(await open()).equals(HermesSessionOpenOutcome.opened);
    check(await kept()).isTrue();
    await tester.pumpAndSettle();
  });
}

final class _Server extends HermesApiService {
  _Server()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'synthetic-key',
        ),
      );

  final delete = Completer<void>();
  final read = Completer<void>();
  var reads = 0;

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) =>
      delete.future;

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async {
    reads++;
    await read.future;
    return [
      {'role': 'assistant', 'content': 'High water at six.'},
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => const [];

  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() async => const [];

  @override
  Future<Map<String, dynamic>?> getSession(String id) async => null;
}

class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => throw StateError('No models.');
}

class _SignedOut extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);
}
