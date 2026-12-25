import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/voice_mode/filler_sounds.dart';
import 'package:test/test.dart';

void main() {
  for (final (transcript, ignored) in const [
    ('Ah.', true),
    ('ah', true),
    ('UH!', true),
    ('Um…', true),
    ('hm?', true),
    ('Hmm.', true),
    ('Ahhh', true),
    ('Um, uh.', true),
    ('  "Ah," hm - um.\n', true),
    ('', false),
    ('...', false),
    // Answers that start like a sound or are built from one.
    ('uh-huh', false),
    ('Uh-uh.', false),
    ('Uh‑uh.', false),
    ('Aha!', false),
    ('Hum', false),
    ('A', false),
    ('Oh.', false),
    ('No.', false),
    ('Um, yes.', false),
    ('Ah, 5', false),
    ('Um 👍', false),
    ('ああ', false),
    ('嗯', false),
    ('Ähm', false),
    ('Эм', false),
  ]) {
    test('"${transcript.trim()}" is ${ignored ? 'ignored' : 'a turn'}', () {
      check(isOnlyFillerSounds(transcript)).equals(ignored);
    });
  }

  // By the language this device's recognizer listens in.
  for (final (language, ignored, turns) in const [
    (
      'en-US',
      ['Oh.', 'OH!', 'Eh?', 'Mm.', 'Mmm', 'Er…', 'Erm', 'Uhm.', 'Oh, um.'],
      [
        'A',
        'Mm-hm.',
        'Mm hm.',
        'Mm hmm',
        'Uh-huh',
        'Uh-uh',
        'Oh no',
        'O',
        'M',
        'No.',
        'Oh 👍',
      ],
    ),
    (
      'de_AT',
      ['Äh.', 'Ähm', 'Öh', 'Öhm.', 'Oh.', 'Mm', 'Hm, äh', 'Hm, mm'],
      ['Ja', 'Ach', 'Mhm', 'Mm hm', 'Eh', 'Er', 'Äh, ja'],
    ),
    ('fr-FR', ['Euh…', 'Heu', 'Oh !', 'Ah'], ['Hein ?', 'Eh', 'Eu', 'Bah']),
    ('nl', ['Eh', 'Ehm', 'Uhm', 'Euh'], ['Hè?', 'Ja', 'Er']),
    ('cs-CZ', ['Ehm.'], ['Jo', 'No', 'Eh', 'A']),
    ('sk-SK', ['Ehm.'], ['No', 'Áno', 'Eh', 'A']),
    ('pl-PL', ['Yyy', 'Eee', 'Ehm', 'Mmm'], ['No', 'Y', 'E', 'Eh', 'A']),
    ('it-IT', ['Ehm', 'Uhm', 'Mmm'], ['Eh.', 'È', 'E', 'O', 'Oh']),
    ('es-ES', ['Ehm', 'Em…', 'Mmm'], ['¿Eh?', 'E', 'O', 'Oh', 'Este']),
    (
      'ru-RU',
      ['Э', 'Эээ…', 'Эм', 'Хм.', 'Гм', 'Мм', 'Ah'],
      ['А', 'А?', 'Ага', 'Да', 'И', 'Мм хм'],
    ),
    // "Um" is Portuguese for "one".
    ('pt-BR', ['Ah', 'Uh', 'Hm'], ['Um.', 'É', 'E', 'O', 'Eh', 'Uhum']),
    ('ja-JP', ['Ah'], ['うん', 'ああ', 'えー']),
    ('ko-KR', ['Hm'], ['어', '응']),
    ('zh-Hant-TW', ['Um'], ['嗯', '喔', '啊']),
    (null, ['Ah', 'Um'], ['Oh', 'Eh', 'Mm', 'Er', 'Äh', 'Euh', 'Эм']),
  ]) {
    test('sounds and turns in ${language ?? 'no known language'}', () {
      for (final (texts, expected) in [(ignored, true), (turns, false)]) {
        for (final text in texts) {
          check(
            because: text,
            isOnlyFillerSounds(text, language: language),
          ).equals(expected);
        }
      }
    });
  }
}
