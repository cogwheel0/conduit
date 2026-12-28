import 'package:conduit_core/features/tools/tool_without_sign_in.dart'
    show toolLeftOutForSignIn;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show toolsListProvider;
import 'package:conduit_core/models/chat_message.dart' show ChatStatusUpdate;
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

/// Whether [blocks] hold a line about a tool Open WebUI could not reach.
bool nameTools(Iterable<MessageBlockDto> blocks) =>
    blocks.any((block) => block.statuses?.any(_isToolLine) ?? false);

bool _isToolLine(MessageStatusDto line) => line.action == 'tool_connection';

/// [blocks] with the server's line for a tool it answered without told as that
/// tool's, while the person is not signed in to it ([toolLeftOutForSignIn]). Any
/// other line stays as the server wrote it.
///
/// Told as the blocks leave, not as they are read: a sign-in changes it, and
/// the message's own blocks stay as they are.
List<MessageBlockDto> withToolLines(
  List<MessageBlockDto> blocks,
  Iterable<Tool> Function() tools,
) {
  if (!nameTools(blocks)) return blocks;
  final known = tools();
  MessageStatusDto told(MessageStatusDto line) {
    if (!_isToolLine(line)) return line;
    final tool = toolLeftOutForSignIn(
      ChatStatusUpdate(action: line.action, description: line.description),
      known,
    );
    return tool == null
        ? line
        : line.copyWith(phrase: StatusPhrase.toolLeftOut, tool: tool.name);
  }

  return [
    for (final block in blocks)
      block.statuses == null
          ? block
          : block.copyWith(statuses: [...block.statuses!.map(told)]),
  ];
}

/// The tools of the account in use, as far as they are read.
List<Tool> knownTools(ProviderContainer container) =>
    container.read(toolsListProvider).value ?? const <Tool>[];

/// The chats read with a line about a tool the server could not reach. Calls
/// [changed] for each when the tools that want a sign-in are others, or are
/// known at last: such a line ([withToolLines]) is not the same any more.
final class ToolLineChats {
  ToolLineChats(ProviderContainer container, void Function(String id) changed) {
    // Weak, as only such a line asks for the tools.
    _watch = container.listen<AsyncValue<List<Tool>>>(toolsListProvider, (
      previous,
      next,
    ) {
      if (next.hasValue && _wanting(previous) != _wanting(next)) {
        _chats.forEach(changed);
      }
    }, weak: true);
  }

  final _chats = <String>{};
  late final ProviderSubscription<Object?> _watch;

  void read(String chatId, Iterable<ChatMessageDto> messages) {
    if (messages.any((message) => nameTools(message.blocks))) {
      _chats.add(chatId);
    }
  }

  void close() => _watch.close();

  static String _wanting(AsyncValue<List<Tool>>? tools) => [
    for (final tool in tools?.value ?? const <Tool>[])
      if (tool.needsSignIn) '${tool.id} ${tool.name}',
  ].join('\n');
}
