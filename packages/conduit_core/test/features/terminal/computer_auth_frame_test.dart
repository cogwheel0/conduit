import 'dart:convert';
import 'dart:math';

import 'package:conduit_core/features/terminal/services/computer_auth_frame.dart';
import 'package:test/test.dart';

/// The rule the scan must keep: Dart's decoder reads the frame as an object
/// typed `auth`, or refuses it.
bool decodedAsAuth(String text) {
  try {
    final decoded = jsonDecode(text);
    return decoded is Map && decoded['type'] == 'auth';
  } on FormatException {
    return true;
  }
}

void main() {
  const frames = {
    '{"type":"auth"}': true,
    r'{"type":"\u0061uth","token":"t"}': true,
    r'{"typ\u0065":"auth"}': true,
    ' {\n\t"type" :\r "auth" } ': true,
    '{"type":"auth","n":NaN}': true,
    '{"type":"key","type":"auth"}': true,
    '{"type":"auth","type":"key"}': false,
    '{"type":"auth","type":{"a":1}}': false,
    '{"type":["auth"]}': false,
    '{"type":"key","data":{"type":"auth"}}': false,
    '[{"type":"auth"}]': false,
    '"auth"': false,
    '{"type":"aut"}': false,
    '{"type":"authh"}': false,
    '{"type":"key","code":"auth"}': false,
    r'{"type":"k\u0065y","text":"\"auth\""}': false,
    '{"type":"key"} x': true,
    '{"type":"key",}': true,
    '{"type":"key","n":01}': true,
  };

  test('reads a frame as the decoder would', () {
    for (final MapEntry(key: text, value: auth) in frames.entries) {
      expect(decodedAsAuth(text), auth, reason: 'table: $text');
      expect(readsAsAuthFrame(text), auth, reason: text);
    }
  });

  test('agrees with the decoder on mangled frames', () {
    final random = Random(1878);
    final pieces = [
      ...frames.keys,
      ...r'{}[]",:\ 0123456789-+.eE u0061 true false null NaN'.split(''),
    ];
    for (var n = 0; n < 50000; n++) {
      var text = frames.keys.elementAt(random.nextInt(frames.length));
      for (var edits = random.nextInt(6); edits > 0; edits--) {
        final at = random.nextInt(text.length + 1);
        final piece = pieces[random.nextInt(pieces.length)];
        text = random.nextBool() || at == text.length
            ? text.substring(0, at) + piece + text.substring(at)
            : text.substring(0, at) + text.substring(at + 1);
      }
      expect(readsAsAuthFrame(text), decodedAsAuth(text), reason: text);
    }
  });

  test('a large escaped, deeply nested frame is read in one pass', () {
    const depth = 200000;
    final text =
        '{"type":"key","text":"${r'\n' * 500000}",'
        '"data":${'[{"type":"auth"},' * depth}1${']' * depth}}';
    expect(readsAsAuthFrame(text), isFalse);
    expect(readsAsAuthFrame('${text.substring(0, text.length - 2)}}'), isTrue);
  });
}
