import 'package:checks/checks.dart';
import 'package:conduit/platform/app_intents_service.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/share_receiver_service.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_handoff_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _servers = Model(id: 'server-model', name: 'Server model');
const _words = 'Which gate is it?';

Future<void> _share(ProviderContainer container) async => check(
  await processSharedPayloadForTest(
    container,
    const SharedPayload(text: _words),
  ),
).equals(SharedPayloadProcessResult.processed);

/// What was added to a draft beside its words (a note here), when a new chat is
/// opened over it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    NavigationService.detachRouter();
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });
  tearDown(PreferencesStore.debugReset);

  for (final (what, open, model, stays, filled)
      in <
        (
          String,
          Future<void> Function(ProviderContainer container),
          Model,
          bool,
          bool,
        )
      >[
        ('a shared text', _share, _servers, true, true),
        (
          'a text from Shortcuts',
          (container) async => check(
            (await container
                    .read(appIntentCoordinatorProvider.notifier)
                    .sendText('over-a-draft', _words))
                .success,
          ).isTrue(),
          _servers,
          true,
          true,
        ),
        (
          'a handoff',
          (container) async => openChatHandoff(container, _servers, _words),
          _servers,
          true,
          true,
        ),
        (
          'a shared text that goes to Hermes',
          _share,
          hermesSyntheticModel(name: 'Agent'),
          false,
          true,
        ),
        (
          'a handoff that comes over a Hermes chat',
          (container) async {
            container
                .read(selectedModelProvider.notifier)
                .set(hermesSyntheticModel(name: 'Agent'));
            openChatHandoff(container, _servers, _words);
          },
          _servers,
          true,
          true,
        ),
        (
          'New Chat',
          (container) async => startNewChat(container),
          _servers,
          true,
          false,
        ),
      ]) {
    test(
      '$what ${stays ? 'keeps' : 'leaves behind'} the note of a new chat',
      () async {
        final container = ProviderContainer(
          overrides: [
            apiServiceProvider.overrideWithValue(null),
            appDatabaseProvider.overrideWithValue(null),
            reviewerModeProvider.overrideWithValue(false),
            currentUserProvider2.overrideWithValue(null),
            chatEntryReadyProvider.overrideWithValue(true),
            // Selects it, as the app's own does.
            defaultModelProvider.overrideWith((ref) async {
              await Future<void>.value();
              ref.read(selectedModelProvider.notifier).set(model);
              return model;
            }),
            modelsProvider.overrideWith(_NoModels.new),
          ],
        );
        addTearDown(container.dispose);
        container
          ..listen(prefilledInputTextProvider, (_, _) {})
          ..listen(contextAttachmentsProvider, (_, _) {});
        container
            .read(contextAttachmentsProvider.notifier)
            .addNote(noteId: 'packing', displayName: 'Packing list');

        await open(container);
        await pumpEventQueue();

        check(container.read(contextAttachmentsProvider).map((note) => note.id))
            .deepEquals([if (stays) 'packing']);
        check(container.read(prefilledInputTextProvider))
            .equals(filled ? _words : null);
      },
    );
  }
}

final class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const [];
}
