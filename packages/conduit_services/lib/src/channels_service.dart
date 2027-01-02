import 'dart:async';
import 'dart:collection';

import 'package:collection/collection.dart';
import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_members_providers.dart'
    as cm;
import 'package:conduit_core/features/channels/providers/channel_changes.dart';
// The core's notifiers share the protocol's names for these lists.
import 'package:conduit_core/features/channels/providers/channel_providers.dart'
    hide ChannelMessages, ChannelTypingUsers;
import 'package:conduit_core/features/channels/providers/channel_answer_gone.dart'
    show channelAnswerGoneProvider;
import 'package:conduit_core/features/channels/providers/channel_drafts.dart'
    show channelDraftsProvider;
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/features/channels/utils/channel_link_target.dart';
import 'package:conduit_core/features/channels/utils/channel_mentions.dart';
import 'package:conduit_core/features/channels/utils/channel_presentation.dart';
import 'package:conduit_core/features/channels/utils/channel_reactions.dart';
import 'package:conduit_core/features/channels/utils/channel_refusal.dart'
    show
        channelRefused,
        channelRefusedProvider,
        channelUnreachable,
        refusedChannelsProvider,
        refusesChannel;
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show
        OpenWebUiAccountChangedException,
        OpenWebUiNotConnectedException,
        openWebUiAccountGone;
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/notification_event_classifier.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/network/openwebui_channel_link.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_markdown/conduit_markdown.dart' as md;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show ProviderBase, ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'server_said_args.dart';
import 'composer_wire.dart';
import 'event_bus.dart';
import 'settled.dart';
import 'openwebui_answers.dart' show failedOrNotReachedCode;
import 'tailscale_refusal_error.dart';

part 'channels_answers.dart';
part 'channels_changes.dart';
part 'channels_reads.dart';
part 'channels_sends.dart';
part 'channels_thread_roots.dart';

/// Implements `channels.*` over the core's channel providers.
///
/// The same providers and socket handler mobile uses: a channel being
/// looked at is subscribed to over the socket, and posts, edits,
/// reactions and typing from anyone arrive through it. What the daemon
/// adds is telling the windows:
///
/// * `channels.message` when a list a window shows changes, with what
///   changed in it (new and changed messages, removed ids), so a long
///   history is patched rather than sent again;
/// * `channels.typing` when who is typing changes;
/// * `channels.appReply` when an app answers the user alone;
/// * `channels.posted` when someone else posts in a channel that is not
///   in front of the user, after counting it unread: mobile's rules for
///   notifying (the core's classifier and Open WebUI's mentions-only
///   rule), for the window to notify with;
/// * `channels.changed` when the list changes.
final class ChannelsService {
  ChannelsService(
    this._container, {
    EventBus? events,
    this.keepsChannelList = true,
    this.announcesPosts = true,
  }) : _events = events {
    _account = _container.read(settledActiveAccountIdProvider);
    _watches.add(
      _container.listen<String?>(settledActiveAccountIdProvider, (_, next) {
        // None while an account is signed in again: it keeps its channel.
        if (next != null && next != _focusedAccount) _setFocused(null);
        if (next != null) _forgetAnswers(but: _account = next);
      }),
    );
    _watches.add(
      // Another account's messages, under what can be the same ids.
      _container.listen<Object>(openWebUiAuthSessionEpochProvider, (_, _) {
        _snapshots.clear();
        _pages.clear();
        _roots.clear();
        _rootsTold.clear();
      }),
    );
    _changes = _container.read(channelChangesProvider.notifier);
    _changes.taken.add(_changeRoot);
    _sends = _container.read(channelSendsProvider.notifier);
    _sends.foundLate.add(_foundLate);
    _sends.sentAlone.add(_sentAlone);
    _watches.add(
      _container.listen<Map<String, ChannelChange>>(
        channelChangesProvider,
        _announceChanges,
      ),
    );
    if (events == null) return;
    _watches.addAll(<ProviderSubscription<Object?>>[
      _container.listen<AsyncValue<List<Channel>>>(channelsListProvider, (
        _,
        next,
      ) {
        // Not for a read that failed over the list there was: a window asks
        // again on this, and [list] then asks the server.
        if (next.hasValue && !next.hasError) {
          events.emit(ConduitEventSpecs.channelsChanged, null);
        }
      }),
      _container.listen<Map<String, String>>(channelTypingUsersProvider, (
        _,
        typing,
      ) {
        final channelId = _open;
        if (channelId == null) return;
        events.emit(
          ConduitEventSpecs.channelsTyping,
          ChannelTypingUsers(
            channelId: channelId,
            names: typing.values.toList(growable: false),
          ),
          scope: scopeFor(channelId),
        );
      }),
    ]);
    _bindSocket(_container.read(socketServiceProvider));
    _watches.add(
      _container.listen<SocketService?>(
        socketServiceProvider,
        (_, next) => _bindSocket(next),
      ),
    );
  }

  /// What the constructor holds; [dispose] lets go of it, of the lists and
  /// members watched, and of the socket's handlers.
  final List<ProviderSubscription<Object?>> _watches =
      <ProviderSubscription<Object?>>[];
  ProviderSubscription<Object?>? _managementWatch;

  /// Set by [dispose]: work still waiting on the server then announces,
  /// watches and writes nothing ([_sameAccount]).
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _changes.taken.remove(_changeRoot);
    _sends.foundLate.remove(_foundLate);
    _sends.sentAlone.remove(_sentAlone);
    _forgetAnswers();
    for (final watch in _watches) {
      watch.close();
    }
    _watches.clear();
    for (final watch in _watched.values) {
      watch.close();
    }
    _watched.clear();
    _again.clear();
    for (final watch in _refusals.values) {
      watch.close();
    }
    _refusals.clear();
    _membersWatch?.close();
    _membersWatch = null;
    _managementWatch?.close();
    _managementWatch = null;
    _bindSocket(null);
    if (_focused != null) _setFocused(null);
  }

  final ProviderContainer _container;
  late final ChannelChanges _changes;
  late final ChannelSends _sends;

  /// Messages windows wait for the answer to, by the id they have until then,
  /// and those of them that are in a list already ([_answered]).
  final Map<String, ChannelMessage?> _answering = <String, ChannelMessage?>{};
  final EventBus? _events;

  /// The account in use, also while it is signed in again.
  String? _account;

  /// The message that each window's next one answers, and the account it is in.
  final _answers = <String, _Answer>{};

  /// Whether this service keeps the channel list in step with the socket:
  /// unread counts, mutes, and the reload after a reconnect. False over a
  /// container an app shares, whose own listener already does, and would
  /// count each message twice with this one.
  final bool keepsChannelList;

  /// Whether a post from someone else is announced (`channels.posted`) for
  /// the windows to alert with. False over a container an app shares: the
  /// app alerts, by its own settings and with its push ledger, and a window
  /// alerting too would be a second alert for the same message.
  final bool announcesPosts;

  static const _classifier = NotificationEventClassifier();

  /// The event scope a window subscribes to while it shows [channelId].
  static String scopeFor(String channelId) => 'channel:$channelId';

  /// The channel subscribed to over the socket. One at a time, as on
  /// mobile: the last one opened.
  String? _open;

  /// The channel in front of the user (`channels.focus`).
  String? _focused;

  /// The window that has it in front, and the account it was shown for.
  String? _focusedWindow;
  String? _focusedAccount;

  /// This service's own view in [shownChannelsProvider].
  late final String _view = 'channels.focus/${identityHashCode(this)}';

  /// Lists being watched, by `channelId` or `channelId/parentId`.
  final Map<String, ProviderSubscription<Object?>> _watched =
      <String, ProviderSubscription<Object?>>{};

  /// Whether the server refuses each channel that was opened ([_watchRefusal]).
  final Map<String, ProviderSubscription<_Refusal>> _refusals =
      <String, ProviderSubscription<_Refusal>>{};

  /// What each watched list held when last announced.
  final Map<String, List<ChannelMessage>> _snapshots =
      <String, List<ChannelMessage>>{};

  /// How often each list had started over by then ([LiveMessages.pagesRead]).
  final Map<String, int> _pages = <String, int>{};

  /// The message each thread read hangs off, by `channelId/parentId`: in no
  /// list when it is older than the channel's page. [_changeRoot] is the one
  /// way it changes.
  final Map<String, ChannelMessage> _roots = <String, ChannelMessage>{};

  /// Each as the windows were told of it last, with what is under way.
  final Map<String, ChannelMessage> _rootsTold = <String, ChannelMessage>{};

  /// Tells what is shown of each watched list again.
  final Map<String, void Function()> _again = <String, void Function()>{};

  /// Lists reloaded from scratch (after a reconnect): the next change is
  /// announced whole.
  final Set<String> _reloaded = <String>{};

  SocketService? _boundSocket;
  SocketEventSubscription? _channelEvents;
  SocketEventSubscription? _appEvents;
  StreamSubscription<void>? _reconnects;

  /// Messages already counted: a socket replays some after a re-bind.
  final LinkedHashSet<String> _seen = LinkedHashSet<String>();

  cm.ChannelMembersOwner? _membersOwner;
  ProviderSubscription<cm.ChannelMembersState>? _membersWatch;

  /// The account in use now, by its sign-in session.
  Object _session() => _container.read(openWebUiAuthSessionEpochProvider);

  /// Refuses an answer read under [session] once another account is in
  /// use: one account's channel is never applied to, read under or shown
  /// for the next. Nor for anyone, once the service is disposed.
  void _sameAccount(Object session) {
    if (_refusalUnder(session) case final refusal?) throw refusal;
  }

  RpcError? _refusalUnder(Object session) => _disposed
      ? const RpcError(
          code: ConduitErrorCodes.shuttingDown,
          debugMessage: 'the channels service is stopping',
        )
      : !identical(session, _session())
      ? const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the account changed',
        )
      : null;

  // ── The list ──────────────────────────────────────────────────────────

  Future<ChannelList> list() async {
    final session = _session();
    final known = _container.read(channelsListProvider);
    if (known.retrying) {
      // Not due to be tried again yet: asked for now.
      _container.invalidate(channelsListProvider);
    } else if (known.hasError && !known.isLoading) {
      // A read that failed for good would only hand out its error again.
      await _container.read(channelsListProvider.notifier).refresh();
    }
    final channels = await readFirstAnswer(_container, channelsListProvider);
    final canCreate = await _canCreate();
    // Read under another account: its channels, with the next one's flags,
    // are neither's.
    _sameAccount(session);
    return ChannelList(
      enabled: _container.read(channelsFeatureEnabledProvider),
      canCreate: canCreate,
      channels: <ChannelSummary>[
        for (final channel in channels) _summarize(channel),
      ],
    );
  }

  Future<ChannelList> save(ChannelEdit edit) async {
    final session = _session();
    final fields = channelEditFields(edit.name, edit.description);
    if (fields == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a channel needs a name',
      );
    }
    final (:name, :description) = fields;
    if (edit.id == null) {
      // As mobile's New Channel: a group, with its maker as a member. It waits
      // for a client on its way, and is refused as a new folder is.
      if (openWebUiAccountGone(_container)) _api();
      try {
        await createGroupChannel(
          _container,
          session: session,
          name: name,
          description: description,
          isPrivate: edit.private,
        );
      } on OpenWebUiAccountChangedException {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          args: <String, String>{'reason': 'account'},
          debugMessage: 'the account changed before the channel was made',
        );
      } on OpenWebUiNotConnectedException {
        throw const RpcError(
          code: ConduitErrorCodes.connectionFailed,
          debugMessage:
              'the account had no connection before the channel was made',
        );
      }
      _sameAccount(session);
    } else {
      final api = _api();
      final open = _container.read(activeChannelProvider);
      // One without a row is edited from its pane.
      final shown =
          _listed(edit.id!) ??
          (open?.id == edit.id ? open! : null) ??
          Channel.fromJson(await api.getChannel(edit.id!));
      _sameAccount(session);
      // Mobile's Edit Channel changes the name and the description only.
      await _container
          .read(channelsListProvider.notifier)
          .edit(
            shown,
            name: name,
            // The Mac leaves out a description it cleared.
            description: description ?? '',
          );
      _sameAccount(session);
    }
    return list();
  }

  Future<ChannelList> delete(String id) async {
    final session = _session();
    _api();
    final deleted = _container.read(channelsListProvider.notifier).delete(id);
    if (_focused == id) _setFocused(null);
    await deleted;
    _sameAccount(session);
    return list();
  }

  Future<ChannelList> leave(String id) async {
    final session = _session();
    _api();
    final left = _container.read(channelsListProvider.notifier).leave(id);
    if (_focused == id) _setFocused(null);
    await left;
    _sameAccount(session);
    return list();
  }

  Future<ChannelList> setMuted(ChannelMute mute) async {
    await _container
        .read(channelsListProvider.notifier)
        .updateMuted(mute.id, mute.muted);
    return list();
  }

  // ── One channel ───────────────────────────────────────────────────────

  /// The channel's pane opens: it becomes the active channel (the core's
  /// member rules read it), is listened to, and is read.
  Future<ChannelDetails> open(String id) async {
    final api = _api();
    final session = _session();
    _watchRefusal(id);
    final channel = _container
        .read(channelsListProvider.notifier)
        .opened(await _ownDetails(session, api, id));
    _subscribe(id);
    _read(id);
    final user = _container.read(currentUserProvider2);
    final management = cm.resolveChannelMemberManagement(
      channelId: id,
      channel: channel,
      user: user,
      channelsEnabled: _container.read(channelsFeatureEnabledProvider),
      permissions: await _permissions(),
    );
    _sameAccount(session);
    final listed = _listed(id);
    return ChannelDetails(
      channel: _summarize(
        channel.copyWith(
          unreadCount: 0,
          lastMessageAt: channel.lastMessageAt ?? listed?.lastMessageAt,
        ),
      ),
      canManageMembers: management.canManage,
      moderator: user?.role == 'admin',
    );
  }

  /// What a clicked link opens here ([readChannelLink]); neither id for a
  /// link that opens as any other.
  Future<ChannelLinkTarget> resolveLink(String url) async {
    final session = _session();
    final OpenWebUiChannelLink? link;
    try {
      link = await readChannelLink(_container, url);
    } on ChannelLinkUnavailableException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: '$error',
      );
    } on OpenWebUiAccountChangedException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: '$error',
      );
    }
    _sameAccount(session);
    return ChannelLinkTarget(
      channelId: link?.channelId,
      threadId: link?.threadId,
    );
  }

  /// The channel in front of the user now (none: [id] null). Its new
  /// messages are read as they arrive. A [window] without one takes nothing
  /// from the window that has one.
  Future<void> focus(String? id, {String? window}) async {
    if (id == null && window != _focusedWindow) return;
    _focusedWindow = window;
    _focusedAccount = _container.read(settledActiveAccountIdProvider);
    _setFocused(id);
    if (id != null) _read(id);
  }

  /// [window] is gone, and nothing it showed is in front any more.
  void forgetWindow(String window) {
    if (_focusedWindow == window) _setFocused(null);
    _answers.remove(window)?.watch.close();
  }

  void _setFocused(String? id) {
    _focused = id;
    _container.read(shownChannelsProvider.notifier).show(_view, id);
  }

  void _subscribe(String channelId) {
    if (_open == channelId) return;
    _open = channelId;
    _container.read(channelSocketHandlerProvider.notifier).subscribe(channelId);
  }

  /// A channel's messages or a thread's, starting to listen to them.
  Future<ChannelMessages> messages(ChannelMessagesQuery query) =>
      _reached(() => _messages(query));

  Future<ChannelMessages> _messages(ChannelMessagesQuery query) async {
    final session = _session();
    final channelId = query.channelId;
    final parentId = query.parentId;
    if (parentId == null) return _ownMessages(session, query);
    final provider = threadMessagesProvider(channelId, parentId);
    final key = '$channelId/$parentId';
    _watch(channelId, parentId, provider, () {
      return _container.read(provider.notifier);
    });
    ChannelMessageDto? parent;
    final (messages, hasOlder) = await _readList(
      session,
      key,
      _container.read(provider.notifier),
      provider,
      older: query.older,
      beside: query.older
          ? null
          : () async => parent = await _threadRoot(channelId, parentId),
    );
    return ChannelMessages(
      channelId: channelId,
      parentId: parentId,
      // Open WebUI answers a thread with its parent among the replies; the
      // parent is shown above them already.
      messages: <ChannelMessageDto>[
        for (final message in messages)
          if (message.id != parentId) _message(message),
      ],
      hasOlder: hasOlder,
      parent: parent,
      unsent: query.older ? const [] : _unsent(channelId, parentId),
    );
  }

  Future<ChannelMessageDto> post(ChannelPost post) async {
    final content = composerWireText(
      post.content,
      post.mentions,
      model: null,
    ).trim();
    if (content.isEmpty && post.files.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a message needs text or a file',
      );
    }
    _api();
    return _send(
      post.channelId,
      content: content,
      parentId: post.parentId,
      replyToId: post.parentId == null ? post.replyToId : null,
      files: <Map<String, dynamic>>[
        for (final file in post.files)
          <String, dynamic>{
            'type': file.image ? 'image' : 'file',
            'id': file.id,
            'url': file.id,
            'name': file.name,
            'size': ?file.size,
            'status': 'uploaded',
            'content_type': ?file.contentType,
          },
      ],
    );
  }

  Future<ChannelMessageDto> editMessage(ChannelMessageEdit edit) async {
    final content = edit.content.trim();
    if (content.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a message needs text',
      );
    }
    final session = _session();
    _api();
    final before = _held(edit.channelId, edit.messageId);
    await _changes.edit(edit.channelId, edit.messageId, content);
    _sameAccount(session);
    // A list read again meanwhile can be without it.
    return _message(
      _shown(_held(edit.channelId, edit.messageId)) ??
          before?.copyWith(content: content) ??
          ChannelMessage(
            id: edit.messageId,
            channelId: edit.channelId,
            content: content,
          ),
    );
  }

  /// What is stored of [query]'s channel or thread and wasn't sent.
  Future<ChannelMessages> unsent(ChannelMessagesQuery query) async {
    final session = _session();
    await _sends.open(query.channelId);
    _sameAccount(session);
    return ChannelMessages(
      channelId: query.channelId,
      parentId: query.parentId,
      unsent: _unsent(query.channelId, query.parentId),
    );
  }

  /// Lets go of a message that wasn't sent, in every window.
  Future<void> dropUnsent(ChannelMessageRef ref) async {
    final session = _session();
    final send = _container
        .read(channelSendsProvider)
        .where((send) => send.id == ref.messageId && send.failed)
        .firstOrNull;
    if (send == null) return;
    final isGone = await _sends.drop(send.id);
    _sameAccount(session);
    if (!isGone) {
      throw const RpcError(
        code: ConduitErrorCodes.internal,
        debugMessage: 'the unsent message could not be deleted here',
      );
    }
    _foundLate(send);
  }

  Future<void> deleteMessage(ChannelMessageRef ref) async {
    final session = _session();
    _api();
    await _changes.delete(ref.channelId, ref.messageId);
    _sameAccount(session);
  }

  /// Shown in every window with the press ([_announceChanges]); the answer says
  /// whether the server took it.
  Future<void> react(ChannelReact react) async {
    final session = _session();
    _api();
    await _changes.react(
      react.channelId,
      _held(react.channelId, react.messageId) ??
          ChannelMessage(id: react.messageId, channelId: react.channelId),
      react.emoji,
      on: react.add,
    );
    _sameAccount(session);
  }

  Future<void> pin(ChannelPin pin) async {
    final session = _session();
    _api();
    await _changes.pin(
      pin.channelId,
      _held(pin.channelId, pin.messageId) ??
          ChannelMessage(id: pin.messageId, channelId: pin.channelId),
      pinned: pin.pinned,
    );
    _sameAccount(session);
  }

  void typing(ChannelTyping typing) => _container
      .read(channelSocketHandlerProvider.notifier)
      .emitTyping(typing.channelId, typing: typing.typing);

  /// The user marks the channel read, open or not: all the list knows of it.
  Future<void> markRead(String channelId) async {
    raiseNewestShown(
      _container.read(newestShownInChannelsProvider),
      channelId,
      _listed(channelId)?.lastMessageAt ?? 0,
    );
    _read(channelId);
  }

  void _read(String channelId) {
    _container
        .read(channelSocketHandlerProvider.notifier)
        .emitLastReadAt(channelId);
    _container.read(channelsListProvider.notifier).markRead(channelId);
  }

  // ── People ────────────────────────────────────────────────────────────

  Future<ChannelMembers> members(String channelId) async {
    final session = _session();
    final raw = await _api().getChannelMembers(channelId);
    _sameAccount(session);
    final users = raw['users'];
    return ChannelMembers(
      users: <ChannelUser>[
        if (users is List)
          for (final user in users)
            if (user is Map && user['id'] != null)
              ChannelUser(id: '${user['id']}', name: '${user['name'] ?? ''}'),
      ],
    );
  }

  /// The channel's members whose name starts what follows an `@`: the
  /// server's own search, by name. The user is left out.
  Future<MentionList> mentions(ChannelMentionQuery query) async {
    final session = _session();
    final raw = await _api().getChannelMembers(
      query.channelId,
      query: query.query.trim().isEmpty ? null : query.query.trim(),
      orderBy: 'name',
      direction: 'asc',
    );
    _sameAccount(session);
    final me = _me;
    final users = raw['users'];
    return MentionList(
      users: <MentionTarget>[
        if (users is List)
          for (final user in users)
            if (cm.ChannelMember.fromJson(user) case final member?
                when member.id != me)
              MentionTarget(
                id: member.id,
                name: member.name,
                detail: member.email,
              ),
      ],
    );
  }

  /// A page of the members sheet, from the core's member list for the
  /// owner who opened it.
  Future<ChannelMemberPage> memberPage(ChannelMemberQuery query) async {
    final owner = await _members(query.channelId);
    final controller = _container.read(
      cm.channelMembersControllerProvider(owner).notifier,
    );
    if (query.more) {
      await controller.loadMore();
    } else {
      await controller.setQuery(query.query);
    }
    await _settledMembers(owner);
    return _page(owner);
  }

  Future<ChannelMemberChange> addMembers(ChannelMembersAdd add) async {
    final owner = await _members(add.channelId);
    final result = await _container
        .read(cm.channelMembersControllerProvider(owner).notifier)
        .addMembers(userIds: add.userIds, groupIds: add.groupIds);
    await _settledMembers(owner);
    await _refreshCount(add.channelId);
    return ChannelMemberChange(result: _result(result), page: _page(owner));
  }

  Future<ChannelMemberChange> removeMember(ChannelMemberRemove remove) async {
    final owner = await _members(remove.channelId);
    final result = await _container
        .read(cm.channelMembersControllerProvider(owner).notifier)
        .removeMember(remove.userId);
    await _settledMembers(owner);
    await _refreshCount(remove.channelId);
    return ChannelMemberChange(result: _result(result), page: _page(owner));
  }

  /// The member list's owner for [channelId], captured once and kept while
  /// it stays current, as mobile's sheet holds one owner while open.
  Future<cm.ChannelMembersOwner> _members(String channelId) async {
    final held = _membersOwner;
    if (held != null &&
        held.channelId == channelId &&
        held.isCurrent(_container.read)) {
      return held;
    }
    // The core's rules read the active channel and the permissions.
    final session = _session();
    if (_container.read(activeChannelProvider)?.id != channelId) {
      final channel = Channel.fromJson(await _api().getChannel(channelId));
      _sameAccount(session);
      _container.read(channelsListProvider.notifier).opened(channel);
    }
    await _permissions();
    _sameAccount(session);
    final owner = cm.ChannelMembersOwner.capture(_container.read, channelId);
    if (owner == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'channel members live on the server; sign in first',
      );
    }
    _membersWatch?.close();
    _membersOwner = owner;
    _membersWatch = _container.listen(
      cm.channelMembersControllerProvider(owner),
      (_, _) {},
    );
    _managementWatch?.close();
    _managementWatch = _container.listen(
      cm.channelMemberManagementProvider(owner),
      (_, _) {},
    );
    return owner;
  }

  /// Waits while the list's first page is on its way.
  Future<void> _settledMembers(cm.ChannelMembersOwner owner) async {
    final provider = cm.channelMembersControllerProvider(owner);
    for (var i = 0; i < 200; i++) {
      final state = _container.read(provider);
      if (state.phase != cm.ChannelMembersPhase.loading &&
          !state.loadingMore &&
          !state.mutating) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  ChannelMemberPage _page(cm.ChannelMembersOwner owner) {
    final state = _container.read(cm.channelMembersControllerProvider(owner));
    final management = _container.read(
      cm.channelMemberManagementProvider(owner),
    );
    final me = _me;
    return ChannelMemberPage(
      channelId: owner.channelId,
      query: state.query,
      phase: switch (state.phase) {
        cm.ChannelMembersPhase.loading => ChannelMemberListPhase.loading,
        cm.ChannelMembersPhase.ready => ChannelMemberListPhase.ready,
        cm.ChannelMembersPhase.failed => ChannelMemberListPhase.failed,
        cm.ChannelMembersPhase.ownerChanged =>
          ChannelMemberListPhase.ownerChanged,
      },
      members: <ChannelMemberDto>[
        for (final member in state.members)
          ChannelMemberDto(
            id: member.id,
            name: member.name,
            email: member.email,
            role: member.role,
            active: member.isActive,
            me: member.id == me,
          ),
      ],
      total: state.total,
      hasMore: state.hasMore,
      loadMoreFailed: state.loadMoreFailed,
      canManage: management.canManage,
      allowUsers: management.allowUsers,
      allowGroups: management.allowGroups,
    );
  }

  static ChannelMemberChangeResult _result(
    cm.ChannelMemberMutationResult result,
  ) => switch (result) {
    cm.ChannelMemberMutationResult.done => ChannelMemberChangeResult.done,
    cm.ChannelMemberMutationResult.ownerChanged =>
      ChannelMemberChangeResult.ownerChanged,
    cm.ChannelMemberMutationResult.notPermitted =>
      ChannelMemberChangeResult.notPermitted,
    cm.ChannelMemberMutationResult.denied => ChannelMemberChangeResult.denied,
    cm.ChannelMemberMutationResult.failed => ChannelMemberChangeResult.failed,
    cm.ChannelMemberMutationResult.busy => ChannelMemberChangeResult.busy,
  };

  /// Reads the channel again after a member change, so its count is the
  /// server's (as mobile's toolbar does).
  Future<void> _refreshCount(String channelId) async {
    try {
      final session = _session();
      final channel = Channel.fromJson(await _api().getChannel(channelId));
      _sameAccount(session);
      if (_container.read(activeChannelProvider)?.id == channelId) {
        _container.read(channelsListProvider.notifier).opened(channel);
      }
      _container
          .read(channelsListProvider.notifier)
          .setUserCount(channelId, channel.userCount);
    } on Object {
      // The count catches up the next time the channel opens.
    }
  }

  // ── Apps ──────────────────────────────────────────────────────────────

  /// Presses button [action] of an app's message. An answer for the asker
  /// alone comes back; one to everyone arrives as a message.
  Future<ChannelAppActionResult> appAction(ChannelAppAction action) async {
    final api = _api();
    final session = _session();
    var message = _find(action.channelId, action.messageId);
    if (message == null) {
      final json = await api.getChannelMessage(
        action.channelId,
        action.messageId,
      );
      _sameAccount(session);
      if (json != null) message = ChannelMessage.fromJson(json);
    }
    final appId = message?.appId;
    if (message == null || appId == null) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'that is not an app message',
      );
    }
    final Map<String, dynamic> json;
    try {
      json = await api.createAppInteraction(
        appId,
        messageId: message.id,
        actionId: action.actionId,
      );
    } on DioException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        args: saidArgs(serverSaid(error)),
        debugMessage: 'app interaction failed: ${error.response?.statusCode}',
      );
    }
    _sameAccount(session);
    final reply = AppChannelReply.fromJson(json);
    if (reply == null || !reply.showsToAskerOnly) {
      return const ChannelAppActionResult();
    }
    return ChannelAppActionResult(
      reply: ChannelAppReplyEvent(
        channelId: action.channelId,
        messageId: message.id,
        parentId: action.parentId,
        appId: appId,
        appName: message.user?.name,
        reply: _reply(reply),
      ),
    );
  }

  void _onAppEvent(Map<String, dynamic> event) {
    final parsed = AppChannelReplyEvent.fromJson(event);
    if (parsed == null || parsed.reply.isAck) return;
    _events?.emit(
      ConduitEventSpecs.channelsAppReply,
      ChannelAppReplyEvent(
        channelId: parsed.channelId,
        messageId: parsed.messageId,
        parentId: parsed.parentId,
        appId: parsed.appId,
        appName: parsed.appName,
        reply: _reply(parsed.reply),
      ),
      scope: scopeFor(parsed.channelId),
    );
  }

  static ChannelAppReplyDto _reply(AppChannelReply reply) => ChannelAppReplyDto(
    kind: switch (reply.type) {
      'update' => ChannelAppReplyKind.update,
      'download' => ChannelAppReplyKind.download,
      'error' => ChannelAppReplyKind.error,
      _ => ChannelAppReplyKind.message,
    },
    title: reply.title,
    content: reply.content,
    filename: reply.filename,
    embeds: reply.embeds.map(_embed).toList(growable: false),
    actions: reply.actions.map(_action).toList(growable: false),
  );

  static ChannelAppEmbedDto _embed(AppEmbed embed) => ChannelAppEmbedDto(
    title: embed.title,
    description: _display(embed.description),
    url: _web(embed.url),
    color: embed.color,
    authorName: embed.authorName,
    footerText: embed.footerText,
    thumbnailUrl: _web(embed.thumbnailUrl),
    fields: <ChannelAppFieldDto>[
      for (final field in embed.fields)
        ChannelAppFieldDto(
          name: field.name,
          value: _display(field.value),
          inline: field.inline,
        ),
    ],
  );

  static ChannelAppActionDto _action(AppAction action) => ChannelAppActionDto(
    label: action.label,
    actionId: action.actionId,
    url: _web(action.url),
  );

  /// Only http(s) links from an app reach a window.
  static String? _web(String? url) {
    if (url == null) return null;
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
      return null;
    }
    return url;
  }

  // ── The socket ────────────────────────────────────────────────────────

  void _bindSocket(SocketService? socket) {
    if (identical(socket, _boundSocket)) return;
    if (keepsChannelList) _boundSocket?.roomsJoinedHandler = null;
    _boundSocket = socket;
    _channelEvents?.dispose();
    _channelEvents = null;
    _appEvents?.dispose();
    _appEvents = null;
    unawaited(_reconnects?.cancel());
    _reconnects = null;
    if (socket == null) return;
    // Every channel's events, open or not, as mobile's notification
    // listener hears them.
    _channelEvents = socket.addChannelEventHandler(
      requireFocus: false,
      handler: (event, _) => _onChannelEvent(event),
    );
    _appEvents = socket.addAppEventHandler(_onAppEvent);
    if (keepsChannelList) {
      socket.roomsJoinedHandler = () =>
          _container.read(channelsListProvider.notifier).onRoomsJoined();
    }
    _reconnects = socket.onReconnect.listen((_) {
      // Unread counts drift while disconnected, and Socket.IO replays no
      // channel history: read the list again, and every list a window
      // shows from its newest page.
      for (final key in _watched.keys) {
        _reloaded.add(key);
      }
      if (!keepsChannelList) return;
      unawaited(
          _container.read(channelsListProvider.notifier).refresh(quiet: true),
        );
      _container.invalidate(channelMessagesProvider);
      _container.invalidate(threadMessagesProvider);
    });
  }

  /// The notification scope of the account the socket belongs to: the
  /// active Open WebUI account. Null before an account settles, when
  /// nothing can be attributed to one.
  String? get _notificationScope {
    final accountId = _container.read(settledActiveAccountIdProvider);
    if (accountId == null || accountId.isEmpty) return null;
    return NotificationScope.openWebUi(accountId).value;
  }

  void _onChannelEvent(Map<String, dynamic> event) {
    try {
      // A mute set here or in another session reaches the list.
      if (parseChannelMuteEvent(event) case final mute?) {
        if (keepsChannelList) {
          _container
              .read(channelsListProvider.notifier)
              .setMuted(mute.channelId, mute.isChannelMuted);
        }
        return;
      }
      final envelope = event['data'];
      final type = envelope is Map ? envelope['type'] : null;
      if (envelope is Map) _onRootEvent(event, type, envelope['data']);
      // A direct message someone started, or a channel the user was added
      // to: the list learns of it.
      if (type == 'channel:created') {
        unawaited(
          _container.read(channelsListProvider.notifier).refresh(quiet: true),
        );
        return;
      }
      final me = _me;
      // Until the user is known, the user's own messages cannot be told
      // apart: count nothing.
      if (me == null || me.isEmpty) return;
      final scope = _notificationScope;
      if (scope == null) return;
      final notification = _classifier.classifyChannelEvent(
        event,
        currentUserId: me,
        scope: scope,
      );
      if (notification == null || !_fresh(notification.dedupKey)) return;
      final channelId = notification.sourceId;
      // In front of the user: its messages tell when it is read.
      if (channelId == _focused) return;
      final data = envelope is Map ? envelope['data'] : null;
      if (_listed(channelId) == null) {
        unawaited(
          _container.read(channelsListProvider.notifier).refresh(quiet: true),
        );
      } else if (keepsChannelList) {
        _container
            .read(channelsListProvider.notifier)
            .bumpUnread(channelId, postedAt: notification.postedAt);
      }
      if (!announcesPosts) return;
      final author = data is Map ? data['user'] : null;
      unawaited(
        _announcePost(
          channelId: channelId,
          messageId: data is Map ? '${data['id'] ?? ''}' : '',
          author: author is Map ? '${author['name'] ?? ''}' : '',
          // Not the preview, which is cut and names a mention.
          content: data is Map ? '${data['content'] ?? ''}' : '',
          me: me,
          session: _session(),
        ),
      );
    } on Object {
      // A malformed envelope is no message: nothing to count.
    }
  }

  /// Tells the windows someone else posted in [channelId], with whether
  /// it alerts. Like Open WebUI, the channel's setting comes from the list,
  /// or from the channel itself when the list does not hold it yet, and a
  /// message whose channel cannot be read does not notify.
  Future<void> _announcePost({
    required String channelId,
    required String messageId,
    required String author,
    required String content,
    required String me,
    required Object session,
  }) async {
    var channel = _listed(channelId);
    if (channel == null) {
      try {
        channel = Channel.fromJson(await _api().getChannel(channelId));
      } on Object {
        return;
      }
    }
    // Read under another account: its notice is not the next one's.
    if (_disposed || _me != me || !identical(session, _session())) return;
    final summary = _summarize(channel);
    _events?.emit(
      ConduitEventSpecs.channelsPosted,
      ChannelPosted(
        channelId: channelId,
        messageId: messageId,
        author: author,
        channelTitle: channel.isDm ? '' : summary.title,
        kind: summary.kind,
        alert: shouldNotifyChannelMessage(
          isMuted: channel.isChannelMuted,
          content: content,
          userId: me,
        ),
        mention: shouldNotifyChannelMessage(
          isMuted: true,
          content: content,
          userId: me,
        ),
      ),
    );
  }

  bool _fresh(String key) {
    if (!_seen.add(key)) return false;
    if (_seen.length > 256) _seen.remove(_seen.first);
    return true;
  }

  // ── Watching lists ────────────────────────────────────────────────────

  void _watch(
    String channelId,
    String? parentId,
    ProviderListenable<AsyncValue<List<ChannelMessage>>> provider,
    LiveMessages Function() list,
  ) {
    if (_disposed) return;
    final key = parentId == null ? channelId : '$channelId/$parentId';
    _watched.putIfAbsent(
      key,
      () => _container.listen<AsyncValue<List<ChannelMessage>>>(provider, (
        _,
        next,
      ) {
        if (next.isLoading || !next.hasValue) return;
        _announce(key, channelId, parentId, next.requireValue, list);
      }),
    );
    _again[key] = () {
      final held = _container.read(provider);
      if (held.isLoading || !held.hasValue || !_snapshots.containsKey(key)) {
        return;
      }
      _announce(key, channelId, parentId, held.requireValue, list);
    };
  }

  /// Tells a window what changed in the list [key] since it was last told.
  void _announce(
    String key,
    String channelId,
    String? parentId,
    List<ChannelMessage> held,
    LiveMessages Function() list,
  ) {
    final events = _events;
    final next = _allShown(held);
    final before = _snapshots[key];
    _snapshots[key] = next;
    if (events == null) return;
    bool? older;
    // Read anew, the list ends before the older ones it had loaded: those are
    // not gone.
    var startsOver = false;
    try {
      final messages = list();
      older = messages.hasMore();
      startsOver =
          messages.pagesRead != _pages[key] &&
          older &&
          before != null &&
          before.isNotEmpty &&
          next.every((message) => message.id != before.last.id);
      _pages[key] = messages.pagesRead;
    } on Object {
      older = null;
    }
    if (before == null || _reloaded.remove(key) || startsOver) {
      events.emit(
        ConduitEventSpecs.channelsMessage,
        ChannelMessagesChanged(
          channelId: channelId,
          parentId: parentId,
          full: true,
          hasOlder: older,
        ),
        scope: scopeFor(channelId),
      );
      return;
    }
    final previous = <String, ChannelMessage>{
      for (final message in before) message.id: message,
    };
    final upserts = <ChannelMessageDto>[];
    final present = <String>{};
    for (final message in next) {
      present.add(message.id);
      if (parentId != null && message.id == parentId) continue;
      final old = previous[message.id];
      if (old == null || (!identical(old, message) && old != message)) {
        if (!_waitsForAnswer(message)) upserts.add(_message(message));
      }
    }
    final removed = <String>[
      for (final id in previous.keys)
        if (!present.contains(id) && id != parentId) id,
    ];
    if (upserts.isEmpty && removed.isEmpty) return;
    events.emit(
      ConduitEventSpecs.channelsMessage,
      ChannelMessagesChanged(
        channelId: channelId,
        parentId: parentId,
        upserts: upserts,
        removed: removed,
        hasOlder: older,
      ),
      scope: scopeFor(channelId),
    );
  }

  /// Reads one message again and puts it in the list that shows it: after
  /// a reaction or a pin, which the API answers without the message.
  Future<void> _refresh(String channelId, String messageId) async {
    final session = _session();
    final json = await _api().getChannelMessage(channelId, messageId);
    _sameAccount(session);
    if (json == null) return;
    final message = ChannelMessage.fromJson(json);
    final parentId = message.parentId;
    if (parentId == null || parentId.isEmpty) {
      _container
          .read(channelMessagesProvider(channelId).notifier)
          .updateMessage(message);
      // The read of one message names a webhook's maker ([readThreadRoot]).
      final named = message.webhookId == null || message.namesItsWebhook;
      _changeRoot(
        channelId,
        messageId,
        (root) => named ? message : message.copyWith(user: root.user),
      );
      return;
    }
    final thread = threadMessagesProvider(channelId, parentId);
    if (_container.read(thread.exists)) {
      _container.read(thread.notifier).updateMessage(message);
    }
  }

  /// A message a loaded list holds.
  ChannelMessage? _find(String channelId, String messageId) {
    for (final entry in _snapshots.entries) {
      if (entry.key != channelId && !entry.key.startsWith('$channelId/')) {
        continue;
      }
      for (final message in entry.value) {
        if (message.id == messageId) return message;
      }
    }
    return null;
  }

  // ── Helpers ───────────────────────────────────────────────────────────

  ApiService _api() {
    final api = _container.read(apiServiceProvider);
    if (api == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'channels live on the server; sign in first',
      );
    }
    return api;
  }

  String? get _me => _container.read(currentUserProvider2)?.id;

  bool get _admin => _container.read(currentUserProvider2)?.role == 'admin';

  Channel? _listed(String id) {
    for (final channel
        in _container.read(channelsListProvider).value ?? const <Channel>[]) {
      if (channel.id == id) return channel;
    }
    return null;
  }

  /// The account's permissions, for a non-admin; null when unreadable.
  Future<Map<String, dynamic>?> _permissions() async {
    if (_admin) return null;
    try {
      return await _container
          .read(userPermissionsProvider.future)
          .timeout(const Duration(seconds: 5));
    } on Object {
      return null;
    }
  }

  /// New Channel: channels on, and an admin or a user the server's
  /// `features.channels` permission lets (Open WebUI's create route).
  Future<bool> _canCreate() async {
    if (!_container.read(channelsFeatureEnabledProvider)) return false;
    if (_container.read(currentUserProvider2) == null) return false;
    if (_admin) return true;
    final permissions = await _permissions();
    final features = permissions?['features'];
    return !(features is Map && features['channels'] == false);
  }

  ChannelSummary _summarize(Channel channel) {
    final me = _me;
    final actions = channelActions(channel, userId: me, admin: _admin);
    return ChannelSummary(
      id: channel.id,
      name: channel.name,
      description: channel.description,
      private: channel.isPrivate,
      unread: channel.unreadCount,
      lastMessageAtMs: _ms(channel.lastMessageAt ?? channel.updatedAt),
      manager: actions.ownerOrAdmin,
      canPost: actions.post,
      userCount: channel.userCount,
      kind: channel.isDm
          ? ChannelKind.dm
          : channel.isGroup
          ? ChannelKind.group
          : ChannelKind.standard,
      title: channelDisplayName(channel, fallback: '', excludingUserId: me),
      muted: channel.isChannelMuted,
      canDelete: actions.delete,
      canLeave: actions.leave,
    );
  }

  ChannelMessageDto _message(ChannelMessage message) {
    final me = _me;
    final created = _ms(message.createdAt) ?? 0;
    final updated = _ms(message.updatedAt);
    final model = isModelMessage(message);
    final app = message.isAppMessage;
    final senderId = channelMessageSender(message) ?? '';
    final name = messageDisplayName(message);
    final reply = message.replyToMessage;
    return ChannelMessageDto(
      id: message.id,
      channelId: message.channelId ?? '',
      // A model answering in a channel posts as the user who asked it; its
      // own name is in the message's meta, and that is who is speaking.
      user: model
          ? ChannelUser(id: 'model:$senderId', name: name)
          : message.user == null && !app
          ? null
          : ChannelUser(
              id: app ? 'app:${message.appId}' : message.user!.id,
              name: message.user?.name ?? name,
            ),
      content: message.content,
      display: _display(message.content),
      parentId: message.parentId,
      pinned: message.isPinned,
      replyCount: message.replyCount,
      createdAtMs: created,
      // Open WebUI stamps both on creation; only a later one is an edit.
      editedAtMs: updated != null && updated > created + 1000 ? updated : null,
      reactions: <ChannelReaction>[
        for (final reaction in reactionsByEmoji(message.reactions, userId: me))
          ChannelReaction(
            name: reaction.emoji,
            count: reaction.count,
            mine: reaction.mine.isNotEmpty,
            names: reaction.people,
          ),
      ],
      mine: !app && me != null && (message.userId ?? message.user?.id) == me,
      senderKey: model
          ? 'model:$senderId'
          : app
          ? 'app:$senderId'
          : senderId,
      senderKind: model
          ? ChannelSenderKind.model
          : app
          ? ChannelSenderKind.app
          : ChannelSenderKind.user,
      files: _files(message.data?['files']),
      app: app
          ? ChannelAppContentDto(
              appId: message.appId!,
              embeds: message.appEmbeds.map(_embed).toList(growable: false),
              actions: message.appActions.map(_action).toList(growable: false),
            )
          : null,
      replyToId: message.replyToId,
      replyTo: reply == null
          ? null
          : ChannelReplyPreview(
              name: messageDisplayName(reply),
              text: stripMentions(reply.previewText),
            ),
      latestReplyAtMs: _ms(message.latestReplyAt),
    );
  }

  static List<ChannelFileDto> _files(Object? files) {
    if (files is! List) return const <ChannelFileDto>[];
    final out = <ChannelFileDto>[];
    for (final file in files) {
      if (file is! Map) continue;
      final id = chatFileShownId(file);
      if (id == null || id.isEmpty) continue;
      final size = file['size'];
      final type = file['content_type'];
      out.add(
        ChannelFileDto(
          id: id,
          name: '${file['name'] ?? ''}',
          image: isImageFile(file),
          size: size is num ? size.toInt() : null,
          contentType: type is String ? type : null,
        ),
      );
    }
    return out;
  }

  /// [content] as a window draws it: mentions as bold `@Name`, then the
  /// shared plain-markdown rules (math, escaped HTML and dollars).
  static String _display(String content) {
    if (content.isEmpty) return content;
    final mentions = replaceMentions(content, (label) => '**@$label**');
    return md.normalizeTextForPlainMarkdown(
      md.ConduitMarkdownPreprocessor.normalize(mentions),
      hasSources: false,
    );
  }

  /// Milliseconds from whatever Open WebUI stored: it has used seconds,
  /// milliseconds and nanoseconds in different places.
  static int? _ms(int? stamp) => switch (stamp) {
    null => null,
    final v when v > 100000000000000000 => v ~/ 1000000,
    final v when v > 100000000000000 => v ~/ 1000,
    final v when v > 100000000000 => v,
    final v => v * 1000,
  };
}
