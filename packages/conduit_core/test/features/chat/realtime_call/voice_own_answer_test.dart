import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/realtime_call/voice_own_answer.dart';
import 'package:test/test.dart';

void main() {
  const note = 'Create a note about the shelf';
  const day = '**Gym** at seven.\n- Lunch at noon.';

  test('the voice is named as the one who answered, but for small talk', () {
    for (final (asked, reply, shows) in const [
      (note, "I've created the note.", true),
      (note, 'On it.', true),
      (note, 'Done, anything else?', true),
      (note, 'Done - anything else?', true),
      (note, 'Done. Anything else?', true),
      ('How tall is Mount Fuji?', 'About 3,776 metres.', true),
      // The go-ahead for work, and small talk with work behind it.
      ('Yes', 'Sent.', true),
      ('Okay.', 'Sent.', true),
      ('Good night', 'The lights are off.', true),
      ('Thanks, now send it', 'Sent.', true),
      ('Say that again', 'Gym at seven, and I sent the draft.', true),
      ('Say that again', 'Gym at seven. I sent the draft.', true),

      ('Thanks!', "You're welcome.", false),
      ('Hi there. Good morning!', 'Hello!', false),
      ('Vielen Dank, tschüss', 'Bis bald!', false),
      ('Merci beaucoup !', 'Avec plaisir.', false),
      ('ありがとうございます。', 'どういたしまして。', false),
      ('謝謝', '不客氣。', false),
      (note, 'Which shelf should I use?', false),
      (note, '哪个架子？', false),
      ('Say that again', 'Gym at seven. Lunch at noon!', false),
      ('Say that again', 'lunch at noon', false),
      (note, '', false),
      ('', 'Hello, how can I help?', false),
    ]) {
      check(
        because: '$asked -> $reply',
        voiceAnsweredAlone(asked: asked, reply: reply, lastAnswer: day),
      ).equals(shows);
    }
  });
}
