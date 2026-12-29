import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/web_embed/page_message.dart';
import 'package:test/test.dart';

void main() {
  final cases = jsonDecode(
    File('test/fixtures/web_embed/page_messages.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  String? words(Object? of) => switch (of) {
    {'text': final String text, 'times': final int times} => text * times,
    _ => of as String?,
  };

  test('a message is no longer than every UI holds it to', () {
    expect(cases['maxLength'], kPageMessageMaxChars);
  });

  for (final item in cases['cases'] as List) {
    final each = item as Map<String, dynamic>;
    test(each['name'], () {
      final messages = PageMessages();
      PageMessageQuestion? open;
      for (final item in each['steps'] as List) {
        final step = item as Map<String, dynamic>;
        if (step['gone'] == true) {
          messages.gone(open!);
          continue;
        }
        final chat = step['chat'] as String?;
        final canSend = step['canSend'] as bool;
        if (step['ask'] case final String page) {
          final question = messages.ask(
            page: page,
            text: words(step['fill'] ?? step['text']),
            chat: chat,
            canSend: canSend,
          );
          expect(question?.text, words(step['shows']), reason: '$step');
          open = question ?? open;
        } else {
          final sent = messages.answered(
            open!,
            send: step['answer'] == 'send',
            chat: chat,
            canSend: canSend,
          );
          expect(sent, words(step['sends']), reason: '$step');
        }
      }
    });
  }

  group('a request', () {
    final messages = PageMessages();
    late List<String> sent;
    setUp(() => sent = []);

    Future<bool> request(
      Future<bool?> Function(String text) confirm, {
      bool taken = true,
      Object? page,
      Future<void>? pageGone,
    }) => messages.request(
      page: page ?? Object(),
      text: 'Show June',
      chat: () => 'c1',
      sender: () => (text) async {
        sent.add(text);
        return taken;
      },
      confirm: confirm,
      pageGone: pageGone ?? Completer<void>().future,
    );

    test('says whether the chat took it', () async {
      expect(await request((_) async => true), isTrue);
      expect(await request((_) async => true, taken: false), isFalse);
      expect(sent, ['Show June', 'Show June']);
      expect(await request((_) async => false), isFalse);
      expect(sent, hasLength(2));
    });

    test('whose question could not be shown sends nothing, and holds up no '
        'other', () async {
      await expectLater(
        request((_) => throw StateError('no window')),
        throwsStateError,
      );
      expect(sent, isEmpty);
      expect(await request((_) async => true), isTrue);
    });

    test('whose question goes without an answer sends nothing, and its page may '
        'ask again', () async {
      final page = Object();
      expect(await request((_) async => null, page: page), isFalse);

      // The question never comes back, or only once its page is gone.
      final (answer, gone) = (Completer<bool?>(), Completer<void>());
      final asked = request(
        (_) => answer.future,
        page: page,
        pageGone: gone.future,
      );
      expect(await request((_) async => true), isFalse);
      gone.complete();
      expect(await asked, isFalse);
      answer.complete(true);
      await pumpEventQueue();
      expect(sent, isEmpty);

      expect(await request((_) async => true, page: page), isTrue);
    });
  });
}
