@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  final lines = File('CHANGED_EVENTS.md').readAsLinesSync();
  final ordering = lines.indexOf('## Cross-client ordering');

  test('each *.changed event has exactly one publication rule', () {
    final rows = lines.take(ordering);
    final names = RegExp(r'^\| `([\w.]+)` \| .+ \|$');
    expect(
      [
        for (final row in rows)
          if (names.firstMatch(row) case final match?) match[1],
      ],
      unorderedEquals(
        ConduitEvents.all.where((name) => name.endsWith('.changed')),
      ),
    );
  });

  test('each protocol event has exactly one ordering classification', () {
    expect(ordering, isNonNegative);
    final table = lines
        .skip(ordering + 1)
        .where((line) => line.startsWith('|'));
    expect(table.first, '| Event | Class | Depends on order with |');
    final names = <String>[];
    for (final row in table.skip(2)) {
      final cells = row.split('|').map((cell) => cell.trim()).toList();
      expect(cells, hasLength(5), reason: row);
      expect(
        cells[2],
        isIn(['Boundary', 'Turn', 'Refetch', 'Pair', 'Scoped']),
        reason: row,
      );
      expect(cells[3], isNotEmpty, reason: row);
      names.add(cells[1]);
    }
    expect(names, unorderedEquals(ConduitEvents.all.map((name) => '`$name`')));
  });

  test(
    'voice.changed follows every progress callback, failure and deletion',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final bus = EventBus();
      final seen = <VoiceModels>[];
      bus.attach('window', (event) {
        expect(event.event, ConduitEvents.voiceChanged);
        seen.add(VoiceModels.fromJson(event.payload));
      });
      final voice = VoiceService(container, events: bus, local: _Download());
      voice.downloadModel('small');
      await Future<void>.value();
      expect(seen.map((m) => m.models.single.receivedBytes), [1, 2, null]);
      expect(seen.map((m) => m.failure), [null, null, 'checksum']);
      voice.deleteModel('small');
      expect(seen, hasLength(4));
    },
  );
}

final class _Download implements LocalTranscriber {
  @override
  bool get available => false;
  @override
  List<LocalSpeechModel> get models => const [
    LocalSpeechModel(id: 'small', name: 'Small', sizeBytes: 2),
  ];
  @override
  bool isDownloaded(String modelId) => false;
  int? received;
  @override
  int? receivedBytes(String modelId) => received;
  @override
  Future<void> download(
    String modelId, {
    required void Function() onProgress,
  }) async {
    for (final bytes in [1, 2]) {
      received = bytes;
      onProgress();
    }
    received = null;
    throw StateError('synthetic checksum mismatch');
  }

  @override
  void delete(String modelId) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
