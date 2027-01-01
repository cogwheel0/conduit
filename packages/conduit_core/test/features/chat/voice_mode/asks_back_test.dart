import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/voice_mode/asks_back.dart';
import 'package:test/test.dart';

void main() {
  test('only an answer that ends with a question asks back', () {
    for (final (answer, asks) in [
      ('The ferry leaves at six. Shall I set a reminder?', true),
      ('The ferry leaves at six.\n\n**Which pier do you mean?** 🙂\n', true),
      ('Which pier?\n\n- North\n- South\n', true),
      ('Which pier?\n1. North\n2. South', true),
      ('Meinst du „den am Hafen?“', true),
      ('Do you mean this one? [2]', true),
      ('要我提醒你吗？', true),
      ('هل تريد تذكيرا؟', true),
      ('お知らせしましょうか。', true),
      ('The ferry leaves at six.', false),
      ('Why six? Because of the tide.', false),
      ('Bring:\n- a coat\n- a map', false),
      ('See https://tides.example/?pier=north', false),
      ('', false),
    ]) {
      check(because: answer, asksBack(answer)).equals(asks);
    }
  });
}
