import 'dart:convert';

import 'app_notification.dart';
import 'notification_scope.dart';

/// A tap on a system notification, decoded back into the target it points at.
///
/// The payload is JSON. Version 2, which this app writes:
/// `{"v": 2, "kind": "chat_completion", "sourceId": "…", "scope": "owui:…",
/// "group": "chat:…"}`, with `kind` a [NotificationKindWireName.wireName] and
/// `group` and `thread` (a channel message's thread) optional. Version 1,
/// written before notifications knew their
/// account, is `{"kind": "chatCompletion", "sourceId": "…"}`; it has no
/// [scope] and points into the active account.
class NotificationTap {
  const NotificationTap({
    required this.kind,
    required this.sourceId,
    this.scope,
    this.group,
    this.thread,
  });

  NotificationTap.fromNotification(AppNotification notification)
    : this(
        kind: notification.kind,
        sourceId: notification.sourceId,
        scope: notification.scope,
        group: notification.group,
        thread: notification.threadId,
      );

  static const int version = 2;

  final NotificationKind kind;
  final String sourceId;

  /// The account or connection it belongs to; null for a version 1 tap, which
  /// means the active account.
  final String? scope;

  final String? group;

  /// The thread a channel message is in ([AppNotification.threadId]).
  final String? thread;

  static NotificationTap? tryDecode(String? payload) {
    if (payload == null || payload.isEmpty) return null;
    try {
      final map = jsonDecode(payload);
      if (map is! Map) return null;
      final kindName = map['kind'];
      final sourceId = map['sourceId'];
      if (kindName is! String || sourceId is! String || sourceId.isEmpty) {
        return null;
      }
      final kind = NotificationKindWireName.parse(kindName);
      if (kind == null) return null;
      final scope = map['scope'];
      final group = map['group'];
      final thread = map['thread'];
      // A version 2 tap names its account; without one it can't be opened
      // in the right place.
      if (map['v'] is int && (map['v'] as int) >= 2) {
        if (scope is! String || NotificationScope.tryParse(scope) == null) {
          return null;
        }
      }
      return NotificationTap(
        kind: kind,
        sourceId: sourceId,
        scope: scope is String ? scope : null,
        group: group is String && group.isNotEmpty ? group : null,
        thread: thread is String && thread.isNotEmpty ? thread : null,
      );
    } catch (_) {
      return null;
    }
  }

  static String encode(AppNotification notification) => jsonEncode({
    'v': version,
    'kind': notification.kind.wireName,
    'sourceId': notification.sourceId,
    'scope': notification.scope,
    'group': ?notification.group,
    'thread': ?notification.threadId,
  });
}
