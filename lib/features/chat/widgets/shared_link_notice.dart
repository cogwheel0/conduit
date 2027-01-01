import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart'
    show ChatBranchException;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../navigation/providers/conversation_selection_provider.dart';
import 'chat_branch_actions.dart' show sharedChatCopyFailureMessage;

/// Who shared [chat], opened from its link, and that it takes no messages.
String sharedLinkNoticeText(
  AppLocalizations l10n,
  Conversation chat,
  String? currentUserId,
) {
  if (chat.userId != null && chat.userId == currentUserId) {
    return l10n.sharedChatIsYours;
  }
  final owner = sharedLinkOwnerName(chat);
  return owner == null ? l10n.readOnlySharedChat : l10n.sharedChatFrom(owner);
}

/// Clone Chat on the shared chat on screen: a copy among the account's own
/// chats, which opens. Only for an account that may import chats, as on Open
/// WebUI's page.
class CloneSharedChatButton extends ConsumerStatefulWidget {
  const CloneSharedChatButton({super.key, required this.chatId});

  final String chatId;

  @override
  ConsumerState<CloneSharedChatButton> createState() =>
      _CloneSharedChatButtonState();
}

class _CloneSharedChatButtonState extends ConsumerState<CloneSharedChatButton> {
  bool _cloning = false;

  Future<void> _clone() async {
    if (_cloning) return;
    setState(() => _cloning = true);
    final container = ProviderScope.containerOf(context, listen: false);
    final l10n = AppLocalizations.of(context)!;
    final report = Navigator.of(context, rootNavigator: true).context;
    final session = container.read(openWebUiAuthSessionEpochProvider);
    final startedFor = container.read(chatRefusalOwnerProvider);
    final selection = container.read(conversationSelectionProvider).generation;
    String? refusal;
    try {
      final copy = await cloneSharedChatOnServer(
        container,
        widget.chatId.substring(kSharedLinkChatIdPrefix.length),
      );
      // The copy is listed whatever happens; it opens unless the person has
      // gone on to another chat or account.
      if (!chatCopyMayOpen(
        sameAccount: identical(
          container.read(openWebUiAuthSessionEpochProvider),
          session,
        ),
        startedSelection: selection,
        currentSelection: container
            .read(conversationSelectionProvider)
            .generation,
        forkSource: widget.chatId,
        active: container.read(activeConversationProvider)?.id,
      )) {
        return;
      }
      final at = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      final opened = await container
          .read(conversationSelectionProvider.notifier)
          .select(
            withChatStorageProvenance(
              Conversation(id: copy, title: '', createdAt: at, updatedAt: at),
              ChatStorageKind.openWebUi,
            ),
          );
      if (opened.disposition == ConversationSelectionDisposition.failed) {
        refusal = l10n.errorMessage;
      }
    } on ChatBranchException catch (error) {
      refusal = sharedChatCopyFailureMessage(l10n, error);
    } catch (_) {
      refusal = l10n.errorMessage;
    } finally {
      if (mounted) setState(() => _cloning = false);
    }
    if (refusal == null ||
        !report.mounted ||
        container.read(chatRefusalOwnerProvider) != startedFor) {
      return;
    }
    AdaptiveSnackBar.show(
      report,
      message: refusal,
      type: AdaptiveSnackBarType.error,
    );
  }

  @override
  Widget build(BuildContext context) {
    final allowed = ref.watch(openWebUiChatImportOfferedProvider);
    if (!allowed) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.sm),
      child: ConduitButton(
        key: const ValueKey<String>('shared-chat-clone'),
        text: AppLocalizations.of(context)!.cloneChat,
        isCompact: true,
        isLoading: _cloning,
        onPressed: _cloning ? null : () => unawaited(_clone()),
      ),
    );
  }
}

/// [sharedLinkNoticeText] for the chat on screen, for the read-only notice.
String openSharedLinkNoticeText(WidgetRef ref, AppLocalizations l10n) =>
    sharedLinkNoticeText(
      l10n,
      ref.read(activeConversationProvider)!,
      ref.read(currentUserProvider2)?.id,
    );
