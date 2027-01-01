import 'package:conduit_core/features/tools/tool_without_sign_in.dart'
    show toolLinesToldProvider;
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

/// [blocks] of the answer [messageId] with the server's line for a tool it answered
/// without told as that tool's ([ToolLinesTold]). Any other line stays as the server
/// wrote it.
///
/// Told as the blocks leave, not as they are read: a sign-in changes it. Blocks
/// that were kept as they left are told anew, whatever they said then.
List<MessageBlockDto> withToolLines(
  ProviderContainer container,
  String messageId,
  List<MessageBlockDto> blocks,
) {
  if (!nameTools(blocks)) return blocks;
  final known = container.read(toolsListProvider).value ?? const <Tool>[];
  final lines = container.read(toolLinesToldProvider);
  MessageStatusDto told(MessageStatusDto line) {
    if (!_isToolLine(line)) return line;
    final leftOut = lines.of(
      messageId,
      ChatStatusUpdate(action: line.action, description: line.description),
      known,
    );
    if (leftOut != null) {
      return line.copyWith(
        phrase: leftOut.wantsSignIn
            ? StatusPhrase.toolLeftOut
            : StatusPhrase.sentWithoutTool,
        tool: leftOut.name,
      );
    }
    return switch (line.phrase) {
      StatusPhrase.toolLeftOut || StatusPhrase.sentWithoutTool => line.copyWith(
        phrase: null,
        tool: null,
      ),
      _ => line,
    };
  }

  return [
    for (final block in blocks)
      block.statuses == null
          ? block
          : block.copyWith(statuses: [...block.statuses!.map(told)]),
  ];
}

/// Calls [changed] when the tools that want a sign-in are others, or are known at
/// last: the lines of [withToolLines] are not the same any more.
ProviderSubscription<Object?> whenToolLinesChange(
  ProviderContainer container,
  void Function() changed,
) {
  String wanting(AsyncValue<List<Tool>>? tools) => [
    for (final tool in tools?.value ?? const <Tool>[])
      if (tool.needsSignIn) '${tool.id} ${tool.name}',
  ].join('\n');
  // Weak, as only such a line asks for the tools.
  return container.listen<AsyncValue<List<Tool>>>(toolsListProvider, (
    previous,
    next,
  ) {
    if (next.hasValue && wanting(previous) != wanting(next)) changed();
  }, weak: true);
}
