import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart' show GoRouterDelegate;

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef;

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/connection_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../hermes/widgets/hermes_list_load_error.dart';
import '../../hermes/widgets/hermes_session_tile.dart'
    show hermesSessionLoadFailureMessage;
import '../../navigation/providers/conversation_selection_provider.dart';
import '../services/tailscale_held_answer.dart';

/// Opens [chat] with [ChatOpenings.open]. Its page, once shown, is on the chat
/// page, which comes to the front for it before [onShown]. Leaving where it was
/// asked for calls the opening off, and so does another page opened over its
/// own. A chat opened without its page is the caller's to bring to the front.
Future<ChatOpenTry> openChatOnItsPage(
  ProviderContainer container,
  ChatOpening chat, {
  required Future<ChatOpenTry> Function(ChatOpenAttempt attempt) attempt,
  void Function()? onShown,
  bool Function()? wanted,
  PrimaryAccountRef? account,
  bool atOnce = false,
}) {
  final openings = container.read(chatOpeningProvider.notifier);
  GoRouterDelegate? delegate;
  var from = NavigationService.topMatchedLocation;
  void look() {
    final at = NavigationService.topMatchedLocation;
    // An account being switched to shows the loading page for a moment.
    if (at == Routes.splash && openings.entersAccount) return;
    // The app starts on the loading page, and goes on from there by itself.
    final leaves = from != null && from != Routes.splash && at != Routes.chat;
    if (leaves && at != from) openings.leave();
    from = at;
  }

  void watch() =>
      delegate ??= NavigationService.router.routerDelegate..addListener(look);
  if (from != null) watch();
  return openings
      .open(
        chat,
        attempt: attempt,
        atOnce: atOnce,
        wanted: wanted,
        account: account,
        server: () => _serverOf(container, chat.kind),
        cancel: () =>
            container.read(conversationSelectionProvider.notifier).cancel(),
        onShown: () {
          FocusManager.instance.primaryFocus?.unfocus();
          watch();
          NavigationService.router.go(Routes.chat);
          onShown?.call();
          look();
        },
      )
      .whenComplete(() => delegate?.removeListener(look));
}

/// Selects [summary] for the page of [attempt], as the chat lists select one.
Future<ChatOpenTry> selectForItsPage(
  ProviderContainer container,
  Conversation summary,
  ChatOpenAttempt attempt, {
  void Function(Object error)? onFailed,
}) async {
  final result = await container
      .read(conversationSelectionProvider.notifier)
      .select(summary, page: attempt);
  switch (result.disposition) {
    case ConversationSelectionDisposition.committed:
      return ChatOpenTry.opened;
    case ConversationSelectionDisposition.canceled:
      return attempt.overtaken();
    case ConversationSelectionDisposition.failed:
      final error = result.error!;
      onFailed?.call(error);
      attempt.failed(
        error,
        again:
            ConversationSelectionController.whyNot(error) !=
            SharedLinkOpening.unavailable,
      );
      return ChatOpenTry.failed;
  }
}

/// What the chat list calls chat [id], or nothing while it does not know it.
String listedChatTitle(ProviderContainer container, String id) {
  final listed = container.read(conversationsProvider).value ?? const [];
  return listed.where((chat) => chat.id == id).firstOrNull?.title ?? '';
}

/// The page of [conversation], or null for a chat kept on this device alone:
/// that is never waited for.
ChatOpening? chatOpeningOf(Conversation conversation) {
  final kind = switch (chatStorageKindOf(conversation)) {
    ChatStorageKind.openWebUi => ChatOpeningKind.openWebUi,
    ChatStorageKind.libreChat => ChatOpeningKind.libreChat,
    ChatStorageKind.directLocal || null => null,
  };
  return kind == null
      ? null
      : ChatOpening(kind: kind, id: conversation.id, title: conversation.title);
}

ChatOpeningServer? _serverOf(
  ProviderContainer container,
  ChatOpeningKind kind,
) {
  switch (kind) {
    case ChatOpeningKind.hermes:
      final hermes = container.read(hermesConfigProvider);
      return (url: hermes.baseUrl, routing: hermes.tailscaleRouting);
    case ChatOpeningKind.openWebUi:
      final server = container.read(activeServerProvider).value;
      return server == null
          ? null
          : (url: server.url, routing: server.tailscaleRouting);
    case ChatOpeningKind.libreChat:
      final server = container.read(activeLibreChatAccountProvider)?.server;
      return server == null
          ? null
          : (url: server.baseUrl, routing: server.tailscaleRouting);
  }
}

/// The chat page, [child], with the page of the chat being opened over it. The
/// chat below stays as it is, for Back, which it handles for both. It is not
/// drawn, as a page below another is not: its native buttons would cut what is
/// drawn over them.
class ChatOpeningOver extends ConsumerWidget {
  const ChatOpeningOver({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final opening = ref.watch(chatOpeningProvider);
    final covered = opening != null;
    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: covered,
          child: Offstage(
            offstage: covered,
            child: TickerMode(enabled: !covered, child: child),
          ),
        ),
        if (opening != null) _OpeningPage(opening),
      ],
    );
  }
}

class _OpeningPage extends ConsumerWidget {
  const _OpeningPage(this.opening);

  final ChatOpening opening;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final openings = ref.read(chatOpeningProvider.notifier);
    final title = opening.title.trim();
    final failure = opening.failure;
    return ConnectionWebAuthScaffold(
      title: title.isNotEmpty
          ? title
          : opening.kind == ChatOpeningKind.hermes
          ? l10n.hermesSessionUntitled
          : l10n.chatSettings,
      backLabel: l10n.back,
      onBack: openings.leave,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.lg),
          child: Semantics(
            container: true,
            liveRegion: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: Spacing.md,
              children: [
                if (failure == null)
                  ExcludeSemantics(
                    child: AdaptiveProgressIndicator(
                      color: context.conduitTheme.textSecondary,
                    ),
                  ),
                Text(
                  failure == null ? l10n.connecting : _why(l10n, ref, failure),
                  textAlign: TextAlign.center,
                  style: AppTypography.bodyMediumStyle.copyWith(
                    color: context.conduitTheme.textSecondary,
                  ),
                ),
                if (failure != null && opening.again)
                  HermesListRetry(
                    error: opening.kind == ChatOpeningKind.hermes
                        ? failure
                        : null,
                    onPressed: openings.readAgain,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _why(AppLocalizations l10n, WidgetRef ref, Object failure) {
    final held = tailscaleHeldAnswerText(l10n, failure);
    if (opening.kind == ChatOpeningKind.hermes) {
      return hermesListErrorText(
        l10n,
        failure,
        name: ref.watch(hermesActiveConnectionNameProvider),
        other: held ?? hermesSessionLoadFailureMessage(l10n, failure),
      );
    }
    if (held != null) return held;
    final container = ProviderScope.containerOf(ref.context, listen: false);
    final url = _serverOf(container, opening.kind)?.url;
    final server = Uri.tryParse(url ?? '')?.host ?? '';
    // A link says why itself.
    final why = failure is SharedLinkOpening
        ? failure
        : ConversationSelectionController.whyNot(failure);
    return switch (why) {
      SharedLinkOpening.unavailable => l10n.chatLinkUnavailable,
      SharedLinkOpening.signedOut => l10n.answerErrorSignedOut(server),
      SharedLinkOpening.offline => l10n.chatLinkNotOnDevice(server),
      _ => l10n.errorMessage,
    };
  }
}
