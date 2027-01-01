import 'package:checks/checks.dart';
import 'package:conduit_core/features/tools/tool_without_sign_in.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ferry = Tool(
  id: 'server:mcp:ferry',
  name: 'Ferry desk',
  needsSignIn: true,
);

// As Open WebUI 0.13.5 and 0.14.3 write it.
const _line = ChatStatusUpdate(
  action: 'tool_connection',
  description: "Failed to connect to MCP server 'ferry'",
  done: true,
);

ChatMessage _answer({
  String id = 'a1',
  bool streaming = false,
  List<ChatStatusUpdate> statuses = const [],
}) => ChatMessage(
  id: id,
  role: 'assistant',
  content: 'Hello',
  timestamp: DateTime.utc(2026),
  isStreaming: streaming,
  statusHistory: statuses,
);

final _question = ChatMessage(
  id: 'q',
  role: 'user',
  content: 'Hi',
  timestamp: DateTime.utc(2026),
);

void main() {
  test('only the exact line about a tool that wants a sign-in is read', () {
    check(toolLeftOutForSignIn(_line, const [_ferry])).equals(_ferry);
    for (final (why, line, tools) in [
      ('signed in', _line, [_ferry.copyWith(needsSignIn: false)]),
      ('another tool', _line, [_ferry.copyWith(id: 'server:mcp:lamp')]),
      ('not listed', _line, const <Tool>[]),
      (
        'other words',
        _line.copyWith(description: "Could not reach 'ferry'"),
        const [_ferry],
      ),
      (
        'more words',
        _line.copyWith(description: '${_line.description}: timed out'),
        const [_ferry],
      ),
      ('another action', _line.copyWith(action: 'web_search'), const [_ferry]),
      ('no words', _line.copyWith(description: null), const [_ferry]),
    ]) {
      check(because: why, toolLeftOutForSignIn(line, tools)).isNull();
    }
  });

  test('once signed in, only a line told as the sign-in\'s says what is left of it', () {
    final lines = ToolLinesTold();
    final signedIn = [_ferry.copyWith(needsSignIn: false, signedIn: true)];
    check(lines.of('a1', _line, signedIn)).isNull();
    check(lines.of('a1', _line, const [_ferry]))
        .equals((name: 'Ferry desk', wantsSignIn: true));
    for (final (why, tools) in [
      ('signed in', signedIn),
      ('no longer listed', const <Tool>[]),
    ]) {
      check(because: why, lines.of('a1', _line, tools))
          .equals((name: 'Ferry desk', wantsSignIn: false));
    }
    check(because: 'another answer', lines.of('a2', _line, signedIn)).isNull();
    final lamp = _line.copyWith(
      description: "Failed to connect to MCP server 'lamp'",
    );
    check(because: 'another tool', lines.of('a1', lamp, signedIn)).isNull();
    check(because: 'the sign-in is over', lines.of('a1', _line, const [_ferry]))
        .equals((name: 'Ferry desk', wantsSignIn: true));
  });

  test('another account knows nothing of the lines told to the last', () {
    var session = Object();
    final container = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((_) => session),
      ],
    );
    addTearDown(container.dispose);
    ToolLeftOut? said(List<Tool> tools) =>
        container.read(toolLinesToldProvider).of('a1', _line, tools);
    said(const [_ferry]);
    check(said(const [])).isNotNull();
    session = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    check(said(const [])).isNull();
  });

  test('only a finished answer to the last question that names a tool out of '
      'reach counts', () {
    final ended = _answer(statuses: [_line]);
    for (final (why, messages, ids) in [
      ('ended', [_answer(id: 'a0'), _question, ended], {'a1'}),
      (
        'goes on',
        [
          _answer(streaming: true, statuses: [_line]),
        ],
        <String>{},
      ),
      ('had its tools', [_answer()], <String>{}),
      (
        'another in the comparison goes on',
        [_question, ended, _answer(id: 'a2', streaming: true)],
        {'a1'},
      ),
      (
        'to an earlier question',
        [ended, _question, _answer(id: 'a2')],
        <String>{},
      ),
      ('no chat', <ChatMessage>[], <String>{}),
    ]) {
      check(because: why, answersWithoutTool(messages)).deepEquals(ids);
    }
  });
}
