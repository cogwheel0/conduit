import 'dart:async';

import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:test/test.dart';

void main() {
  test('a message that begins as the last one ends is waited for', () async {
    final messages = MessagesOnTheirWay(pause: (_) => Completer<void>().future);
    final first = Completer<void>();
    final second = Completer<void>();
    unawaited(
      messages
          .during(() => first.future)
          .then((_) => messages.during(() => second.future)),
    );
    final sent = messages.sent;
    first.complete();
    await sent;
    await pumpEventQueue();

    var ended = false;
    final next = messages.sent;
    expect(next, isNotNull);
    unawaited(next!.then((_) => ended = true));
    await pumpEventQueue();
    expect(ended, isFalse);

    second.complete();
    await next;
    expect(messages.sent, isNull);
  });

  test('a message still going at the limit is waited for no more', () async {
    final limit = Completer<void>();
    final messages = MessagesOnTheirWay(pause: (_) => limit.future);
    final message = Completer<void>();
    final sending = messages.during(() => message.future);
    final sent = messages.sent;
    limit.complete();
    await sent;
    expect(messages.sent, isNull);

    message.complete();
    await sending;
    expect(messages.sent, isNull);
  });
}
