part of 'hermes_asked_again_test.dart';

/// A message sent right after a question was asked again: Hermes runs nothing until it has
/// cut its session for that question, and would take the message at once.
void _messagesBehindACut() {
  for (final authority in [false, true]) {
    for (final edits in [false, true]) {
      group('a message right behind ${edits ? 'an edit' : 'a Regenerate'}, over '
          '${authority ? 'a session authority' : 'the legacy wire'},', () {
        final question = edits ? 'Juice?' : 'Drinks?';
        const stored = ['Snacks?', 'Rolls.', 'Drinks?', 'Lemonade.'];

        /// Asked again, with the message behind it once that shows.
        Future<(_Chat, Future<bool>)> pressed({
          void Function(_Hermes hermes)? before,
        }) async {
          final chat = await _Chat.opened(authority: authority);
          before?.call(chat.hermes);
          chat.app.read(hermesActiveSessionProvider.notifier).set('stored-1');
          final answers = Completer<void>();
          chat.app.listen(isChatStreamingProvider, (_, streams) {
            if (streams && !answers.isCompleted) answers.complete();
          });
          (edits ? chat.edit(question) : chat.regenerate()).ignore();
          await answers.future;
          return (chat, chat.sendsNext('And ice?'));
        }

        test('waits for the new answer', () async {
          final (chat, sent) = await pressed();
          await pumpEventQueue();
          final hermes = chat.hermes;
          check(await sent).isTrue();
          check(hermes.rows).deepEquals(['Snacks?', 'Rolls.', question]);
          check(hermes.waiting).deepEquals(['And ice?']);
          hermes
            ..says('Water.')
            ..ends();
          await pumpEventQueue();
          check(hermes.rows).deepEquals([
            'Snacks?',
            'Rolls.',
            question,
            'Water.',
            'And ice?',
          ]);
        });

        test('goes behind the old one where Hermes takes no cut', () async {
          final (chat, sent) = await pressed(
            before: (hermes) => hermes.refusesCuts = true,
          );
          await pumpEventQueue();
          check(await sent).isTrue();
          check(chat.hermes.rows).deepEquals([...stored, 'And ice?']);
        });

        test('goes all the same after a Stop', () async {
          final (chat, sent) = await pressed();
          chat.app.read(stopGenerationProvider)();
          await pumpEventQueue();
          check(await sent).isTrue();
          check(
            [...chat.hermes.rows, ...chat.hermes.waiting].last,
          ).equals('And ice?');
        });

        test('waits for it in a chat that was left', () async {
          final (chat, sent) = await pressed();
          chat.app.read(activeConversationProvider.notifier).set(null);
          await pumpEventQueue();
          // Whether the chat is still open is all that it says.
          await sent;
          check(
            [...chat.hermes.rows, ...chat.hermes.waiting].last,
          ).equals('And ice?');
        });
      });
    }
  }
}
