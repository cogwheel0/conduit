import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_engine/transfers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';
import 'package:test/test.dart';

void main() {
  test('a preview streams only an image from the account file route and is removed on close', () async {
    final root = await Directory.systemTemp.createTemp('exact-pictures-');
    addTearDown(() => root.delete(recursive: true));
    final transfers = FileTransfers();
    var status = 200;
    var type = 'image/png';
    var reads = 0;
    var closeDuringRead = false;
    transfers.send = (bytes) async {
      final frame = ByteFrame.decode(bytes);
      if (frame.kind != ByteFrameKind.open) return;
      reads++;
      final head = jsonDecode(utf8.decode(frame.payload)) as Map;
      expect(head['method'], 'GET');
      expect(head['path'], ConduitHttpRoutes.file('garden', 'iris'));
      Future<void> reply(ByteFrameKind kind, Uint8List data) => transfers
          .receive(ByteFrame(frame.stream, kind, payload: data).encode());
      await reply(
        ByteFrameKind.responseHead,
        utf8.encode(
          jsonEncode({
            'status': status,
            'headers': {'content-type': type},
          }),
        ),
      );
      await reply(ByteFrameKind.chunk, Uint8List.fromList([137, 80, 78, 71]));
      if (closeDuringRead) await transfers.closeImage();
      await reply(ByteFrameKind.chunk, Uint8List.fromList([13, 10, 26, 10]));
      await reply(ByteFrameKind.end, Uint8List(0));
    };
    Future<Map> load([String id = 'iris']) async => jsonDecode(
      await transfers.preview({
        'localRoot': root.path,
        'account': 'garden',
        'file': id,
      }),
    ) as Map;
    expect((await load('other/leaf'))['error'], isNotNull);
    expect(reads, 0);
    final result = await load();
    final path = result['result']['path'] as String;
    expect(path, matches(r'^app:/tmp/previews/view-[a-z0-9-]+\.png$'));
    final file = File(path.replaceFirst('app:/tmp', root.path));
    expect(await file.readAsBytes(), [137, 80, 78, 71, 13, 10, 26, 10]);
    await transfers.closeImage();
    expect(await file.parent.list().isEmpty, isTrue);
    closeDuringRead = true;
    expect((await load())['error'], isNotNull);
    expect(await file.parent.list().isEmpty, isTrue);
    closeDuringRead = false;
    type = 'text/html';
    expect((await load())['error'], isNotNull);
    type = 'image/png';
    status = 404;
    expect((await load())['error'], isNotNull);
    expect(await file.parent.list().isEmpty, isTrue);
  });
}
