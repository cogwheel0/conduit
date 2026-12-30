import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show clearReasoningEffortForRetry, reasoningEffortOptedIn;
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/chat/views/queued_card.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../auth/services/proxy_sign_in_again.dart';
import 'queued_card_words.dart';
import 'use_https_button.dart';

/// An answer that waits to be asked for, or could not be: why, and what can be
/// done about it.
class QueuedAnswerCard extends ConsumerStatefulWidget {
  const QueuedAnswerCard({
    required this.info,
    required this.model,
    required this.onFailed,
    super.key,
  });

  final QueuedCompletionInfo info;

  /// The model that answers when it is asked again.
  final Model? Function() model;

  /// Tells that an action failed. The card can be gone by then.
  final void Function(Object error, StackTrace stackTrace) onFailed;

  @override
  ConsumerState<QueuedAnswerCard> createState() => _QueuedAnswerCardState();
}

class _QueuedAnswerCardState extends ConsumerState<QueuedAnswerCard> {
  @override
  Widget build(BuildContext context) {
    final info = widget.info;
    final l10n = AppLocalizations.of(context)!;
    final conduitTheme = context.conduitTheme;
    final errorColor = Theme.of(context).colorScheme.error;
    final accentColor = info.showsFailed
        ? errorColor
        : conduitTheme.accentTextOnTint;
    final tint = info.showsFailed ? errorColor : conduitTheme.buttonPrimary;
    final card = queuedCard(
      failed: info.showsFailed,
      parentGone: info.parentGone,
      offline: info.isOffline,
      settingsUnread: info.settingsUnread,
      httpsOnly: info.httpsOnly,
      notAllowed: info.notAllowed,
      proxyAsks: ref.watch(proxySignInNeededProvider) != null,
      alwaysRefused: info.showsFailed
          ? null
          : ref.watch(queuedAlwaysRefusalProvider),
    );
    final (:title, :message) = queuedCardWords(
      card.title,
      card.line,
      l10n,
      proxySignIn: proxySignInMessage(ref, l10n),
    );
    final icon = queuedCardIcon(card.title, failed: info.showsFailed);

    return Container(
      constraints: const BoxConstraints(maxWidth: 560),
      padding: const EdgeInsets.all(Spacing.md),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: 0.08),
        border: Border.all(color: tint.withValues(alpha: 0.22)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 20, color: accentColor),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: conduitTheme.textPrimary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (message != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        message,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: conduitTheme.textSecondary),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.sm),
          Wrap(
            spacing: Spacing.xs,
            runSpacing: Spacing.xs,
            children: [
              ?switch (card.button) {
                QueuedCardButton.none => null,
                QueuedCardButton.useHttps => const UseHttpsButton(),
                QueuedCardButton.signInToProxy =>
                  const ProxySignInAgainButton(),
                QueuedCardButton.retry => ConduitButton(
                  onPressed: () => _retryQueuedCompletion(info),
                  text: l10n.retry,
                  icon: Platform.isIOS ? CupertinoIcons.refresh : Icons.refresh,
                  isCompact: true,
                ),
              },
              if (_isQueuedReasoningEffortRejection(info))
                ConduitButton(
                  onPressed: () => _retryQueuedWithoutReasoningEffort(info),
                  text: l10n.retryWithoutReasoningEffort,
                  icon: Platform.isIOS
                      ? CupertinoIcons.slash_circle
                      : Icons.highlight_off,
                  isCompact: true,
                  isSecondary: true,
                ),
              ConduitButton(
                onPressed: () => _cancelQueuedCompletion(info),
                text: l10n.cancel,
                icon: Platform.isIOS ? CupertinoIcons.xmark : Icons.close,
                isCompact: true,
                isSecondary: true,
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _retryQueuedCompletion(QueuedCompletionInfo info) {
    final onFailed = widget.onFailed;
    unawaited(() async {
      try {
        await ref.read(queuedCompletionActionsProvider).retry(info);
      } catch (error, stackTrace) {
        onFailed(error, stackTrace);
      }
    }());
  }

  /// Recovery for a completion the provider rejected for its frozen
  /// `reasoning_effort`: clear the opt-ins for later turns and re-arm the op
  /// with the parameter stripped from its stored settings snapshot. The
  /// clearing is best effort here — the replay itself is fixed by the strip,
  /// so a failed clear must not block the retry. It is still said out loud:
  /// an unconfirmed clear can leave an opt-in effective for later sends, and
  /// which half failed (model pick, chat override) the boolean cannot say.
  void _retryQueuedWithoutReasoningEffort(QueuedCompletionInfo info) {
    final onFailed = widget.onFailed;
    unawaited(() async {
      try {
        final cleared = await clearReasoningEffortForRetry(ref, widget.model());
        if (!mounted) return;
        if (!cleared) {
          AdaptiveSnackBar.show(
            context,
            message: AppLocalizations.of(context)!
                .reasoningEffortClearIncomplete,
            type: AdaptiveSnackBarType.warning,
          );
        }
        await ref
            .read(queuedCompletionActionsProvider)
            .retryWithoutReasoningEffort(info);
      } catch (error, stackTrace) {
        onFailed(error, stackTrace);
      }
    }());
  }

  void _cancelQueuedCompletion(QueuedCompletionInfo info) {
    final onFailed = widget.onFailed;
    unawaited(() async {
      try {
        await ref.read(queuedCompletionActionsProvider).cancel(info);
      } catch (error, stackTrace) {
        onFailed(error, stackTrace);
      }
    }());
  }

  /// Retry Without Reasoning Effort on a parked queued completion, as the
  /// core decides it for every UI ([queuedCompletionRejectsReasoningEffort]):
  /// the replay sends the snapshot frozen at enqueue time, so the rejected
  /// value can still be on the wire after the picker and the chat override
  /// went back to automatic (issue #779).
  bool _isQueuedReasoningEffortRejection(QueuedCompletionInfo info) {
    final retryModel = widget.model();
    return queuedCompletionRejectsReasoningEffort(
      info,
      retryModel,
      liveOptIn: reasoningEffortOptedIn(
        ref,
        chatParams: ref.read(activeConversationProvider)?.chatParams,
        model: retryModel,
      ),
    );
  }
}
