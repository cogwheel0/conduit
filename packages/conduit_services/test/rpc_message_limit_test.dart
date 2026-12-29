import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

void main() {
  test('an answer that is too long fails its own call, and the connection goes '
      'on without it', () async {
    final link = StreamChannelController<String>();
    final daemon = json_rpc.Peer(
      withinRpcMessageLimit(link.local, longest: 1000),
    );
    final window = json_rpc.Peer(link.foreign);
    final events = <Object?>[];
    daemon.registerMethod(
      'chat',
      (json_rpc.Parameters asked) => {
        // What looks like an id in the words is none.
        'words': '${'High tide. ' * asked['times'].asInt},"id":7}',
      },
    );
    window.registerMethod(
      'event',
      (json_rpc.Parameters event) => events.add(event['seq'].asInt),
    );
    unawaited(daemon.listen());
    unawaited(window.listen());
    addTearDown(daemon.close);
    addTearDown(window.close);

    await check(window.sendRequest('chat', {'times': 1000})).throws<Object>(
      (it) => it
          .has((error) => RpcError.fromException(error), 'error')
          .has((error) => (error.code, error.args['reason']), 'why')
          .equals((ConduitErrorCodes.internal, 'answerTooLong')),
    );
    daemon
      ..sendNotification('event', {'seq': 1, 'words': 'High tide. ' * 1000})
      ..sendNotification('event', {'seq': 2});
    final chat = await window.sendRequest('chat', {'times': 1}) as Map;
    check(chat['words']).equals('High tide. ,"id":7}');
    check(events).deepEquals([2]);
  });
}
