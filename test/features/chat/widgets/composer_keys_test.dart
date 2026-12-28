import 'package:conduit/features/chat/widgets/composer_keys.dart';
import 'package:flutter_test/flutter_test.dart';

/// A channel beside its thread: two message boxes on one page.
void main() {
  test('the keys go to the box that has or had the cursor, else to the last '
      'one opened', () {
    final keys = ComposerKeysRegistry();
    final done = <String>[];
    var threadShows = true;
    ComposerKeysPlace box(String name, bool Function() onScreen) => keys.add((
      onScreen: onScreen,
      focus: () => done.add(name),
      dictate: () {},
      call: () {},
    ));
    void press() => keys.shown?.focus();

    final channel = box('channel', () => true);
    final thread = box('thread', () => threadShows);
    press();
    channel.used();
    press();
    // One opened since has not had the cursor yet.
    box('another', () => true);
    press();
    thread.used();
    press();
    threadShows = false;
    press();
    channel.leave();
    channel.used();
    press();
    expect(done, [
      'thread',
      'channel',
      'channel',
      'thread',
      'channel',
      'another',
    ]);
  });
}
