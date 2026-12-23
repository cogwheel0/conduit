import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/realtime_call/gpt_live_promise.dart';
import 'package:test/test.dart';

const _promises = [
  'On it.',
  'On it. One moment.',
  "One moment, please. I'll check that.",
  "Hang on a second, I'll look it up.",
  "Sure, I'll check that.",
  'Okay. Let me look that up for you.',
  'Got it, I’ll add it to your notes…',
  'Checking that now.',
  'Looking it up',
  "Of course! I'm going to create a new note about the shelf.",
  "Sure, I'll schedule it for 10:30.",
  "Sure, I'll schedule it for 10.30.",
  "I'll book a table at seven tomorrow.",
  "I'll check https://example.com/?q=shelf now.",
  "I'll add three eggs to your list.",
  "I'll send you the draft.",
  "I'll send it to you.",
  "I'll set it up.",
  "I'll set up a reminder for tomorrow.",
  "I'm going to search the web for that.",
  "I'll check on that.",
  "Let me check your calendar for Friday. One moment.",
  "I'll take a look at the draft.",
  "I'll check once more for you.",
  "I'll check if the shop is open.",
  "Once I find the file, I'll check it.",
  "After I finish the search, I'll send it.",
  "I'll send it once I've found the address.",
  "I'll draft a follow-up about Zoë's café.",
  "I'll check if it's raining.",
  "I'll look up when the shop opens.",
  "I'll look the address up.",
  "I'll add it to your to-do list.",
  "I'll send it to zoe@example.com.",
];

void main() {
  test('a reply of nothing but promises is one', () {
    for (final reply in _promises) {
      check(because: reply, gptLivePromisesWork(reply)).isTrue();
    }
  });

  test('a sign between two words of a promise ends it', () {
    for (final reply in _promises) {
      for (final space in RegExp(r'(?<![,.!]) ').allMatches(reply)) {
        for (final sign in ['—', '–', '--', '(', '/', '…']) {
          for (final written in [sign, ' $sign', '$sign ', ' $sign ']) {
            final joined = reply.replaceRange(space.start, space.end, written);
            // A slash after the address is part of it.
            if (joined.contains('q=shelf/')) continue;
            check(because: joined, gptLivePromisesWork(joined)).isFalse();
          }
        }
      }
    }
  });

  test('a reply with anything else in it is none', () {
    for (final reply in [
      '',
      'Sure.',
      // Waiting names no work.
      'One moment.',
      'One moment, please',
      'Sure, one moment.',
      'Hold on.',
      'Hang on a second.',
      'Give me a sec.',
      // Answers.
      "I've created the note.",
      'Let me check. Seven times eight is fifty-six.',
      'Let me check: seven times eight is fifty-six.',
      'Let me check, fifty-six.',
      "Let me check that. It's fifty-six.",
      'Checking means looking twice.',
      "I'll check the shelf. Done.",
      'One moment is all it takes.',
      // What the voice does itself.
      "I'll switch to Spanish.",
      "I'll run you through it.",
      'Let me get this straight.',
      // Conditions.
      "I'll send it, but I need permission first.",
      "I'll send it, I just need your okay.",
      "I'll send it after I get approval.",
      "After I get the green light, I'll send it.",
      "After you confirm, I'll send it.",
      "I'll send it once you confirm.",
      "I'll send it if you give me permission.",
      "I'll send it if you'd like.",
      "With your okay, I'll send it.",
      "I'll need your approval, then I'll send it.",
      "I'll send it as soon as that's confirmed.",
      "I'll send it at your say-so.",
      "I'll send it on your signal.",
      "I'll send it after I ask the user.",
      "I'll send the draft pending approval.",
      "I'll send the draft upon confirmation.",
      "I'll send the draft in case Anna agrees.",
      "Once I read your next message, I'll send it.",
      "Once I find your answer, I'll send it.",
      "I'll send it for the go ahead.",
      "I'll send it for your agreement.",
      "I'll send it in the event Anna agrees.",
      "I'll send it in the event of rain.",
      "I'll check when Anna agrees.",
      "I'll send the draft—if requested.",
      "I'll send the draft – if requested.",
      "I'll send the draft--if requested.",
      "I'll send the draft-if requested.",
      "I'll send the draft (if requested).",
      "I'll send the draft(if requested).",
      "I'll send the draft/if requested.",
      "I'll send the draft…if requested.",
      "I'll send the draft.If requested.",
      "I'll send the draft:if requested.",
      "I'll send the draft before noon if Anna agrees.",
      "Tell me yes and I'll send it.",
      "I'll check if you have mail.",
      // Questions.
      'Which shelf should I check?',
      "I'll check the shelf?",
      "I'll check the shelf. Which one?",
      "I'll send it, okay?",
      // Refusals and holding off.
      "Hold on, I'm not sending it yet.",
      "I'll check, but I can't send it.",
      "I can't check that.",
      "I won't send it.",
      "I'll check it, not send it.",
      "I'll not send it.",
      'On it, but not yet.',
      "I'll send it, I haven't checked it.",
      'Hold on to the receipt.',
      // Apologies.
      "I'm sorry, I couldn't find it.",
      "Sorry about that. Let me check why it failed.",
      // Offers.
      "If you want, I'll check.",
      'I can look that up for you.',
      "Would you like me to check? I'll look it up.",
      "I'll check it whenever you're ready.",
      // Second thoughts and further clauses.
      "I'll check the draft and wait for you.",
      "I'll check it first.",
      "I'll get back to you.",
      "Let me check that before I send it.",
    ]) {
      check(because: reply, gptLivePromisesWork(reply)).isFalse();
    }
  });
}
