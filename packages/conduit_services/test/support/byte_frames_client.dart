import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_services/conduit_services.dart';

Uint8List frameJson(Object? value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));

/// One answer on the byte routes, as the client collects it.
final class ByteAnswer {
  ByteAnswer() {
    // Awaited where an answer is expected; an error frame is a result too.
    unawaited(_done.future.then<void>((_) {}, onError: (Object _) {}));
  }

  final List<ByteFrame> frames = <ByteFrame>[];
  final List<Uint8List> chunks = <Uint8List>[];
  final Completer<void> _done = Completer<void>();
  final Completer<void> _settled = Completer<void>();
  int? status;
  Map<String, String> headers = const <String, String>{};
  bool ended = false;

  /// What the host's error frame said, if it ended the stream with one.
  String? error;

  /// The answer's end; an error frame fails it.
  Future<void> get done => _done.future;

  /// The stream's last frame from the host, `end` or `error`: its number is
  /// free from then on.
  Future<void> get settled => _settled.future;

  Uint8List get body =>
      Uint8List.fromList([for (final chunk in chunks) ...chunk]);
}

/// The client's side of the byte routes.
final class ByteFramesClient {
  late InProcessProtocolHost host;
  final Map<int, ByteAnswer> _answers = <int, ByteAnswer>{};
  Completer<void>? _held;
  ({int stream, ByteFrameKind kind, Completer<void> seen})? _holdAfter;

  ByteAnswer answerFor(int stream) =>
      _answers.putIfAbsent(stream, ByteAnswer.new);

  /// A new answer for [stream]'s number, used again: frames from now on
  /// are its.
  ByteAnswer renew(int stream) => _answers[stream] = ByteAnswer();

  ({int stream, ByteFrameKind kind})? _fail;

  /// The first [kind] frame of [stream] fails to send.
  void failFirst(int stream, ByteFrameKind kind) =>
      _fail = (stream: stream, kind: kind);

  /// Completes once a [kind] frame of [stream] arrives, which the client
  /// then does not answer until [release].
  Future<void> holdAfter(int stream, ByteFrameKind kind) {
    final seen = Completer<void>();
    _holdAfter = (stream: stream, kind: kind, seen: seen);
    return seen.future;
  }

  /// Answers the held frame: taken, or with [fail], not.
  void release({bool fail = false}) {
    final held = _held;
    _held = null;
    if (fail) {
      held?.completeError(StateError('the transport dropped a frame'));
    } else {
      held?.complete();
    }
  }

  Future<void> take(Uint8List bytes) async {
    final frame = ByteFrame.decode(bytes);
    final fail = _fail;
    if (fail != null &&
        fail.stream == frame.stream &&
        fail.kind == frame.kind) {
      _fail = null;
      throw StateError('the transport dropped a frame');
    }
    final answer = answerFor(frame.stream)..frames.add(frame);
    switch (frame.kind) {
      case ByteFrameKind.responseHead:
        final head = jsonDecode(utf8.decode(frame.payload)) as Map;
        answer
          ..status = head['status'] as int
          ..headers = (head['headers'] as Map).cast<String, String>();
      case ByteFrameKind.chunk:
        answer.chunks.add(Uint8List.fromList(frame.payload));
      case ByteFrameKind.end:
        answer.ended = true;
        answer._done.complete();
        answer._settled.complete();
      case ByteFrameKind.error:
        answer.error = utf8.decode(frame.payload);
        answer._done.completeError(answer.error!);
        answer._settled.complete();
      case ByteFrameKind.open || ByteFrameKind.cancel:
        break;
    }
    final hold = _holdAfter;
    if (hold != null &&
        hold.stream == frame.stream &&
        hold.kind == frame.kind) {
      _holdAfter = null;
      _held = Completer<void>();
      hold.seen.complete();
    }
    await _held?.future;
  }

  Future<ByteAnswer> request(
    int stream,
    String method,
    String path, {
    String? query,
    Map<String, String> headers = const <String, String>{},
    bool end = true,
  }) async {
    final answer = answerFor(stream);
    await host.receiveBytes(
      ByteFrame(
        stream,
        ByteFrameKind.open,
        payload: frameJson(<String, Object?>{
          'method': method,
          'path': path,
          'query': ?query,
          'headers': headers,
        }),
      ).encode(),
    );
    if (end) {
      await host.receiveBytes(ByteFrame(stream, ByteFrameKind.end).encode());
    }
    return answer;
  }

  Future<void> cancel(int stream) =>
      host.receiveBytes(ByteFrame(stream, ByteFrameKind.cancel).encode());
}
