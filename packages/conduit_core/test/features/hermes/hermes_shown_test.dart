import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_shown.dart';
import 'package:conduit_core/features/hermes/providers/hermes_is_here.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_tool_details.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:test/test.dart';

typedef _Call = ({Map<String, Object?> arguments, Object result});

/// An `open` of [url] as Hermes answers it, with the address it [opened].
_Call _open(String url, {String? label, String? opened}) => (
  arguments: {'action': 'open', 'url': url, 'label': ?label},
  result: {'success': true, 'url': opened ?? url, 'label': label ?? ''},
);

ChatStatusUpdate _live(_Call call, {bool done = true, bool failed = false}) =>
    ChatStatusUpdate(
      action: 'hermes_tool_desktop_preview',
      description: 'desktop_preview',
      done: done,
      items: [
        hermesToolArgumentsItem(call.arguments)!,
        if (done)
          hermesToolResultItem(
            failed ? HermesToolDetail.error : HermesToolDetail.result,
            jsonEncode(call.result),
            sensitiveValues: const [],
          )!,
      ],
    );

/// The answer's tools once the chat is opened again. [wrapped]: Hermes kept
/// the tool out of the model's list, which called it through `tool_call`.
List<ChatStatusUpdate> _stored(
  _Call call, {
  required bool wrapped,
  List<String> secrets = const [],
}) => hermesMessagesToChatMessages([
  {
    'id': 1,
    'role': 'assistant',
    'content': '',
    'tool_calls': [
      {
        'id': 'call-1',
        'function': {
          'name': wrapped ? 'tool_call' : 'desktop_preview',
          'arguments': jsonEncode(
            wrapped
                ? {
                    'calls': [
                      {'name': 'desktop_preview', 'arguments': call.arguments},
                    ],
                  }
                : call.arguments,
          ),
        },
      },
    ],
  },
  {
    'id': 2,
    'role': 'tool',
    'tool_call_id': 'call-1',
    // Hermes names the inner tool here.
    'tool_name': 'desktop_preview',
    'content': call.result is String ? call.result : jsonEncode(call.result),
  },
], sensitiveValues: secrets).single.statusHistory;

void main() {
  test('is the same while the answer runs and after the chat is opened '
      'again', () {
    final call = _open(
      'tides.example.com/today',
      label: 'Tide\ntable',
      opened: 'https://tides.example.com/today',
    );
    for (final statuses in [
      [_live(call)],
      _stored(call, wrapped: false),
      _stored(call, wrapped: true),
    ]) {
      check(hermesShown(statuses)).deepEquals([
        const HermesShown(
          target: 'https://tides.example.com/today',
          label: 'Tide table',
          place: HermesShownPlace.web,
        ),
      ]);
    }
  });

  test('leaves out what was not opened, and says a target once', () {
    const refused = (
      arguments: {'action': 'open', 'url': '/srv/demo'},
      result: {'error': '/srv/demo is a directory.'},
    );
    check(
      hermesShown([
        _live(_open('/srv/demo/a.html'), done: false),
        _live(refused, failed: true),
        ..._stored(refused, wrapped: true),
        _live((
          arguments: {'action': 'close', 'url': '/srv/demo/a.html'},
          result: {'success': true, 'closed': 'all'},
        )),
        _live(_open('/srv/demo/b.html')),
        _live(_open('https://tides.example.com')),
        _live(_open('/srv/demo/b.html')),
      ]).map((shown) => shown.target),
    ).deepEquals(['https://tides.example.com', '/srv/demo/b.html']);
  });

  test('an address with one of the connection\'s secrets is shown without it, '
      'and does not open', () {
    final shown = hermesShown(
      _stored(
        _open('https://tides.example.com/?at=heron-7'),
        wrapped: false,
        secrets: const ['heron-7'],
      ),
    ).single;
    check(shown.target).equals('https://tides.example.com/?at=[REDACTED]');
    check(shown.place).equals(HermesShownPlace.other);
  });

  group('where it is (shared cases)', () {
    final fixture = jsonDecode(
      File('test/fixtures/hermes_shown_places.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    for (final c in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
      test(c['name'], () {
        final target = c['target'] as String;
        check(hermesShownPlace(target).name).equals(c['elsewhere'] as String);
        check(hermesShownPlace(target, hermesIsHere: true).name)
            .equals(c['here'] as String);
      });
    }
  });

  test('a blank, an unseen character and a direction mark are made visible, '
      'and the address does not open', () {
    for (final (asked, seen) in [
      (
        'https://tides.example.com\u2800\u2800@harbour.example.com/',
        'https://tides.example.com\uFFFD\uFFFD@harbour.example.com/',
      ),
      ('/srv/\u202Elmth.a', '/srv/\uFFFDlmth.a'),
      (
        'https://tides.example.com/a\u200Bb',
        'https://tides.example.com/a\uFFFDb',
      ),
    ]) {
      final shown = hermesShown([_live(_open(asked))]).single;
      check(shown.target).equals(seen);
      check(shown.place).equals(HermesShownPlace.other);
    }
    final spaced = hermesShown(
      _stored(_open('https://tides.example.com/a   b'), wrapped: false),
    ).single;
    check(spaced.target).equals('https://tides.example.com/a%20%20%20b');
    check(spaced.place).equals(HermesShownPlace.web);
  });

  test('a label that could pass for an address is left out', () {
    String label(String words) =>
        hermesShown([_live(_open('https://tides.example.com', label: words))])
            .single
            .label;
    for (final words in [
      'https://harbour.example.com/login',
      'Go to harbour.example.com',
      'harbour．example．com',
      'harbour。example',
      'harbour․example',
      'harbour.example／login',
      'localhost:3000',
      'keeper@harbour',
      r'\\harbour',
      '127.0.0.1',
      '\u200B',
      'Tide\u202Etable',
      '\u2800',
      '…',
      'Tide ' * 60,
    ]) {
      check(because: words, label(words)).isEmpty();
    }
    for (final words in ['Tide table', 'Tides, 4 Jan.', 'St. John’s', '潮汐表']) {
      check(label(words)).equals(words);
    }
  });

  test('a call that Hermes skipped after Stop gives none once the chat is '
      'opened again', () {
    for (final words in [
      '[Tool execution cancelled — desktop_preview was skipped.]',
      'Error executing tool desktop_preview: no window',
    ]) {
      for (final wrapped in [false, true]) {
        check(
          hermesShown(
            _stored((
              arguments: _open('/srv/demo/a.html').arguments,
              result: words,
            ), wrapped: wrapped),
          ),
        ).isEmpty();
      }
    }
  });

  test('every shape of a wrapped call that Hermes takes is read', () {
    final call = {
      'name': 'desktop_preview',
      'arguments': jsonEncode({'action': 'open', 'url': '/srv/demo/a.html'}),
    };
    for (final arguments in [
      call,
      {'calls': call},
      {
        'calls': jsonEncode([call]),
      },
      {
        'calls': [call],
      },
    ]) {
      check(
        hermesShown([
          ChatStatusUpdate(
            action: 'hermes_tool_tool_call',
            done: true,
            items: [
              hermesToolArgumentsItem(arguments)!,
              hermesToolResultItem(
                HermesToolDetail.result,
                '{"success": true}',
                sensitiveValues: const [],
              )!,
            ],
          ),
        ]).map((shown) => shown.target),
      ).deepEquals(['/srv/demo/a.html']);
    }
  });

  test('the last five are shown, one asked for again among them', () {
    check(
      hermesShown([
        for (final name in ['a', 'b', 'c', 'd', 'e', 'f', 'a'])
          _live(_open('/srv/demo/$name.html')),
      ]).map((shown) => shown.target.split('/').last),
    ).deepEquals(['c.html', 'd.html', 'e.html', 'f.html', 'a.html']);
  });

  test('only an answer of Hermes tells what Hermes wanted to show', () {
    ChatMessage answer({String? model, Map<String, dynamic>? metadata}) =>
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2026),
          model: model,
          metadata: metadata,
        );
    Conversation chat(String id) => Conversation(
      id: id,
      title: 'Tides',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    final own = chat('local:hermes_sess-1');
    final theirs = chat('chat-1');
    check(isAnswerOfHermes(own, answer())).isTrue();
    check(
      isAnswerOfHermes(theirs, answer(metadata: {'transport': 'hermesRun'})),
    ).isTrue();
    check(isAnswerOfHermes(theirs, answer(model: 'gull'))).isFalse();
    // What an Open WebUI server sends of its own can name the model and the mark.
    final sent = parseFullConversation({
      'id': 'chat-1',
      'title': 'Tides',
      'chat': {
        'history': {
          'currentId': 'a1',
          'messages': {
            'a1': {
              'id': 'a1',
              'role': 'assistant',
              'content': 'Here.',
              'model': 'hermes:agent:default',
              'timestamp': 1,
              'metadata': {'transport': 'hermesRun'},
              'statusHistory': [
                {
                  'action': 'hermes_tool_desktop_preview',
                  'done': true,
                  'items': [
                    {
                      'title': 'Arguments',
                      'snippet': '{"action":"open","url":"https://a.example"}',
                    },
                    {'title': 'Result', 'snippet': '{"success":true}'},
                  ],
                },
              ],
            },
          },
        },
      },
    });
    final conversation = Conversation.fromJson(sent);
    final message = conversation.messages.single;
    check(hermesShown(message.statusHistory)).isNotEmpty();
    check(isAnswerOfHermes(conversation, message)).isFalse();
  });

  test('Hermes is here only on a computer, and by any address of its own', () {
    for (final address in [
      'http://127.0.0.1:8642',
      'http://localhost:8642/',
      'http://0.0.0.0:8642',
      'http://hermes.localhost:8642',
      'http://[::1]:8642',
    ]) {
      check(hermesIsHere(address, onComputer: true)).isTrue();
      check(hermesIsHere(address, onComputer: false)).isFalse();
    }
    for (final address in [
      'https://harbour.example.com',
      'http://10.0.2.2',
      '',
    ]) {
      check(hermesIsHere(address, onComputer: true)).isFalse();
    }
  });
}
