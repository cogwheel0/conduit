import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

/// The identity answers carry of the Hermes connection in use
/// ([kHermesConnectionIdentityMetadataKey]).
final hermesConnectionIdentityInUseProvider = Provider<String?>((ref) {
  ref
    ..watch(hermesConfigProvider)
    // Saved again, it can be another's with the same settings.
    ..watch(hermesConnectionGenerationProvider);
  return hermesConnectionIdentityInUse(ref);
});

/// [hermesConnectionIdentityInUseProvider] as it is at this moment.
String? hermesConnectionIdentityInUse(dynamic ref) {
  final config = ref.read(hermesConfigProvider) as HermesConfig;
  final endpoint = HermesConfigController.connectionEndpoint(config.baseUrl);
  return endpoint == null
      ? null
      : HermesLocalDocumentTrustStore.connectionIdentity(
          endpointIdentity: endpoint,
          principalId:
              (ref.read(hermesConfigProvider.notifier)
                      as HermesConfigController)
                  .documentTrustPrincipalId(),
        );
}

/// The session of the connection [identity] names that [chat], a temporary one
/// which is no session's own, asked Hermes in last: its answers are read in
/// that chat. Null for any other chat.
String? hermesSessionAskedIn(
  Conversation? chat,
  List<ChatMessage> messages,
  String? identity,
) {
  if (chat == null ||
      !isUnstoredChat(chat) ||
      isNativeHermesConversation(chat)) {
    return null;
  }
  for (final message in messages.reversed) {
    final metadata = message.metadata;
    if (metadata?['hermesSessionId'] case final String sessionId
        when message.role == 'assistant' && sessionId.isNotEmpty) {
      return metadata?[kHermesConnectionIdentityMetadataKey] == identity
          ? sessionId
          : null;
    }
  }
  return null;
}

/// The open temporary chat with the session it asks Hermes in, on the
/// connection in use.
final openTemporaryChatHermesSessionProvider =
    Provider<({String chatId, String sessionId})?>((ref) {
      final chat = ref.watch(activeConversationProvider);
      if (chat == null ||
          !isUnstoredChat(chat) ||
          isNativeHermesConversation(chat)) {
        return null;
      }
      final identity = ref.watch(hermesConnectionIdentityInUseProvider);
      final sessionId = ref.watch(
        chatMessagesProvider.select(
          (messages) => hermesSessionAskedIn(chat, messages, identity),
        ),
      );
      return sessionId == null ? null : (chatId: chat.id, sessionId: sessionId);
    });

/// The session a temporary chat asks in, by each view that shows that chat.
final _hermesSessionsAskedOnScreenProvider = Provider<Map<String, String>>((
  ref,
) {
  final asking = ref.watch(openTemporaryChatHermesSessionProvider);
  if (asking == null) return const {};
  return {
    for (final MapEntry(key: view, value: chatId)
        in ref.watch(shownTemporaryChatsProvider).entries)
      if (chatId == asking.chatId) view: asking.sessionId,
  };
});

/// The Hermes sessions read on screen: of their own chats
/// ([shownHermesSessionsProvider]), or of a temporary chat that asks in one.
/// A function, with [read] a `Ref`'s: a provider made of the two still holds the
/// last answer while a listener of either runs.
Set<String> hermesSessionsOnScreen(
  T Function<T>(ProviderListenable<T> provider) read,
) => {
  ...read(shownHermesSessionsProvider).values,
  ...read(_hermesSessionsAskedOnScreenProvider).values,
};

/// Tells [came] which sessions come on screen ([hermesSessionsOnScreen])
/// each time what is shown changes. Two listeners: a session's own chat hidden
/// and shown again at once came again, which a provider made of it would miss.
void listenToHermesSessionsOnScreen(
  Ref ref,
  void Function(Set<String> sessions) came, {
  bool fireImmediately = false,
}) {
  for (final shown in [
    shownHermesSessionsProvider,
    _hermesSessionsAskedOnScreenProvider,
  ]) {
    ref.listen<Map<String, String>>(
      shown,
      (before, now) => came({...now.values}.difference({...?before?.values})),
      fireImmediately: fireImmediately,
    );
  }
}
