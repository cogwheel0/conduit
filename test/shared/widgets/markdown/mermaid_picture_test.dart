import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/markdown/mermaid_picture.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  List<String> linesOf(String svg, String first) => [
    for (final line
        in RegExp('<text [^>]*>((?:<tspan[^>]*>[^<]*</tspan>)*)</text>')
            .allMatches(svg)
            .map((text) => text[1]!)
            .firstWhere((text) => text.contains('>$first'))
            .split('</tspan>'))
      if (line.isNotEmpty) line.substring(line.indexOf('>') + 1),
  ];

  test('a label that is wrapped in its shape is written on as many lines', () {
    const long = 'The ferry waits at the pier until dusk';
    final svg = mermaidPicture(
      'flowchart TD\n  A[$long] --> B[Lamp<br/>room]',
      dark: false,
    ).svg;
    final lines = linesOf(svg, 'The');
    check(lines.length).isGreaterThan(1);
    check(lines.join(' ')).equals(long);
    // A break of the diagram's own, and no other.
    check(linesOf(svg, 'Lamp')).deepEquals(['Lamp', 'room']);
  });

  test('a shape is as wide as the font its text is painted in asks for', () async {
    double width() => mermaidPicture(
      'flowchart TD\n  A[HARBOURMASTER]',
      dark: false,
    ).size.width;
    final before = width();
    // The picture names a list of fonts, so it is painted in none of them, also
    // where the device has one.
    final font = File('test/assets/fonts/Roboto.ttf').readAsBytesSync();
    await (FontLoader(
      'trebuchet ms',
    )..addFont(Future.value(ByteData.sublistView(font)))).load();
    check(width()).equals(before);
  });
}
