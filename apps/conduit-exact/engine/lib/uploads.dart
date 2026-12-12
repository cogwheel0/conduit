import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';

final class Uploads {
  late final InProcessProtocolHost host;
  final _open = <int, _Response>{};
  int _next = 0;

  Future<void> receive(Uint8List bytes) async {
    final frame = ByteFrame.decode(bytes);
    final response = _open[frame.stream];
    if (response == null || response.done.isCompleted) return;
    switch (frame.kind) {
      case ByteFrameKind.responseHead:
        final head = jsonDecode(utf8.decode(frame.payload)) as Map;
        response.status = head['status'] as int;
      case ByteFrameKind.chunk:
        response.body.add(frame.payload);
      case ByteFrameKind.cancel:
        response.stopReading = true;
      case ByteFrameKind.error:
      case ByteFrameKind.end:
        response.done.complete(frame.kind == ByteFrameKind.end);
      case ByteFrameKind.open:
        throw const FormatException('Unexpected request');
    }
  }

  Future<String> upload(Map<String, dynamic> params) async {
    final path = params['route'] as String;
    if (!const {
      ConduitHttpRoutes.upload,
      ConduitHttpRoutes.directFiles,
      ConduitHttpRoutes.hermesFiles,
      ConduitHttpRoutes.libreChatFiles,
    }.contains(path)) {
      throw const FormatException('Unsupported route');
    }
    final file = File(params['localFile'] as String);
    final headers = Map<String, String>.from(params['headers'] as Map);
    headers['content-length'] = (await file.length()).toString();
    final stream = ++_next;
    final response = _open[stream] = _Response();
    Future<void> write(ByteFrameKind kind, [Uint8List? payload]) =>
        host.receiveBytes(ByteFrame(stream, kind, payload: payload).encode());
    try {
      await write(
        ByteFrameKind.open,
        utf8.encode(
          jsonEncode({'path': path, 'method': 'POST', 'headers': headers}),
        ),
      );
      await for (final chunk in file.openRead()) {
        if (response.stopReading || response.done.isCompleted) break;
        final bytes = Uint8List.fromList(chunk);
        for (var i = 0; i < bytes.length; i += ByteFrame.maxChunk) {
          final end = (i + ByteFrame.maxChunk).clamp(0, bytes.length);
          await write(
            ByteFrameKind.chunk,
            Uint8List.sublistView(bytes, i, end),
          );
        }
      }
      if (!response.stopReading && !response.done.isCompleted) {
        await write(ByteFrameKind.end);
      }
      final ok = await response.done.future.timeout(const Duration(minutes: 5));
      if (!ok || response.status < 200 || response.status >= 300) {
        return jsonEncode({'error': 'upload'});
      }
      final data = jsonDecode(
        utf8.decode(response.body.takeBytes()),
      ) as Map<String, dynamic>;
      return jsonEncode({'result': UploadedFile.fromJson(data).toJson()});
    } finally {
      _open.remove(stream);
      if (!response.done.isCompleted) await write(ByteFrameKind.cancel);
    }
  }
}

final class _Response {
  final done = Completer<bool>();
  final body = BytesBuilder();
  int status = 0;
  bool stopReading = false;
}
