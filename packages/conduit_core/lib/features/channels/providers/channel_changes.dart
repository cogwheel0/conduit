import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_reactions.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/models/answer_unreadable.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';

import 'channel_providers.dart';
import 'channel_drafts.dart';

/// What the user asked for on one message that the server hasn't answered yet.
final class ChannelChange {
  const ChannelChange({
    this.reactions = const {},
    this.pinned,
    this.content,
    this.deleted = false,
  });

  /// Whether the user's reaction is wanted, by emoji ([reactionEmoji]).
  final Map<String, bool> reactions;
  final bool? pinned;
  final String? content;
  final bool deleted;

  bool get _isNothing =>
      reactions.isEmpty && pinned == null && content == null && !deleted;

  /// [message], the server's, with this over it; null once it is deleted.
  ChannelMessage? over(ChannelMessage message, User? me) {
    if (deleted) return null;
    var shown = message;
    if (content case final content?) shown = shown.copyWith(content: content);
    if (pinned case final pinned?) shown = shown.copyWith(isPinned: pinned);
    if (me == null) return shown;
    for (final MapEntry(key: emoji, value: on) in reactions.entries) {
      shown = shown.copyWith(
        reactions: withReactionOf(me, shown.reactions, emoji, on: on),
      );
    }
    return shown;
  }
}

/// The changes under way, by message id. The lists of a channel and of a thread
/// hold what the server said; what is shown is those with this over them
/// ([shownChannelMessages]). So a change the server refuses is taken back by
/// letting go of it, and whatever came meanwhile stays.
final channelChangesProvider =
    NotifierProvider<ChannelChanges, Map<String, ChannelChange>>(
      ChannelChanges.new,
    );

/// [held], a list as the server has it, with [changes] over it.
List<ChannelMessage> shownChannelMessages(
  List<ChannelMessage> held,
  Map<String, ChannelChange> changes,
  User? me,
) {
  if (changes.isEmpty || !held.any((m) => changes.containsKey(m.id))) {
    return held;
  }
  return [
    for (final message in held)
      if (changes[message.id] case final change?)
        ?change.over(message, me)
      else
        message,
  ];
}

typedef _Apply = ChannelMessage Function(ChannelMessage message);

/// Each method shows its change at once and completes when the server has
/// answered. It throws when the server refused what is still wanted: once for
/// a change, however often it was pressed. Another account in use ends it
/// without a word.
class ChannelChanges extends Notifier<Map<String, ChannelChange>> {
  /// One request at a time for a message, in the order asked for.
  final _lines = <String, Future<void>>{};

  /// The switches being asked for: reactions by emoji, and the pin.
  final _asked = <(String, String?)>{};

  /// Told of a change the server took, before it stops being shown over the
  /// lists: for whoever keeps a message in no list.
  final taken =
      <void Function(String channelId, String messageId, _Apply apply)>{};

  @override
  Map<String, ChannelChange> build() {
    ref.watch(openWebUiAuthSessionEpochProvider);
    _lines.clear();
    _asked.clear();
    return const {};
  }

  /// Adds the user's reaction [emoji] to [message], or takes it back.
  Future<void> react(
    String channelId,
    ChannelMessage message,
    String emoji, {
    required bool on,
  }) {
    final id = message.id;
    final shown = reactionEmoji(emoji);
    List<MessageReaction> held() => (_held(channelId, id) ?? message).reactions;
    return _switch(
      channelId,
      id,
      shown,
      on: on,
      wanted: () => state[id]?.reactions[shown],
      want: (on) => _show(id, (change) {
        final reactions = {...change.reactions};
        on == null ? reactions.remove(shown) : reactions[shown] = on;
        return ChannelChange(
          reactions: reactions,
          pinned: change.pinned,
          content: change.content,
          deleted: change.deleted,
        );
      }),
      isOn: () => reactionsByEmoji(
        held(),
        userId: _me?.id,
      ).any((r) => r.emoji == shown && r.mine.isNotEmpty),
      send: (api, on) async {
        if (on) {
          await api.addEmojiReaction(channelId, id, emoji);
        } else {
          try {
            await api.removeEmojiReaction(
              channelId,
              id,
              emoji,
              reactions: held(),
              userId: _me?.id,
            );
          } catch (_) {
            // It can be gone under one of its names.
            await _readReactions(api, channelId, id);
            rethrow;
          }
        }
        return (ChannelMessage message) => switch (_me) {
          final me? => message.copyWith(
            reactions: withReactionOf(me, message.reactions, shown, on: on),
          ),
          null => message,
        };
      },
    );
  }

  Future<void> pin(
    String channelId,
    ChannelMessage message, {
    required bool pinned,
  }) {
    final id = message.id;
    return _switch(
      channelId,
      id,
      null,
      on: pinned,
      wanted: () => state[id]?.pinned,
      want: (on) => _show(
        id,
        (change) => ChannelChange(
          reactions: change.reactions,
          pinned: on,
          content: change.content,
          deleted: change.deleted,
        ),
      ),
      isOn: () => (_held(channelId, id) ?? message).isPinned,
      send: (api, on) async {
        final json = await api.pinMessage(channelId, id, isPinned: on);
        if (json == null) {
          throw const AnswerUnreadable('channel pin: no message');
        }
        final answer = ChannelMessage.fromJson(json);
        return (ChannelMessage message) => message.withPinResponse(answer);
      },
    );
  }

  Future<void> edit(String channelId, String messageId, String content) {
    void show(String? content) => _show(
      messageId,
      (change) => ChannelChange(
        reactions: change.reactions,
        pinned: change.pinned,
        content: content,
        deleted: change.deleted,
      ),
    );
    show(content);
    return _inLine(messageId, (api, stillOurs) async {
      // Later words are shown, and are asked for after these.
      bool latest() => identical(state[messageId]?.content, content);
      try {
        final json = await api.updateChannelMessage(
          channelId,
          messageId,
          content: content,
        );
        if (!stillOurs()) return;
        final answer = ChannelMessage.fromJson(json);
        _take(channelId, messageId, (m) => m.withEditResponse(answer));
      } catch (_) {
        if (!stillOurs() || !latest()) return;
        show(null);
        rethrow;
      }
      if (latest()) show(null);
    });
  }

  Future<void> delete(String channelId, String messageId) {
    void show({required bool deleted}) => _show(
      messageId,
      (change) => ChannelChange(
        reactions: change.reactions,
        pinned: change.pinned,
        content: change.content,
        deleted: deleted,
      ),
    );
    show(deleted: true);
    return _inLine(messageId, (api, stillOurs) async {
      try {
        await api.deleteChannelMessage(channelId, messageId);
      } catch (_) {
        if (!stillOurs()) return;
        show(deleted: false);
        rethrow;
      }
      if (!stillOurs()) return;
      unawaited(ref.read(channelDraftsProvider).threadGone(channelId, messageId));
      _eachList(
        channelId,
        (list) => list.removeMessage(messageId),
        (thread) => thread.removeMessage(messageId),
      );
      show(deleted: false);
    });
  }

  /// Turns the switch [name] of message [id] to [on]. Pressed again while it
  /// is asked for, only what is wanted changes: it is asked for again once the
  /// answer is there, if that differs.
  Future<void> _switch(
    String channelId,
    String id,
    String? name, {
    required bool on,
    required bool? Function() wanted,
    required void Function(bool? on) want,
    required bool Function() isOn,
    required Future<_Apply> Function(ApiService api, bool on) send,
  }) {
    want(on);
    if (!_asked.add((id, name))) return Future<void>.value();
    return _inLine(id, (api, stillOurs) async {
      try {
        // As the press saw it, whatever the list knows: that can be older.
        var now = !on;
        while (wanted() == !now) {
          final apply = await send(api, !now);
          if (!stillOurs()) return;
          _take(channelId, id, apply);
          now = !now;
        }
      } catch (_) {
        if (!stillOurs() || wanted() == isOn()) return;
        rethrow;
      } finally {
        if (stillOurs()) {
          _asked.remove((id, name));
          want(null);
        }
      }
    });
  }

  /// Runs [send] once what was asked for on message [id] before is answered.
  Future<void> _inLine(
    String id,
    Future<void> Function(ApiService api, bool Function() stillOurs) send,
  ) async {
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    bool stillOurs() =>
        ref.mounted &&
        identical(ref.read(openWebUiAuthSessionEpochProvider), session);
    final before = _lines[id];
    final run = () async {
      await before;
      if (!stillOurs()) return;
      final api = ref.read(apiServiceProvider);
      if (api == null) {
        state = {...state}..remove(id);
        _asked.removeWhere((asked) => asked.$1 == id);
        throw const OpenWebUiNotConnectedException();
      }
      await send(api, stillOurs);
    }();
    // The next one goes whatever becomes of this.
    final over = run.then<void>((_) {}, onError: (_) {});
    _lines[id] = over;
    try {
      await run;
    } finally {
      if (identical(_lines[id], over)) _lines.remove(id);
    }
  }

  Future<void> _readReactions(
    ApiService api,
    String channelId,
    String id,
  ) async {
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    try {
      final json = await api.getChannelMessage(channelId, id);
      if (json == null ||
          !ref.mounted ||
          !identical(ref.read(openWebUiAuthSessionEpochProvider), session)) {
        return;
      }
      final now = ChannelMessage.fromJson(json).reactions;
      _take(channelId, id, (message) => message.copyWith(reactions: now));
    } catch (_) {
      // An event or the next read of the list tells.
    }
  }

  User? get _me => ref.read(currentUserProvider2);

  void _show(String id, ChannelChange Function(ChannelChange change) change) {
    final next = change(state[id] ?? const ChannelChange());
    state = {...state, id: next}..removeWhere((_, change) => change._isNothing);
  }

  /// The server took a change of message [id]: its copies take [apply].
  void _take(String channelId, String id, _Apply apply) {
    _eachList(
      channelId,
      (list) => list.changeMessage(id, apply),
      (thread) => thread.changeMessage(id, apply),
    );
    for (final tell in taken) {
      tell(channelId, id, apply);
    }
  }

  void _eachList(
    String channelId,
    void Function(ChannelMessages list) inChannel,
    void Function(ThreadMessages thread) inThread,
  ) {
    final channel = channelMessagesProvider(channelId);
    if (ref.read(channel.exists)) inChannel(ref.read(channel.notifier));
    for (final root in {...?ref.read(loadedThreadRootsProvider)[channelId]}) {
      final thread = threadMessagesProvider(channelId, root);
      if (ref.read(thread.exists)) inThread(ref.read(thread.notifier));
    }
  }

  /// Message [id] as the server's lists have it, as read for this account.
  ChannelMessage? _held(String channelId, String id) {
    ChannelMessage? found;
    void look(
      LiveMessages list,
      AsyncValue<List<ChannelMessage>> Function() of,
    ) {
      if (found != null || !list.holdsOwnMessages) return;
      found = of().value?.where((m) => m.id == id).firstOrNull;
    }

    _eachList(
      channelId,
      (list) => look(list, () => ref.read(channelMessagesProvider(channelId))),
      (thread) => look(
        thread,
        () =>
            ref.read(threadMessagesProvider(channelId, thread.parentMessageId)),
      ),
    );
    return found;
  }
}
