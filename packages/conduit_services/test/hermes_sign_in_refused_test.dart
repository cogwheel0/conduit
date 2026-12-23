import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/hermes_admin_service.dart';
import 'package:conduit_services/src/hermes_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Sessions extends HermesSessionsController {
  _Sessions(this.error);

  final Object error;

  @override
  Future<List<HermesSessionSummary>> build() async => throw error;
}

final class _Jobs extends HermesJobsController {
  _Jobs(this.error);

  final Object error;

  @override
  Future<List<HermesJob>> build() async => throw error;
}

void main() {
  // The windows ask a failed list again by themselves, but not one whose
  // sign-in Hermes refused: they tell by the code.
  for (final (error, code, retryable) in [
    (HermesGatewaySignInRequired(), ConduitErrorCodes.unauthorized, false),
    (StateError('closed'), ConduitErrorCodes.conflict, true),
  ]) {
    test('a list that fails with ${error.runtimeType} answers $code', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(
            HermesApiService(
              config: const HermesConfig(
                enabled: true,
                baseUrl: 'https://hermes.example',
                apiKey: 'synthetic-key',
              ),
            ),
          ),
          hermesSessionsProvider.overrideWith(() => _Sessions(error)),
          hermesJobsProvider.overrideWith(() => _Jobs(error)),
        ],
      );
      addTearDown(container.dispose);
      final hermes = HermesService(container, events: EventBus());
      addTearDown(hermes.dispose);
      final admin = HermesAdminService(container, hermes: hermes);
      addTearDown(admin.dispose);
      final refused = throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', code)
            .having((e) => e.retryable, 'retryable', retryable),
      );
      await expectLater(hermes.sessions(), refused);
      await expectLater(admin.jobs(), refused);
    });
  }
}
