import 'dart:async';
import 'dart:collection';

import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/features/librechat/providers/librechat_answering_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';

import '../models/app_notification.dart';
import '../models/notification_scope.dart';
import 'notification_policy.dart' show kWaitingAlertGrace;

/// A prompt a run waits on the person for (an approval, a question, a
/// form), as it opens or settles. [key] tells one prompt from every other.
sealed class WaitingPromptChange {
  const WaitingPromptChange(this.key);

  final String key;
}

/// Prompt [key] opened in chat [chatId] of [scope]: an Open WebUI, LibreChat
/// or Direct chat's id, a Hermes session's id. [group] is the chat's
/// notification group, so an alert threads with its replies.
final class WaitingPromptOpened extends WaitingPromptChange {
  const WaitingPromptOpened(
    super.key, {
    required this.scope,
    required this.chatId,
    required this.group,
    this.title,
  });

  final NotificationScope scope;
  final String chatId;
  final String group;

  /// The chat's title, when known.
  final String? title;
}

/// Prompt [key] was answered, here or elsewhere, withdrawn, or timed out.
final class WaitingPromptSettled extends WaitingPromptChange {
  const WaitingPromptSettled(super.key);
}

/// Every backend's prompts as they open and settle, from every chat scope:
/// a chat session scope never overrides it.
final waitingPromptChangesProvider =
    Provider<StreamController<WaitingPromptChange>>((ref) {
      final changes = StreamController<WaitingPromptChange>.broadcast(
        sync: true,
      );
      ref.onDispose(changes.close);
      return changes;
    });

/// Chats of [scope] whose server just said they don't wait: an alert an
/// earlier run of the app left in one is over ([waitingChatsReadProvider]).
final class WaitingChatsRead {
  const WaitingChatsRead(this.scope, this.settledChatIds);

  final NotificationScope scope;
  final Set<String> settledChatIds;

  /// Whether [group], a notification group, is one of those chats.
  bool settled(String group) =>
      group.startsWith('chat:') && settledChatIds.contains(group.substring(5));
}

/// What each server list read says about the chats that wait. Hermes gives
/// none: its sessions' alerts stay until the chat is opened.
final waitingChatsReadProvider = Provider<StreamController<WaitingChatsRead>>((
  ref,
) {
  final reads = StreamController<WaitingChatsRead>.broadcast(sync: true);
  ref.onDispose(reads.close);
  return reads;
});

/// Tells [waitingPromptChangesProvider] about [change]. [ref] is a `Ref` or
/// a `ProviderContainer`.
void announceWaitingPrompt(dynamic ref, WaitingPromptChange change) {
  final changes =
      ref.read(waitingPromptChangesProvider)
          as StreamController<WaitingPromptChange>;
  if (!changes.isClosed) changes.add(change);
}

/// The alert for [prompt], raised as its [opening]: a key no other alert
/// had, in this run or an earlier one, since the device's notification
/// ledger outlives the app and refuses a key it holds. Its text is the
/// chat's title and the device's own line: a prompt's words never reach a
/// notification. No push shares its key (Hermes names a waiting push by an
/// id only its plugin sees), so in the background a push that covers the
/// chat stands in for it.
AppNotification appNotificationForWaitingPrompt(
  WaitingPromptOpened prompt,
  String opening,
) => AppNotification(
  kind: NotificationKind.chatWaiting,
  scope: prompt.scope.value,
  title: prompt.title ?? '',
  body: '',
  sourceId: prompt.chatId,
  dedupKey: prompt.scope.dedupKey('waiting:local:$opening:${prompt.key}'),
  group: prompt.group,
  sharesPushDedupKey: false,
);

/// Raises a "waiting for you" alert for each prompt still open [grace]
/// after it opened, and takes the alert back once the prompt settles. A
/// prompt answered within [grace] raises nothing. Whether and how the alert
/// shows (the switch, the chat on screen, the app in front) is the
/// notification router's to decide.
final class WaitingAlerts {
  WaitingAlerts({
    required this.raise,
    required this.withdraw,
    this.settledIn,
    this.grace = defaultGrace,
  });

  /// How long a prompt waits before it alerts ([kWaitingAlertGrace]).
  static const Duration defaultGrace = kWaitingAlertGrace;

  /// Settled keys remembered, so a prompt announced after it settled (its
  /// title still being read) stays quiet.
  static const int settledMemory = 200;

  final void Function(AppNotification alert) raise;

  /// Takes back the alert with this dedup key.
  final void Function(String dedupKey) withdraw;

  /// Told when a prompt that opened in chat `group` of `scope` settles,
  /// whether or not it alerted.
  final void Function(String scope, String group)? settledIn;
  final Duration grace;

  final Map<String, Timer> _waiting = <String, Timer>{};
  final Map<String, String> _raised = <String, String>{};
  final Map<String, (String, String)> _openedIn = <String, (String, String)>{};
  final LinkedHashSet<String> _settled = LinkedHashSet<String>();
  int _sequence = 0;

  void onChange(WaitingPromptChange change) {
    final key = change.key;
    switch (change) {
      case WaitingPromptOpened():
        if (_settled.contains(key) ||
            _waiting.containsKey(key) ||
            _raised.containsKey(key)) {
          return;
        }
        _openedIn[key] = (change.scope.value, change.group);
        _waiting[key] = Timer(grace, () {
          _waiting.remove(key);
          final alert = appNotificationForWaitingPrompt(
            change,
            '${clock.now().microsecondsSinceEpoch}.${++_sequence}',
          );
          _raised[key] = alert.dedupKey;
          raise(alert);
        });
      case WaitingPromptSettled():
        _settled
          ..remove(key)
          ..add(key);
        if (_settled.length > settledMemory) _settled.remove(_settled.first);
        _waiting.remove(key)?.cancel();
        final raised = _raised.remove(key);
        if (raised != null) withdraw(raised);
        if (_openedIn.remove(key) case (final scope, final group)) {
          settledIn?.call(scope, group);
        }
    }
  }

  void dispose() {
    for (final timer in _waiting.values) {
      timer.cancel();
    }
    _waiting.clear();
  }
}

/// Announces the prompts Open WebUI chats of the account in use wait in, as
/// they join and leave what the chat list marks waiting: a tool call paused
/// for approval (Open WebUI 0.13 and newer reports it), an MCP server's form,
/// and a question in the app's own chat. What the account already waits in
/// when it comes into use (at launch, or after a switch) is not announced:
/// the chat list shows it, and it did not just open. That includes the
/// approvals of the server's first list, which comes a moment later. The
/// host keeps it alive from startup.
final openWebUiWaitingPromptsProvider = Provider<void>((ref) {
  String? account;
  var waiting = <String>{};
  var listed = false;
  // Whether the list is still the last account's, until it is cleared.
  var anothers = false;
  // The approvals listed when the set was last seen, how many clears it had
  // then, and those a clear for the same account dropped: still waiting,
  // until the next list says.
  var approvalsSeen = <String>{};
  var clearsSeen = 0;
  var held = <String>{};
  // Each opening of a chat's prompt is a prompt of its own.
  var openings = 0;
  final keys = <String, String>{};

  Set<String> now() => {
    ...ref.read(pendingApprovalChatIdsProvider),
    ...ref.read(openWebUiWaitingFormsProvider).keys,
    ?ref.read(openWebUiLivePromptProvider)?.conversationId,
  };

  String? titleOf(String chatId) =>
      _listedTitle(ref, chatId, ChatStorageKind.openWebUi);

  void settleAll() {
    for (final key in keys.values) {
      announceWaitingPrompt(ref, WaitingPromptSettled(key));
    }
    keys.clear();
  }

  void follow() {
    final accountNow = ref.read(settledActiveAccountIdProvider);
    final approvals = ref.read(pendingApprovalChatIdsProvider.notifier);
    final approvalsNow = ref.read(pendingApprovalChatIdsProvider);
    final cleared = !approvals.loaded && approvals.clears != clearsSeen;
    clearsSeen = approvals.clears;
    final before = approvalsSeen;
    approvalsSeen = approvalsNow;
    // A list still loaded as the account changes may be the last one's,
    // cleared after the switch: the first list is taken as what already
    // waited once one comes after the account does, or after any clear.
    if (accountNow != account || !approvals.loaded) listed = false;
    if (!approvals.loaded) anothers = false;
    if (accountNow != account) {
      settleAll();
      anothers = account != null && approvals.loaded;
      account = accountNow;
      waiting = now();
      held = <String>{};
      return;
    }
    if (accountNow == null) return;
    // A clear for the same account (a new client or session) answers
    // nothing: what it dropped stays waiting, its alert too, until the next
    // list keeps or leaves it.
    if (cleared) held = {...held, ...before.difference(approvalsNow)};
    // The server spoke of a held chat again: it decides from here.
    held = held.difference(approvalsNow);
    final next = {...now(), if (!approvals.loaded) ...held};
    if (!listed && approvals.loaded) {
      listed = true;
      held = <String>{};
      waiting = {...waiting, ...approvalsNow};
    }
    final scope = NotificationScope.openWebUi(accountNow);
    for (final chatId in waiting.difference(next)) {
      final key = keys.remove(chatId);
      if (key != null) announceWaitingPrompt(ref, WaitingPromptSettled(key));
    }
    for (final chatId in next.difference(waiting)) {
      final key = '${scope.value}:$chatId:${++openings}';
      keys[chatId] = key;
      announceWaitingPrompt(
        ref,
        WaitingPromptOpened(
          key,
          scope: scope,
          chatId: chatId,
          group: 'chat:$chatId',
          title: titleOf(chatId),
        ),
      );
    }
    waiting = next;
    if (approvals.loaded && !anothers) {
      _tellWaitingRead(ref, scope, ChatStorageKind.openWebUi, next);
    }
  }

  ref.listen(pendingApprovalChatIdsProvider, (_, _) => follow());
  // A chat a clear dropped and an event then says is answered: the list has
  // nothing to change, so only the event ends its hold.
  final answered = ref
      .read(pendingApprovalChatIdsProvider.notifier)
      .answered
      .listen((chatId) {
        if (held.remove(chatId)) follow();
      });
  ref.onDispose(answered.cancel);
  ref.listen(openWebUiWaitingFormsProvider, (_, _) => follow());
  ref.listen(openWebUiLivePromptProvider, (_, _) => follow());
  ref.listen(settledActiveAccountIdProvider, (_, _) => follow());
  follow();
});

/// Announces the prompts LibreChat chats of the account in use wait in, as
/// they join and leave [libreChatAwaitingApprovalProvider]: a tool call
/// paused for approval, or a question the agent asked, in a reply this app
/// session runs. The host keeps it alive from startup.
final libreChatWaitingPromptsProvider = Provider<void>((ref) {
  String? account;
  var waiting = <String>{};
  var openings = 0;
  final keys = <String, String>{};

  void follow() {
    final accountNow = ref.read(activeLibreChatAccountProvider)?.id;
    final next = ref.read(libreChatAwaitingApprovalProvider);
    if (accountNow != account) {
      for (final key in keys.values) {
        announceWaitingPrompt(ref, WaitingPromptSettled(key));
      }
      keys.clear();
      account = accountNow;
      waiting = next;
      return;
    }
    if (accountNow == null) return;
    final scope = NotificationScope.libreChat(accountNow);
    for (final chatId in waiting.difference(next)) {
      final key = keys.remove(chatId);
      if (key != null) announceWaitingPrompt(ref, WaitingPromptSettled(key));
    }
    for (final chatId in next.difference(waiting)) {
      final key = '${scope.value}:$chatId:${++openings}';
      keys[chatId] = key;
      announceWaitingPrompt(
        ref,
        WaitingPromptOpened(
          key,
          scope: scope,
          chatId: chatId,
          group: 'chat:$chatId',
          title: _listedTitle(ref, chatId, ChatStorageKind.libreChat),
        ),
      );
    }
    waiting = next;
  }

  ref.listen(libreChatAwaitingApprovalProvider, (_, _) => follow());
  // The server lists a paused reply as answering: one it doesn't list waits
  // for nothing.
  final reads = ref.read(libreChatServerAnsweringReadsProvider).stream.listen((
    answering,
  ) {
    final accountNow = ref.read(activeLibreChatAccountProvider)?.id;
    if (accountNow == null) return;
    _tellWaitingRead(
      ref,
      NotificationScope.libreChat(accountNow),
      ChatStorageKind.libreChat,
      {...answering, ...ref.read(libreChatAwaitingApprovalProvider)},
    );
  });
  ref.onDispose(reads.cancel);
  ref.listen(
    activeLibreChatAccountProvider.select((account) => account?.id),
    (_, _) => follow(),
  );
  follow();
});

/// Tells [waitingChatsReadProvider] that of [scope]'s chats only [mayWait]
/// may wait. It names those of [storage] in the chat list, which a server's
/// list is read for: one the list doesn't hold may still wait. The Mac's
/// daemon posts no alerts, so nobody listens there.
void _tellWaitingRead(
  Ref ref,
  NotificationScope scope,
  ChatStorageKind storage,
  Set<String> mayWait,
) {
  final reads = ref.read(waitingChatsReadProvider);
  if (!reads.hasListener) return;
  final settled = <String>{};
  for (final chat
      in ref.read(conversationsProvider).value ?? const <Conversation>[]) {
    final id = ChatStorageIdentity.parse(conversationScopedId(chat));
    if (id.storage == storage && !mayWait.contains(id.rawId)) {
      settled.add(id.rawId);
    }
  }
  reads.add(WaitingChatsRead(scope, settled));
}

/// The title of chat [chatId] of [storage], matched in that store before its
/// id: the list also holds chats of other stores, which may share an id, and
/// while it reloads it is still the last account's. None, the generic title.
String? _listedTitle(Ref ref, String chatId, ChatStorageKind storage) {
  final listed = ref.read(conversationsProvider);
  if (listed.isLoading) return null;
  final scoped = ChatStorageIdentity(rawId: chatId, storage: storage).scopedId;
  for (final chat in listed.value ?? const <Conversation>[]) {
    if (conversationScopedId(chat) == scoped) return chat.title;
  }
  return null;
}
