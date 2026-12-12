@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

/// The frame format against its case file, which the phone's Swift client
/// runs too (`ByteRoutesTests.swift`): one truth for both sides.
void main() {
  final cases = jsonDecode(
    File('test/fixtures/byte_frames.json').readAsStringSync(),
  ) as Map<String, Object?>;

  Uint8List bytesOf(Map<String, Object?> entry) {
    final hex = entry['bytes']! as String;
    final zeros = entry['zeros'] as int? ?? 0;
    return Uint8List.fromList([
      for (var at = 0; at < hex.length; at += 2)
        int.parse(hex.substring(at, at + 2), radix: 16),
      ...List<int>.filled(zeros, 0),
    ]);
  }

  test('the header and the largest chunk are the case file\'s', () {
    expect(ByteFrame.headerLength, cases['headerLength']);
    expect(ByteFrame.maxChunk, cases['maxChunk']);
  });

  for (final entry in (cases['frames']! as List).cast<Map<String, Object?>>()) {
    test('${entry['name']}', () {
      final bytes = bytesOf(entry);
      final frame = ByteFrame.decode(bytes);
      expect(frame.stream, entry['stream']);
      expect(frame.kind.name, entry['kind']);
      expect(frame.flags, entry['flags']);
      expect(frame.payload, bytesOf({'bytes': entry['payload']}));
      final encoded = ByteFrame(
        frame.stream,
        frame.kind,
        payload: frame.payload,
        flags: frame.flags,
      ).encode();
      expect(encoded, entry['encodes'] == true ? bytes : isNot(bytes));
    });
  }

  for (final entry
      in (cases['malformed']! as List).cast<Map<String, Object?>>()) {
    test('refused: ${entry['name']}', () {
      expect(
        () => ByteFrame.decode(bytesOf(entry)),
        throwsA(isA<FormatException>()),
      );
    });
  }

  test('a chunk of the largest size goes, and one byte more is refused', () {
    final max = cases['maxChunk']! as int;
    final largest = ByteFrame(
      1,
      ByteFrameKind.chunk,
      payload: Uint8List(max),
    ).encode();
    expect(ByteFrame.decode(largest).payload.length, max);
    expect(
      () => ByteFrame(
        1,
        ByteFrameKind.chunk,
        payload: Uint8List(max + 1),
      ).encode(),
      throwsA(isA<StateError>()),
    );
  });
}
