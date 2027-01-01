import 'dart:async';
import 'dart:developer' as developer;

import 'package:clock/clock.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/models/channel_message.dart';

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/services/openwebui_response_stream.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/persisted_message_content.dart';

import 'channel_providers.dart';
import 'channel_sends.dart';
import 'channel_drafts.dart';

part 'channel_socket_handler.g.dart';

/// The channel and state named by an Open WebUI `channel:mute` event, or null
/// for any other event. The server sends it to the user's own sessions after
/// `POST /channels/{id}/members/mute` (routers/channels.py):
/// `{channel_id, data: {type: 'channel:mute', data: {is_channel_muted}}}`.
({String channelId, bool isChannelMuted})? parseChannelMuteEvent(
  Map<String, dynamic> event,
) {
  final envelope = event['data'];
  if (envelope is! Map || envelope['type'] != 'channel:mute') return null;
  final channelId = event['channel_id'];
  final data = envelope['data'];
  final muted = data is Map ? data['is_channel_muted'] : null;
  if (channelId is! String || channelId.isEmpty || muted is! bool) return null;
  return (channelId: channelId, isChannelMuted: muted);
}

/// Manages socket event subscriptions for real-time channel updates.
///
/// Call [subscribe] when entering a channel view and [unsubscribe]
/// when leaving. Incoming events are dispatched to the appropriate
/// [ChannelMessages] notifier.
@Riverpod(keepAlive: true)
class ChannelSocketHandler extends _$ChannelSocketHandler {
  String? _activeChannelId;
  SocketEventSubscription? _subscription;
  SocketService? _subscriptionSocket;
  Object? _subscriptionAuthSessionEpoch;
  final Map<String, Timer> _typingTimers = {};
  int _subscriptionGeneration = 0;

  /// One stretch of listening to a channel without a break.
  Object? _stretch;

  /// The replies a model is writing in the channel, by message id. Open
  /// WebUI 0.14.0 sends each as `message:response:completion` events, one
  /// per piece of text, and a `message:update` once it has all of it.
  final Map<String, _ReplyStream> _replyStreams = {};

  /// The thread of each reply that arrived while subscribed. A reply's
  /// stream events name the reply alone.
  final Map<String, String> _replyThreads = {};

  /// The replies whose text so far is being read (null), or could not be
  /// (when): a list holds a reply without its output items, and stream
  /// events add to them.
  final Map<String, DateTime?> _replyReads = {};

  /// How long after a read of a reply failed the next event asks again.
  static const _replyReadRetry = Duration(seconds: 2);

  /// Shows what [_replyStreams] have added up to: one change of the list
  /// for the events of [_replyStreamInterval], not one each.
  Timer? _replyStreamFlush;
  static const _replyStreamInterval = Duration(milliseconds: 100);

  @override
  void build() {
    final socket = ref.watch(socketServiceProvider);
    final authSessionEpoch = ref.watch(openWebUiAuthSessionEpochProvider);
    final activeChannelId = _activeChannelId;
    _stretch = null;
    final replacingOwner = _subscriptionSocket != null;
    _disposeSubscription(clearActiveChannel: false);
    if (activeChannelId != null && socket != null) {
      _bindSubscription(activeChannelId, socket, authSessionEpoch);
    }
    if (replacingOwner) {
      Future<void>.microtask(() {
        if (ref.mounted) {
          ref.read(channelTypingUsersProvider.notifier).clear();
        }
      });
    }
    ref.onDispose(() {
      _disposeSubscription(clearActiveChannel: false);
    });
  }

  /// Subscribes to socket events for the given [channelId].
  ///
  /// Any previous subscription is cleaned up before registering the new one.
  void subscribe(String channelId) {
    // Listened to already: what is on its way still comes.
    if (_ownsSubscription(channelId, _subscriptionGeneration)) return;
    final socket = ref.read(socketServiceProvider);
    unsubscribe();
    _activeChannelId = channelId;

    if (socket == null) return;
    _bindSubscription(
      channelId,
      socket,
      ref.read(openWebUiAuthSessionEpochProvider),
    );
  }

  void _bindSubscription(
    String channelId,
    SocketService socket,
    Object authSessionEpoch,
  ) {
    final generation = _subscriptionGeneration;
    _stretch ??= Object();
    _subscriptionSocket = socket;
    _subscriptionAuthSessionEpoch = authSessionEpoch;

    _subscription = socket.addChannelEventHandler(
      conversationId: channelId,
      requireFocus: false,
      handler: (event, ack) {
        _handleEvent(event, generation);
      },
    );

    developer.log(
      'Subscribed to channel events: $channelId',
      name: 'channel_socket',
    );
  }

  /// What [channelId] is heard by now: an equal answer for as long as no
  /// message in it, or in its threads, can have been missed. Null while it is
  /// not the channel listened to, or the connection is not in its room.
  Object? hearing(String channelId) {
    final socket = _subscriptionSocket;
    if (_activeChannelId != channelId || !_isInRooms(socket)) return null;
    return (_stretch, socket!.sessionId);
  }

  static bool _isInRooms(SocketService? socket) =>
      socket?.signedInUserId != null && socket!.isConnected;

  /// [hearing] for a page of [channelId] that is asked for now. A page on the
  /// screen begins to listen in the turn after it asks, before the server can
  /// have answered: over a connection that is there already, that misses
  /// nothing.
  Object? Function() hearingFromNow(String channelId) {
    var heard = hearing(channelId);
    final socket = ref.read(socketServiceProvider);
    if (heard == null && _isInRooms(socket)) {
      final ref = this.ref;
      final connection = socket!.sessionId;
      Timer.run(() {
        if (ref.mounted &&
            identical(ref.read(socketServiceProvider), socket) &&
            socket.sessionId == connection) {
          heard = hearing(channelId);
        }
      });
    }
    return () => heard;
  }

  /// Unsubscribes from the current channel's socket events.
  void unsubscribe() {
    _stretch = null;
    _disposeSubscription(clearActiveChannel: true);
    ref.read(channelTypingUsersProvider.notifier).clear();
  }

  void _disposeSubscription({required bool clearActiveChannel}) {
    _subscriptionGeneration += 1;
    _subscription?.dispose();
    _subscription = null;
    _subscriptionSocket = null;
    _subscriptionAuthSessionEpoch = null;
    if (clearActiveChannel) {
      _activeChannelId = null;
    }

    // Clear typing indicators.
    for (final timer in _typingTimers.values) {
      timer.cancel();
    }
    _typingTimers.clear();

    _replyStreamFlush?.cancel();
    _replyStreamFlush = null;
    _replyStreams.clear();
    _replyThreads.clear();
    _replyReads.clear();
  }

  /// Emits a read-status update to the server via socket.
  void emitLastReadAt(String channelId) =>
      sendChannelRead(ref.read(socketServiceProvider), channelId);

  /// Emits a typing indicator to the server, as Open WebUI's page does.
  void emitTyping(String channelId, {bool typing = true}) {
    final socket = ref.read(socketServiceProvider);
    if (socket == null) return;
    socket.emit('events:channel', {
      'channel_id': channelId,
      'message_id': null,
      'data': {
        'type': 'typing',
        'data': {'typing': typing},
        // Where versions of Conduit before this form look for it.
        'typing': typing,
      },
    });
  }

  // -- Private helpers ------------------------------------------------

  bool _ownsSubscription(String channelId, int generation) {
    final socket = _subscriptionSocket;
    final authSessionEpoch = _subscriptionAuthSessionEpoch;
    return ref.mounted &&
        generation == _subscriptionGeneration &&
        _activeChannelId == channelId &&
        socket != null &&
        authSessionEpoch != null &&
        identical(ref.read(socketServiceProvider), socket) &&
        identical(
          ref.read(openWebUiAuthSessionEpochProvider),
          authSessionEpoch,
        );
  }

  /// Handles an incoming channel socket event.
  ///
  /// OpenWebUI wraps the payload in a nested envelope:
  /// ```json
  /// {
  ///   "channel_id": "...",
  ///   "data": {
  ///     "type": "message",
  ///     "data": { ...message fields... }
  ///   }
  /// }
  /// ```
  void _handleEvent(Map<String, dynamic> event, int generation) {
    final channelId = _activeChannelId;
    if (channelId == null || !_ownsSubscription(channelId, generation)) return;

    try {
      final envelope = event['data'];
      if (envelope is! Map<String, dynamic>) {
        developer.log(
          'Missing data envelope in channel event',
          name: 'channel_socket',
        );
        return;
      }

      final type = envelope['type'] as String?;
      final data = envelope['data'];

      switch (type) {
        case 'message':
          if (data is Map<String, dynamic>) {
            final id = data['id'];
            final parentId = data['parent_id'];
            if (id is String && parentId is String && parentId.isNotEmpty) {
              _replyThreads[id] = parentId;
            } else if (event['user'] case {'id': final String writer}) {
              _stopsTyping(writer);
            }
            unawaited(_prependHydratedMessage(channelId, data, generation));
          }
        case 'message:update':
          if (data is Map<String, dynamic>) {
            // The message as the server holds it: what its stream events
            // added up to here gives way to it.
            _replyStreams.remove(data['id']);
            _replyReads.remove(data['id']);
            unawaited(_updateHydratedMessage(channelId, data, generation));
          }
        case 'message:response:completion':
          if (data is Map<String, dynamic>) {
            _applyReplyStreamEvent(channelId, data, generation);
          }
        case 'message:delete':
          final messageId = data is Map
              ? data['id'] as String?
              : data as String?;
          _replyStreams.remove(messageId);
          _replyReads.remove(messageId);
          if (messageId != null) {
            final parentId = data is Map ? data['parent_id'] as String? : null;
            unawaited(
              ref.read(channelDraftsProvider).threadGone(channelId, messageId),
            );
            _applyToOwner(
              channelId,
              parentId,
              (messages) => messages.removeMessage(messageId),
              (thread) => thread.removeMessage(messageId),
            );
          }
        case 'message:reply':
          // The payload is the parent message itself, so its own id names the
          // message whose reply count changed.
          if (data is Map<String, dynamic>) {
            final parentId = data['id'] as String?;
            if (parentId != null) {
              unawaited(_refreshMessage(channelId, parentId, generation));
            }
          }
        case 'message:reaction:add' || 'message:reaction:remove':
          final messageId = data is Map
              ? data['message_id'] as String? ?? data['id'] as String?
              : null;
          if (messageId != null) {
            unawaited(_refreshMessage(channelId, messageId, generation));
          }
        case 'channel:delete':
          ref.read(channelsListProvider.notifier).removeChannel(channelId);
          unawaited(ref.read(channelDraftsProvider).channelGone(channelId));
        case 'channel:mute':
          if (parseChannelMuteEvent(event) case final mute?) {
            ref
                .read(channelsListProvider.notifier)
                .setMuted(mute.channelId, mute.isChannelMuted);
          }
        case 'typing':
          _handleTyping(event, channelId, generation);
        default:
          developer.log(
            'Unhandled channel event: $type',
            name: 'channel_socket',
          );
      }
    } catch (e, st) {
      developer.log(
        'Error handling channel event',
        name: 'channel_socket',
        error: e,
        stackTrace: st,
      );
    }
  }

  /// Adds one event of a model's reply to what the reply has so far.
  void _applyReplyStreamEvent(
    String channelId,
    Map<String, dynamic> data,
    int generation,
  ) {
    final id = data['id'];
    final event = data['event'];
    if (id is! String || event is! Map) return;
    var stream = _replyStreams[id];
    if (stream == null) {
      final message = _loadedMessage(channelId, _replyThreads[id], id);
      // Not in a list that is loaded: the reply is read whole with its list.
      if (message == null) return;
      final held = message.data;
      if (held == null) {
        // As the web client: events are left out until the reply's text so
        // far is read, which they then add to.
        final failedAt = _replyReads[id];
        if (!_replyReads.containsKey(id) ||
            (failedAt != null &&
                clock.now().difference(failedAt) >= _replyReadRetry)) {
          _replyReads[id] = null;
          unawaited(_readReplySoFar(channelId, id, generation));
        }
        return;
      }
      stream = _replyStreams[id] = _ReplyStream(
        _replyThreads[id],
        _outputItems(held),
      );
    }
    stream.output = applyOpenWebUIResponseStreamEvent(stream.output, event);
    stream.shown = false;
    _replyStreamFlush ??= Timer(
      _replyStreamInterval,
      () => _showReplyStreams(channelId, generation),
    );
  }

  /// Reads the reply [id] as the server has it now, its stream included, so
  /// that the events after it have the text before them to add to.
  Future<void> _readReplySoFar(
    String channelId,
    String id,
    int generation,
  ) async {
    final api = ref.read(apiServiceProvider);
    Map<String, dynamic>? data;
    try {
      data = await api?.getMessageData(channelId, id);
    } catch (e, st) {
      DebugLogger.error(
        'reply-read-failed',
        scope: 'channels/socket',
        error: e,
        stackTrace: st,
      );
    }
    // A `message:update` meanwhile is the whole reply: nothing to add to.
    if (!_replyReads.containsKey(id) ||
        !_ownsSubscription(channelId, generation) ||
        !identical(ref.read(apiServiceProvider), api)) {
      return;
    }
    final message = _loadedMessage(channelId, _replyThreads[id], id);
    if (data == null || message == null) {
      // Asked again by an event after a pause, not by each one.
      _replyReads[id] = clock.now();
      return;
    }
    final output = _outputItems(data);
    _replyStreams[id] = _ReplyStream(_replyThreads[id], output);
    final text = outputItemsMessageText(output);
    _applyUpdate(
      channelId,
      message.copyWith(
        content: text.isEmpty ? message.content : text,
        data: {...data, 'output': output},
      ),
    );
  }

  static List<Map<String, dynamic>> _outputItems(Map<String, dynamic> data) {
    final output = data['output'];
    return [
      if (output is List)
        for (final item in output)
          if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  void _showReplyStreams(String channelId, int generation) {
    _replyStreamFlush = null;
    if (!_ownsSubscription(channelId, generation)) return;
    for (final MapEntry(key: id, value: stream) in _replyStreams.entries) {
      if (stream.shown) continue;
      stream.shown = true;
      final message = _loadedMessage(channelId, stream.parentId, id);
      if (message == null) continue;
      _applyUpdate(
        channelId,
        message.copyWith(
          content: outputItemsMessageText(stream.output),
          data: {...?message.data, 'output': stream.output},
        ),
      );
    }
  }

  /// The message [id] as its list holds it: the channel's, or the thread
  /// [parentId]'s when that thread is loaded. With no [parentId] known, as
  /// for a reply begun before the channel was opened, the channel's loaded
  /// threads are looked through too, and the reply's thread remembered.
  ChannelMessage? _loadedMessage(
    String channelId,
    String? parentId,
    String id,
  ) {
    ChannelMessage? among(List<ChannelMessage>? messages) =>
        messages?.where((message) => message.id == id).firstOrNull;
    ChannelMessage? inThread(String rootId) {
      final thread = threadMessagesProvider(channelId, rootId);
      return ref.read(thread.exists) ? among(ref.read(thread).value) : null;
    }

    if (parentId != null) return inThread(parentId);
    final found = among(ref.read(channelMessagesProvider(channelId)).value);
    if (found != null) return found;
    final roots = ref.read(loadedThreadRootsProvider)[channelId];
    for (final rootId in roots ?? const <String>{}) {
      final reply = inThread(rootId);
      if (reply == null) continue;
      _replyThreads[id] = rootId;
      return reply;
    }
    return null;
  }

  Future<void> _prependHydratedMessage(
    String channelId,
    Map<String, dynamic> data,
    int generation,
  ) async {
    try {
      final channel = channelMessagesProvider(channelId);
      if (data case {'id': final String id, 'data': true}
          when ref.read(channel.exists)) {
        ref.read(channel.notifier).messageComing(id);
      }
      final message = await _parseHydratedMessage(channelId, data, generation);
      if (message == null || !_ownsSubscription(channelId, generation)) {
        return;
      }
      final sends = ref.read(channelSendsProvider.notifier);
      final tempId = data['temp_id'] as String?;
      sends.named(tempId, message.id);
      _applyToOwner(
        channelId,
        message.parentId,
        (messages) => messages.prependMessage(message),
        (thread) => thread.prependMessage(message),
      );
      sends.heard(tempId, message);
      if ((message.parentId ?? '').isNotEmpty && ref.read(channel.exists)) {
        ref.read(channel.notifier).noteReply(message);
      }
    } catch (e, st) {
      _logHydratedMessageError('prepend', channelId, data, e, st);
    }
  }

  Future<void> _updateHydratedMessage(
    String channelId,
    Map<String, dynamic> data,
    int generation,
  ) async {
    try {
      final message = await _parseHydratedMessage(channelId, data, generation);
      if (message == null || !_ownsSubscription(channelId, generation)) {
        return;
      }
      _applyUpdate(channelId, message);
    } catch (e, st) {
      _logHydratedMessageError('update', channelId, data, e, st);
    }
  }

  Future<ChannelMessage?> _parseHydratedMessage(
    String channelId,
    Map<String, dynamic> data,
    int generation,
  ) async {
    var messageJson = data;
    if (data['data'] == true) {
      final messageId = data['id'];
      if (messageId is String && messageId.isNotEmpty) {
        try {
          final api = ref.read(apiServiceProvider);
          final hydratedData = await api?.getMessageData(channelId, messageId);
          if (!_ownsSubscription(channelId, generation) ||
              !identical(ref.read(apiServiceProvider), api)) {
            return null;
          }
          if (hydratedData != null) {
            messageJson = {...data, 'data': hydratedData};
          }
        } catch (e, st) {
          developer.log(
            'Failed to hydrate socket message data $messageId',
            name: 'channel_socket',
            error: e,
            stackTrace: st,
          );
        }
      }
    }

    return ChannelMessage.fromJson(messageJson);
  }

  void _logHydratedMessageError(
    String action,
    String channelId,
    Map<String, dynamic> data,
    Object error,
    StackTrace stackTrace,
  ) {
    developer.log(
      'Failed to $action socket channel message '
      '${data['id']} in channel $channelId',
      name: 'channel_socket',
      error: error,
      stackTrace: stackTrace,
    );
  }

  /// Fetches a single message from the API and updates
  /// the local message list.
  Future<void> _refreshMessage(
    String channelId,
    String messageId,
    int generation,
  ) async {
    try {
      final api = ref.read(apiServiceProvider);
      if (api == null) return;

      final json = await api.getChannelMessage(channelId, messageId);
      if (json == null ||
          !_ownsSubscription(channelId, generation) ||
          !identical(ref.read(apiServiceProvider), api)) {
        return;
      }

      _applyUpdate(channelId, ChannelMessage.fromJson(json));
    } catch (e, st) {
      developer.log(
        'Failed to refresh message $messageId',
        name: 'channel_socket',
        error: e,
        stackTrace: st,
      );
    }
  }

  void _applyUpdate(String channelId, ChannelMessage message) => _applyToOwner(
    channelId,
    message.parentId,
    (messages) => messages.updateMessage(message),
    (thread) => thread.updateMessage(message),
  );

  /// Applies a change to the list that holds the message: the channel
  /// timeline, or for a thread reply ([parentId] set) that thread, when it is
  /// loaded. A reply never belongs in the timeline.
  void _applyToOwner(
    String channelId,
    String? parentId,
    void Function(ChannelMessages messages) applyToChannel,
    void Function(ThreadMessages thread) applyToThread,
  ) {
    if (parentId == null || parentId.isEmpty) {
      applyToChannel(ref.read(channelMessagesProvider(channelId).notifier));
      return;
    }
    final thread = threadMessagesProvider(channelId, parentId);
    if (ref.read(thread.exists)) applyToThread(ref.read(thread.notifier));
  }

  /// Handles a typing indicator event.
  ///
  /// Adds the user to [ChannelTypingUsers] and sets a
  /// 5-second auto-clear timer. Ignores events from the
  /// current user, and those of a thread (with a `message_id`).
  void _handleTyping(
    Map<String, dynamic> event,
    String channelId,
    int generation,
  ) {
    if (event['message_id'] != null) return;
    final userData = event['user'];
    if (userData is! Map<String, dynamic>) return;

    final userId = userData['id'] as String?;
    final userName = userData['name'] as String? ?? '';
    if (userId == null) return;

    // Don't show typing for self.
    final currentUserId = ref.read(currentUserProvider2)?.id;
    if (userId == currentUserId) return;

    final isTyping = switch (event['data']) {
      {'data': {'typing': final typing}} => typing == true,
      // As Conduit sent it before.
      {'typing': final typing} => typing == true,
      _ => false,
    };

    final typingNotifier = ref.read(channelTypingUsersProvider.notifier);

    if (isTyping) {
      typingNotifier.setTyping(userId, userName);
      _typingTimers[userId]?.cancel();
      _typingTimers[userId] = Timer(const Duration(seconds: 5), () {
        _typingTimers.remove(userId);
        if (!_ownsSubscription(channelId, generation)) return;
        typingNotifier.clearTyping(userId);
      });
    } else {
      _stopsTyping(userId);
    }
  }

  void _stopsTyping(String userId) {
    final timer = _typingTimers.remove(userId);
    if (timer == null) return;
    timer.cancel();
    ref.read(channelTypingUsersProvider.notifier).clearTyping(userId);
  }
}

/// A model's reply as its stream events have built it so far.
final class _ReplyStream {
  _ReplyStream(this.parentId, this.output);

  /// The thread the reply is in, or null for one in the channel itself.
  final String? parentId;
  List<Map<String, dynamic>> output;

  /// Whether the list shows [output] as it is now.
  bool shown = true;
}
