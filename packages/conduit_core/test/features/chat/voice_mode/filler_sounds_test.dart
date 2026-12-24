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
}
