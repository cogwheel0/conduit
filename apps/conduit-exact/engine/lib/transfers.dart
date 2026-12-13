import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';

final class FileTransfers {
  late final Future<void> Function(Uint8List) send;
  final _open = <int, _Response>{};
  int _next = 0;
  File? _image;
  Object? _preview;

  Future<void> receive(Uint8List bytes) async {
    final frame = ByteFrame.decode(bytes);
    final response = _open[frame.stream];
    if (response == null || response.done.isCompleted) return;
    switch (frame.kind) {
      case ByteFrameKind.responseHead:
        final head = jsonDecode(utf8.decode(frame.payload)) as Map;
        response.status = head['status'] as int;
        response.type = (head['headers']?['content-type'] as String?)
            ?.split(';')
            .first
            .trim()
            .toLowerCase();
      case ByteFrameKind.chunk:
        if (response.output case final output?) {
          if (response.status == 200 && response.extension != null) {
            await output.writeFrom(frame.payload);
          }
        } else {
          response.body.add(frame.payload);
        }
      case ByteFrameKind.cancel:
        response.stopReading = true;
      case ByteFrameKind.error:
      case ByteFrameKind.end:
        response.done.complete(frame.kind == ByteFrameKind.end);
      case ByteFrameKind.open:
        throw const FormatException('Unexpected request');
    }
  }

  Future<void> closeImage() async {
    _preview = null;
    final image = _image;
    _image = null;
    if (image != null && await image.exists()) await image.delete();
  }

  Future<String> preview(Map<String, dynamic> params) async {
    const unavailable = '{"error":"preview"}';
    final account = params['account'] as String;
    final file = params['file'] as String;
    final segment = RegExp(r'^[a-zA-Z0-9_-]+$');
    if (!segment.hasMatch(account) || !segment.hasMatch(file)) {
      return unavailable;
    }
    final closing = closeImage();
    final current = _preview = Object();
    await closing;
    if (_preview != current) return unavailable;
    final root = Directory('${params['localRoot'] as String}/previews');
    await root.create(recursive: true);
    final random = Random.secure();
    final name =
        'view-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
    final temp = await File('${root.path}/$name').create(exclusive: true);
    final stream = ++_next;
    final response = _open[stream] = _Response();
    Future<void> write(ByteFrameKind kind, [Uint8List? payload]) =>
        send(ByteFrame(stream, kind, payload: payload).encode());
    try {
      response.output = await temp.open(mode: FileMode.writeOnly);
      await write(
        ByteFrameKind.open,
        utf8.encode(
          jsonEncode({
            'method': 'GET',
            'path': ConduitHttpRoutes.file(account, file),
          }),
        ),
      );
      await write(ByteFrameKind.end);
      final ok = await response.done.future.timeout(const Duration(minutes: 1));
      await response.output!.close();
      response.output = null;
      final ext = response.extension;
      if (!ok ||
          response.status != 200 ||
          ext == null ||
          await temp.length() == 0) {
        return unavailable;
      }
      final image = await temp.rename('${temp.path}.$ext');
      if (_preview != current) {
        await image.delete();
        return unavailable;
      }
      _image = image;
      return jsonEncode({
        'result': {'path': 'app:/tmp/previews/$name.$ext'},
      });
    } finally {
      _open.remove(stream);
      try {
        if (!response.done.isCompleted) await write(ByteFrameKind.cancel);
      } finally {
        await response.output?.close();
        if (await temp.exists()) await temp.delete();
      }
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
        send(ByteFrame(stream, kind, payload: payload).encode());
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
      if (ok &&
          path == ConduitHttpRoutes.directFiles &&
          response.status == 400) {
        final problem = jsonDecode(utf8.decode(response.body.takeBytes()));
        if (problem case {
          'code': ConduitErrorCodes.invalidParams,
          'args': {'reason': final String reason} && final Map args,
        }) {
          return jsonEncode({
            'error': {
              'data': {
                'code': ConduitErrorCodes.invalidParams,
                'args': {
                  'reason': reason,
                  if (args['limit'] case final String limit) 'limit': limit,
                },
              },
            },
          });
        }
      }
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
  RandomAccessFile? output;
  String? type;
  String? get extension => switch (type) {
    'image/jpeg' => 'jpg',
    'image/png' => 'png',
    'image/webp' => 'webp',
    'image/gif' => 'gif',
    'image/bmp' => 'bmp',
    _ => null,
  };
  final done = Completer<bool>();
  final body = BytesBuilder();
  int status = 0;
  bool stopReading = false;
}
