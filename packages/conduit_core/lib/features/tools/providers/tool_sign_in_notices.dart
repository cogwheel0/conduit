import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';

/// Whether a message goes out without a tool the user is not signed in to.
/// False in a host whose UI cannot say so yet: the server is sent the tool
/// then, and says itself that it could not reach it.
final leavesOutSignedOutToolsProvider = Provider<bool>((ref) => true);

/// The tools the chat's model has on that stay off because the user is not
/// signed in to them.
final toolsLeftOffProvider = NotifierProvider<ToolsLeftOff, List<Tool>>(
  ToolsLeftOff.new,
);

class ToolsLeftOff extends Notifier<List<Tool>> {
  @override
  List<Tool> build() => const <Tool>[];

  void set(List<Tool> tools) => state = List.unmodifiable(tools);
}

/// The names of the tools a message went out without, for the chat to say;
/// it clears them as it does.
final toolSignInNoticesProvider =
    NotifierProvider<ToolSignInNotices, List<String>>(ToolSignInNotices.new);

class ToolSignInNotices extends Notifier<List<String>> {
  /// Each tool a chat was told of, by the chat: its saved id once it has
  /// one, and what the user's picks in it belong to until then.
  final _told = <(Object chat, String toolId)>{};

  @override
  List<String> build() => const <String>[];

  /// A message with [selected] tools goes out without those the user is not
  /// signed in to, [toolsLeftOffProvider]'s included: said once per chat for
  /// each.
  void messageSent(Iterable<String> selected) {
    if (!ref.read(leavesOutSignedOutToolsProvider)) return;
    final left = {
      for (final tool in ref.read(toolsLeftOffProvider)) tool.id: tool,
      for (final tool in ref.read(toolsListProvider).value ?? const <Tool>[])
        if (tool.needsSignIn && selected.contains(tool.id)) tool.id: tool,
    };
    // Set at once: the chat shows, and clears, what it hears of.
    final names = [
      for (final tool in left.values)
        if (_note(tool)) tool.name,
    ];
    if (names.isNotEmpty) state = [...state, ...names];
  }

  /// Whether the open chat had not been told of [tool] yet.
  bool _note(Tool tool) {
    final chats = <Object>[
      ref.read(chatPicksSessionProvider),
      ?ref.read(activeConversationProvider)?.id,
    ];
    final known = chats.any((chat) => _told.contains((chat, tool.id)));
    _told.addAll([for (final chat in chats) (chat, tool.id)]);
    return !known;
  }

  void clear() => state = const <String>[];
}
