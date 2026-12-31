import 'dart:async';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

/// Whether what Hermes thought shows in chat [chatId]. A chat's messages keep it
/// either way, so this is asked where they are drawn. In a chat of another backend
/// all shows that the answer holds, and where the setting isn't known, too.
bool hermesThoughtsShown(HermesBackendService? service, String? chatId) =>
    service is! HermesDesktopApiService ||
    chatId == null ||
    !chatId.startsWith(kHermesSessionConversationIdPrefix) ||
    (service.showsThinkingIn(
          chatId.substring(kHermesSessionConversationIdPrefix.length),
        ) ??
        true);

/// Goes up each time Hermes shows its thinking somewhere where it hid it, or hides
/// it where it showed it.
final hermesThinkingChangesProvider = NotifierProvider<_ThinkingChanges, int>(
  _ThinkingChanges.new,
);

final class _ThinkingChanges extends Notifier<int> {
  @override
  int build() {
    final service = ref.watch(hermesApiServiceProvider);
    if (service is HermesDesktopApiService) {
      final changes = service.thinkingChanges.listen((_) => state++);
      ref.onDispose(() => unawaited(changes.cancel()));
    }
    return 0;
  }
}

/// [hermesThoughtsShown] for the open chat.
final activeHermesThoughtsShownProvider = Provider<bool>((ref) {
  ref.watch(hermesThinkingChangesProvider);
  return hermesThoughtsShown(
    ref.watch(hermesApiServiceProvider),
    ref.watch(activeConversationProvider.select((chat) => chat?.id)),
  );
});
