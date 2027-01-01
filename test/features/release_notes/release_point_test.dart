import 'package:checks/checks.dart';
import 'package:conduit/features/release_notes/utils/release_point.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const sentence =
      'A long sentence, then another one, and one more that goes on and on';
  for (final (point, title, body) in [
    ('Hold to Talk: turn it on.', 'Hold to Talk', 'Turn it on.'),
    ('Ordner: über das Menü.', 'Ordner', 'Über das Menü.'),
    ('Dossiers : à gauche.', 'Dossiers', 'À gauche.'),
    ('Apple On-Device: 端末上で動きます。', 'Apple On-Device', '端末上で動きます。'),
    ('Hermesをお使いの方へ：4.4.0で直しました。', 'Hermesをお使いの方へ', '4.4.0で直しました。'),
    ('如果你使用 Hermes，请阅读：已修复。', '如果你使用 Hermes，请阅读', '已修复。'),
    ('Widgets: iPhone and iPad.', 'Widgets', 'iPhone and iPad.'),
    ('Open WebUI 0.14: it works.', 'Open WebUI 0.14', 'It works.'),
    // No heading.
    ('no colon here', 'no colon here', ''),
    ('Um 12:30 Uhr: da.', 'Um 12:30 Uhr: da.', ''),
    ('予定は12：30に始まります。', '予定は12：30に始まります。', ''),
    (
      'See https://example.test: there.',
      'See https://example.test: there.',
      '',
    ),
    ('$sentence: so.', '$sentence: so.', ''),
  ]) {
    test(point, () {
      check(splitReleasePoint(point)).equals((title: title, body: body));
    });
  }
}
