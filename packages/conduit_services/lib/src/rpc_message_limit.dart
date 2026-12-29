import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:stream_channel/stream_channel.dart';

/// The most characters that one message to a window may have: about 190 MB of
/// pictures in one chat, more than nine messages as full as they may be.
///
/// The desktop's `link.rs` takes 1 GiB, which is more in bytes, too.
const int kLongestRpcMessage = 256 << 20;

/// [channel], which sends nothing longer than [longest]. A window can't skip a
/// frame that is too long for it: it would lose its connection, connect, and
/// ask for the same again. So an answer goes as an error in its place, and the
/// one call fails. An event is left out, which its missing number tells.
StreamChannel<String> withinRpcMessageLimit(
  StreamChannel<String> channel, {
  int longest = kLongestRpcMessage,
}) => channel.changeSink((sink) => _WithinLimit(sink, longest));

final class _WithinLimit implements StreamSink<String> {
  _WithinLimit(this._sink, this._longest);

  final StreamSink<String> _sink;
  final int _longest;

  static final _idAtEnd = RegExp(r',"id":(\d+)\}$');

  /// What goes in place of [message], if anything.
  String? _within(String message) {
    if (message.length <= _longest) return message;
    // An answer's id is its last entry.
    final end = message.substring(max(0, message.length - 100));
    final id = _idAtEnd.firstMatch(end)?.group(1);
    DebugLogger.error(
      'message-too-long',
      scope: 'daemon/rpc',
      data: {'length': message.length, 'answer': id != null},
    );
    if (id == null) return null;
    final error = RpcError(
      code: ConduitErrorCodes.internal,
      args: const {'reason': 'answerTooLong'},
      debugMessage: 'the answer has ${message.length} characters',
    );
    return jsonEncode(error.toException().serialize({'id': int.parse(id)}));
  }

  @override
  void add(String message) {
    if (_within(message) case final message?) _sink.add(message);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _sink.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<String> stream) =>
      _sink.addStream(stream.expand((message) => [?_within(message)]));

  @override
  Future<void> close() => _sink.close();

  @override
  Future<void> get done => _sink.done;
}
