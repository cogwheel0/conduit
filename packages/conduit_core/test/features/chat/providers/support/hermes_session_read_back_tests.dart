part of '../hermes_session_provenance_test.dart';

/// [reply] as it is once its Open WebUI chat is read back from the store.
ChatMessage _readBack(ChatMessage reply) {
  final read = parseFullConversation({
    'id': 'chat',
    'messages': [
      {
        'id': reply.id,
        'role': reply.role,
        'content': reply.content,
        'metadata': reply.metadata,
      },
    ],
  });
  final metadata =
      (read['messages'] as List<Map<String, dynamic>>).single['metadata']
          as Map<String, dynamic>;
  check(metadata.keys.where((key) => key.startsWith('hermes'))).isEmpty();
  return reply.copyWith(metadata: metadata);
}

/// The session an answer in an Open WebUI chat names once the chat is read back:
/// a server can have written it.
void _readBackTests() {
  for (final (whose, reused) in [
    ('this device\'s own proof', true),
    ('a proof for another session', false),
    ('another account\'s proof', false),
    ('a proof for another connection', false),
  ]) {
    test('a mixed chat read back from its store, with $whose: its session is '
        '${reused ? 'kept' : 'never asked for'}', () async {
      final service = _RecordingHermesApi();
      final container = _container(service);
      addTearDown(container.dispose);
      final reply = _assistant(
        'read-assistant',
        content: 'prior answer',
        metadata: <String, dynamic>{
          'hermesSessionId': 'read-session',
          kHermesConnectionIdentityMetadataKey: _connectionIdentity(container),
          'hermesRunId': 'read-run',
        },
      );
      final proven = switch (whose) {
        'a proof for another session' => 'hermesSessionId',
        'a proof for another connection' =>
          kHermesConnectionIdentityMetadataKey,
        _ => null,
      };
      var owner = container;
      if (whose.startsWith('another account')) {
        owner = _container(_RecordingHermesApi());
        addTearDown(owner.dispose);
      }
      await rememberMixedHermesMessageProvenanceForTest(
        owner,
        conversation: _openWebUiConversation('read-chat', <ChatMessage>[reply]),
        assistantMessage: reply.copyWith(
          metadata: {...reply.metadata!, ?proven: 'another-$proven'},
        ),
      );

      final history = _readBack(reply);
      await _dispatch(
        container,
        conversation: _openWebUiConversation('read-chat', <ChatMessage>[
          history,
        ]),
        history: history,
      );
      check(service.createSessionCalls).equals(reused ? 0 : 1);
      check(service.sessionIds)
          .deepEquals([reused ? 'read-session' : 'fresh-session-1']);
      check(service.previousResponseIds).deepEquals([null]);
    });
  }
}
