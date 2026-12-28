import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show Models, modelsProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_services/src/model_refusals.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Listed extends Models {
  _Listed(this.answered);

  final bool answered;

  @override
  Future<List<Model>> build() async => const [];

  @override
  bool get openWebUiHasAnswered => answered;
}

void main() {
  test('a turn with no model says that the server\'s list was not read, and '
      'nothing of the kind once it was', () {
    for (final answered in [true, false]) {
      final container = ProviderContainer(
        overrides: [
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          isAuthenticatedProvider2.overrideWithValue(true),
          modelsProvider.overrideWith(() => _Listed(answered)),
        ],
      );
      addTearDown(container.dispose);
      check(backendRefusalReason(noModelRefusal(container, 'none')))
          .equals(answered ? null : ChatBackendNotReady.modelsUnread);
    }
  });
}
