import 'dart:io' show Platform;

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/chat/views/queued_card.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:flutter/widgets.dart';

/// What a queued answer's card says. [proxySignIn] is the line for one behind a
/// proxy that asks for its sign-in.
({String title, String? message}) queuedCardWords(
  QueuedCardTitle title,
  QueuedCardLine line,
  AppLocalizations l10n, {
  required String proxySignIn,
}) => (
  title: switch (title) {
    QueuedCardTitle.failed => l10n.chatQueuedFailedTitle,
    QueuedCardTitle.offline => l10n.chatQueuedOfflineTitle,
    QueuedCardTitle.pending => l10n.chatQueuedPendingTitle,
  },
  message: switch (line) {
    QueuedCardLine.none => null,
    QueuedCardLine.tailscaleNotInBuild => l10n.tailscaleAlwaysNotInBuild,
    QueuedCardLine.tailscaleNoRoute => l10n.tailscaleAlwaysNoRoute,
    QueuedCardLine.tailscaleNotAllowed => l10n.tailscaleNotAllowed,
    QueuedCardLine.tailscaleNotConnected => l10n.tailscaleAlwaysNotConnected,
    QueuedCardLine.savedServersUnread => l10n.savedServersUnread,
    QueuedCardLine.settingsUnread => l10n.settingsUnread,
    QueuedCardLine.proxySignIn => proxySignIn,
    QueuedCardLine.httpsOnly => l10n.queuedNeedsHttps,
    QueuedCardLine.notAllowed => l10n.authForbidden,
    QueuedCardLine.failed => l10n.chatQueuedFailedMessage,
    QueuedCardLine.offline => l10n.chatQueuedOfflineMessage,
    QueuedCardLine.pending => l10n.chatQueuedPendingMessage,
  },
);

IconData queuedCardIcon(QueuedCardTitle title, {required bool failed}) => failed
    ? (Platform.isIOS
          ? CupertinoIcons.exclamationmark_triangle
          : Icons.error_outline)
    : title == QueuedCardTitle.offline
    ? (Platform.isIOS ? CupertinoIcons.wifi_slash : Icons.wifi_off)
    : (Platform.isIOS ? CupertinoIcons.clock : Icons.schedule);
