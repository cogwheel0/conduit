part of 'chat_providers.dart';

/// The ids the open chat's messages went by. A server can name a message
/// anew while it is on screen; whoever keeps something by a message's id (its
/// place, what is folded open) keeps it by the first one.
class ShownMessageIds {
  final Map<String, String> _next = <String, String>{};
  final Map<String, String> _first = <String, String>{};

  /// The id message [id] goes by now.
  String current(String id) {
    var current = id;
    for (var hops = 0; hops < 4; hops++) {
      final next = _next[current];
      if (next == null) break;
      current = next;
    }
    return current;
  }

  /// The id message [id] was first shown with.
  String first(String id) => _first[id] ?? id;

  void renamed(String from, String to) {
    // Back to a name it had: a circle would have no current id.
    if (current(to) == from) _next.remove(to);
    _next[from] = to;
    _first[to] = first(from);
  }

  /// The same chat, [read] again: a message in its old place with its old
  /// words under an id not seen before is the one [shown]. One the copy still
  /// names beside it (another answer to the same question) is not.
  void reread(List<ChatMessage> shown, List<ChatMessage> read) {
    Set<String>? had;
    Set<String>? has;
    for (var i = 0; i < shown.length && i < read.length; i++) {
      final (was, now) = (shown[i], read[i]);
      if (was.id == now.id || was.role != now.role) continue;
      final (before, after) = (was.content.trim(), now.content.trim());
      if (before.isEmpty ||
          (was.role == 'assistant'
              ? !after.startsWith(before)
              : before != after)) {
        continue;
      }
      had ??= {for (final message in shown) message.id};
      has ??= {
        for (final message in read) ...[
          message.id,
          for (final version in message.versions) version.id,
          if (message.metadata?['childrenIds'] case final List<Object?> ids)
            ...ids.whereType<String>(),
        ],
      };
      if (!had.contains(now.id) && !has.contains(was.id)) {
        renamed(was.id, now.id);
      }
    }
  }
}
