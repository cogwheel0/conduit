import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/utils/conversation_citations.dart';
import 'package:test/test.dart';

/// From Open WebUI 0.13.5 an answer can cite `[n]` for a source only an
/// earlier turn carries; its web client finds that source by walking back up
/// the answer's branch (`getCarriedSources`).
void main() {
  ChatSourceReference source(String id, {int? number, String? snippet}) =>
      ChatSourceReference(
        id: id,
        title: id,
        snippet: snippet,
        citationNumber: number,
      );

  ChatMessage turn(
    String id, {
    String? parent,
    String role = 'assistant',
    String content = '',
    List<ChatSourceReference> sources = const <ChatSourceReference>[],
  }) => ChatMessage(
    id: id,
    role: role,
    content: content,
    timestamp: DateTime.utc(2026, 12, 4),
    metadata: <String, dynamic>{'parentId': ?parent},
    sources: sources,
  );

  ChatMessage question(String id, {String? parent}) =>
      turn(id, parent: parent, role: 'user', content: 'And then?');

  /// What [answer] cites from the turns of [messages] before it, as
  /// `id:number`.
  List<String> carried(List<ChatMessage> messages, ChatMessage answer) => [
    for (final s in ConversationCitations([
      ...messages,
      answer,
    ]).carriedSources(answer))
      '${s.id}:${s.citationNumber}',
  ];

  final tides = source('tides', number: 1, snippet: 'First look.');
  final moon = source('moon', number: 2);
  final opening = [
    question('q1'),
    turn('a1', parent: 'q1', sources: [tides, moon]),
    question('q2', parent: 'a1'),
  ];

  test('an answer cites an earlier turn\'s source by its number', () {
    final answer = turn(
      'a2',
      parent: 'q2',
      content: 'Wind [3] turns the tides [1].',
      sources: [source('wind', number: 3)],
    );
    expect(carried(opening, answer), ['tides:1']);
  });

  test('the latest turn holding a number gives its copy, and numbers go in '
      'the order the conversation first held them', () {
    final again = source('tides', number: 1, snippet: 'Second look.');
    final answer = turn(
      'a3',
      parent: 'q3',
      content: 'The moon [2] and the tides [1].',
    );
    final sources = ConversationCitations([
      ...opening,
      turn('a2', parent: 'q2', sources: [again]),
      question('q3', parent: 'a2'),
      answer,
    ]).carriedSources(answer);
    expect(sources.map((s) => '${s.id}:${s.snippet}'), [
      'tides:Second look.',
      'moon:null',
    ]);
  });

  test('earlier sources saved without a number are numbered as the server '
      'numbers them: in turn, after the numbers already used', () {
    final answer = turn(
      'a3',
      parent: 'q3',
      content: 'Kelp [4] and the moon [2].',
      sources: [source('wind', number: 3)],
    );
    expect(
      carried([
        question('q1'),
        turn('a1', parent: 'q1', sources: [source('tides'), source('moon')]),
        question('q2', parent: 'a1'),
        turn(
          'a2',
          parent: 'q2',
          sources: [source('wind', number: 3), source('kelp')],
        ),
        question('q3', parent: 'a2'),
      ], answer),
      ['moon:2', 'kelp:4'],
    );
  });

  test('nothing is carried for a number the answer has itself, one cited '
      'only in code, or one no earlier turn has', () {
    final answer = turn(
      'a2',
      parent: 'q2',
      content: 'Tides [1] and `moon[2]` and gulls [9].',
      sources: [source('own', number: 1)],
    );
    expect(carried(opening, answer), isEmpty);
  });

  test('another answer to the same question is not an earlier turn', () {
    final answer = turn('a2', parent: 'q2', content: 'Gulls [5].');
    expect(
      carried([
        ...opening,
        turn('a2-other', parent: 'q2', sources: [source('gulls', number: 5)]),
      ], answer),
      isEmpty,
    );
  });

  test('a chat a server before 0.13.5 answered, with no saved numbers, '
      'carries nothing', () {
    final answer = turn('a2', parent: 'q2', content: 'Tides [3].');
    expect(
      carried([
        question('q1'),
        turn(
          'a1',
          parent: 'q1',
          sources: [source('tides'), source('moon'), source('kelp')],
        ),
        question('q2', parent: 'a1'),
      ], answer),
      isEmpty,
    );
  });

  test('cited sources keep the same list while nothing they hold changes', () {
    final own = [source('wind', number: 3)];
    final answer = turn('a2', parent: 'q2', sources: own);
    final citations = ConversationCitations([...opening, answer]);
    List<ChatSourceReference> cite(String content) =>
        citations.citedSources(answer, content: content, sources: own);
    expect(cite('Wind [3], tides [1'), same(own));
    final cited = cite('Wind [3], tides [1]');
    expect(cited.map((s) => s.id), ['wind', 'tides']);
    expect(cite('Wind [3], tides [1] rise.'), same(cited));
  });
}
