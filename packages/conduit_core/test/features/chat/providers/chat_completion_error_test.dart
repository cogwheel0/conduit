import 'package:checks/checks.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:test/test.dart';

import 'support/chat_transport_harness.dart';

/// A provider's error that Open WebUI relays mid-answer (`chat:completion`
/// with `error`, which its own web client shows as the answer's error),
/// followed by the answer's `done`.
void main() {
  test("an answer whose provider failed mid-stream ends failed, with the "
      "provider's words", () async {
    final log = CallbackLog();
    final socket = FakeSocketInjector();
    attachTransport(
      session: ChatCompletionSession.taskSocket(
        messageId: 'msg-1',
        sessionId: 'sess-1',
        conversationId: 'conv-1',
        taskId: 'task-1',
      ),
      log: log,
      socketService: MockSocketService(socket),
    );
    void emit(Map<String, dynamic> data) => socket.emitChatEvent(
      'chat:completion',
      data,
      conversationId: 'conv-1',
      sessionId: 'sess-1',
      messageId: 'msg-1',
    );

    emit({'content': 'Cone six is about'});
    emit({
      'error': {'message': 'The model stopped answering', 'code': 500},
    });
    emit({'done': true, 'content': 'Cone six is about'});
    await pumpEventQueue();

    check(log.messages.single.error)
        .isNotNull()
        .has((it) => it.content, 'content')
        .equals('The model stopped answering');
    check(log.finishCount).isGreaterThan(0);
  });
}
