/// Collision-free address for a Hermes run inside a conversation.
///
/// Message ids are not globally unique: the same id may legitimately exist in
/// OpenWebUI and direct-local stores, or in two concurrently loaded chats. A
/// run therefore always owns the pair rather than the assistant id alone.
final class HermesRunBackendIdentity {
  const HermesRunBackendIdentity.openWebUi({
    required this.database,
    required this.api,
    required this.authSessionEpoch,
  });

  final Object? database;
  final Object? api;
  final Object? authSessionEpoch;

  @override
  bool operator ==(Object other) =>
      other is HermesRunBackendIdentity &&
      identical(other.database, database) &&
      identical(other.api, api) &&
      identical(other.authSessionEpoch, authSessionEpoch);

  @override
  int get hashCode => Object.hash(
    identityHashCode(database),
    identityHashCode(api),
    identityHashCode(authSessionEpoch),
  );
}

typedef HermesRunKey = ({
  String ownerConversationId,
  String assistantMessageId,
  HermesRunBackendIdentity? backendIdentity,
});

HermesRunKey hermesRunKey({
  required String ownerConversationId,
  required String assistantMessageId,
  HermesRunBackendIdentity? backendIdentity,
}) => (
  ownerConversationId: ownerConversationId,
  assistantMessageId: assistantMessageId,
  backendIdentity: backendIdentity,
);

const String _legacyHermesRunOwner = 'conduit-hermes-legacy://';

/// Compatibility address for transport-only callers without a conversation.
/// App chat flows must use [hermesRunKey] with their scoped owner instead.
HermesRunKey legacyHermesRunKey(String assistantMessageId) => (
  ownerConversationId: _legacyHermesRunOwner,
  assistantMessageId: assistantMessageId,
  backendIdentity: null,
);
