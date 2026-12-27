import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/chat/views/queued_card.dart';

/// What a queued answer's card says under its title.
String? queuedCardWords(QueuedCardLine line, AppLocalizations l10n) =>
    switch (line) {
      QueuedCardLine.none => null,
      QueuedCardLine.tailscaleNotInBuild => l10n.tailscaleAlwaysNotInBuild,
      QueuedCardLine.tailscaleNoRoute => l10n.tailscaleAlwaysNoRoute,
      QueuedCardLine.tailscaleNotConnected => l10n.tailscaleAlwaysNotConnected,
      QueuedCardLine.savedServersUnread => l10n.savedServersUnread,
      QueuedCardLine.settingsUnread => l10n.settingsUnread,
      QueuedCardLine.httpsOnly => l10n.queuedNeedsHttps,
      QueuedCardLine.notAllowed => l10n.authForbidden,
      QueuedCardLine.failed => l10n.chatQueuedFailedMessage,
      QueuedCardLine.offline => l10n.chatQueuedOfflineMessage,
      QueuedCardLine.pending => l10n.chatQueuedPendingMessage,
    };
