import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';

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

/// A tool the server was sent a message in [chatId] without.
@immutable
final class ToolSignInNotice {
  const ToolSignInNotice(this.chatId, this.toolName);

  final String chatId;
  final String toolName;
}

/// What the chats have yet to say. Each says its own once it is open
/// ([openChatToolSignInNoticesProvider]), whichever was on screen as its
/// message went.
final toolSignInNoticesProvider =
    NotifierProvider<ToolSignInNotices, List<ToolSignInNotice>>(
      ToolSignInNotices.new,
    );

class ToolSignInNotices extends Notifier<List<ToolSignInNotice>> {
  final _told = <(String chatId, String toolId)>{};

  @override
  List<ToolSignInNotice> build() => const <ToolSignInNotice>[];

  /// The server took a message of [chatId] without [tools]: said once per
  /// chat for each.
  void sentWithout(String chatId, Iterable<Tool> tools) {
    // Set at once: the chat shows, and clears, what it hears of.
    final notices = [
      for (final tool in tools)
        if (_told.add((chatId, tool.id))) ToolSignInNotice(chatId, tool.name),
    ];
    if (notices.isNotEmpty) state = [...state, ...notices];
  }

  /// The open chat has said its own.
  void said() {
    final open = ref.read(activeConversationProvider)?.id;
    state = [
      for (final notice in state)
        if (notice.chatId != open) notice,
    ];
  }
}

/// The names of the tools the open chat has yet to say it was sent without.
final openChatToolSignInNoticesProvider = Provider<List<String>>((ref) {
  final open = ref.watch(activeConversationProvider.select((chat) => chat?.id));
  return [
    for (final notice in ref.watch(toolSignInNoticesProvider))
      if (notice.chatId == open) notice.toolName,
  ];
});
