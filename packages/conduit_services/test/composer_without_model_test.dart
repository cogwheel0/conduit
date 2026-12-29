import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, annotateConversationStorage;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/composer_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  test('a window without a model offers files, which wait for one, unless the '
      'account may add none', () async {
    final now = DateTime.utc(2026, 12, 28);
    for (final (switchedOn, kept, offered) in [
      (true, null, true),
      (false, null, false),
      (false, ChatStorageKind.openWebUi, false),
      // Its files never reach the account, whichever chat the app has open.
      (false, ChatStorageKind.directLocal, true),
    ]) {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          reviewerModeProvider.overrideWithValue(false),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          userPermissionsProvider.overrideWith(
            (ref) async => {
              'chat': {'file_upload': switchedOn},
            },
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(userPermissionsProvider.future);
      final options = await ComposerService(
        container,
        readChat: (id) async => annotateConversationStorage(
          Conversation(
            id: id,
            title: 'Tide tables',
            createdAt: now,
            updatedAt: now,
          ),
          kept!,
        ),
      ).options(ComposerOptionsQuery(chatId: kept == null ? null : 'c-tides'));
      check(options.attachmentRoute?.destination).equals('pending');
      check(
        because: '$kept, switched on: $switchedOn',
        options.attachments,
      ).equals(
        AttachmentAvailability(
          files: offered,
          images: offered,
          webPage: options.attachments.webPage,
          notesAndKnowledge: options.attachments.notesAndKnowledge,
        ),
      );
    }
  });
}
