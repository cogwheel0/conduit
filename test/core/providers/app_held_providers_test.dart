import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/providers/app_startup_providers.dart';
import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/main.dart';
import 'package:conduit/platform/quick_actions_service.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/chat/composer/hermes_words_found.dart';
import 'package:conduit_core/features/chat/composer/new_chat_model.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatWakelockCoordinatorProvider;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';

void main() {
  testWidgets('what the app starts with hears a value worked out later', (
    tester,
  ) async {
    final storage = _MockStorage();
    when(storage.getThemeMode).thenReturn(null);
    when(storage.getThemePaletteId).thenReturn(null);
    when(storage.getLocaleCode).thenReturn(null);
    when(storage.getReviewerMode).thenAnswer((_) async => false);
    when(storage.getServerConfigs).thenAnswer((_) async => const []);
    when(storage.getServerConfigsStrict).thenAnswer((_) async => const []);
    final heard = <String>[];
    void follow(Ref ref, String who) =>
        ref.listen(_workedOut(who), (_, _) => heard.add(who));
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        modelsProvider.overrideWith(_NoModels.new),
        apiServiceProvider.overrideWithValue(null),
        openWebUiRouteResolverProvider.overrideWith(
          () => _Routes((ref) => follow(ref, 'routes')),
        ),
        openWebUiDuplicateAccountReconcilerProvider.overrideWith(
          (ref) => follow(ref, 'duplicates'),
        ),
        chatWakelockCoordinatorProvider.overrideWith(
          (ref) => follow(ref, 'wakelock'),
        ),
        hermesWordsFoundProvider.overrideWith(
          (ref) => follow(ref, 'hermes-words'),
        ),
        newChatModelProvider.overrideWith(
          (ref) => follow(ref, 'new-chat-model'),
        ),
        // The real ones run on a phone only, or need a session.
        quickActionsCoordinatorProvider.overrideWith(
          () => _Shortcuts((ref) => follow(ref, 'shortcuts')),
        ),
        userScopedProviderCleanupProvider.overrideWith(
          (ref) => follow(ref, 'clean-up'),
        ),
        appStartupFlowProvider.overrideWith(
          () => _Startup((ref) => follow(ref, 'start-up')),
        ),
        goRouterProvider.overrideWithValue(
          GoRouter(
            navigatorKey: NavigationService.navigatorKey,
            routes: [
              GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
            ],
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const ConduitApp(),
      ),
    );
    await tester.pumpAndSettle();

    container.read(_ready.notifier).set();
    await tester.pumpAndSettle();

    check(heard).unorderedEquals([
      'shortcuts',
      'clean-up',
      'start-up',
      'hermes-words',
      'new-chat-model',
      'routes',
      'duplicates',
      'wakelock',
    ]);
  });
}

final _ready = NotifierProvider<_Ready, bool>(_Ready.new);

/// One for each part: a value two of them share is kept awake for both by the
/// one that is held.
final _workedOut = Provider.family<bool, String>((ref, _) => ref.watch(_ready));

final class _Ready extends Notifier<bool> {
  @override
  bool build() => false;

  void set() => state = true;
}

class _MockStorage extends Mock implements OptimizedStorageService {}

class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const <Model>[];
}

class _Shortcuts extends QuickActionsCoordinator {
  _Shortcuts(this._follow);

  final void Function(Ref ref) _follow;

  @override
  FutureOr<void> build() {
    _follow(ref);
  }
}

class _Startup extends AppStartupFlow {
  _Startup(this._follow);

  final void Function(Ref ref) _follow;

  @override
  FutureOr<void> build() {
    _follow(ref);
  }

  @override
  void start() {}
}

class _Routes extends OpenWebUiRouteResolver {
  _Routes(this._follow);

  final void Function(Ref ref) _follow;

  @override
  OpenWebUiRouteStatus build() {
    _follow(ref);
    return const OpenWebUiRouteStatus();
  }
}
