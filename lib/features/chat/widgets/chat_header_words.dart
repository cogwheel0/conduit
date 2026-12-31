import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/model_display_name.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/chat_title_text.dart';
import '../../navigation/providers/conversation_selection_provider.dart';

/// What the chat page's header says: [alone] is a title that stands without a
/// model: that it is loading while a chat [isUnknown], opened with nothing here
/// that has its title. [ownModel] stands in the selected model's place.
typedef ChatHeaderWords = ({String? alone, String? ownModel, bool isUnknown});

ChatHeaderWords watchChatHeaderWords(WidgetRef ref, AppLocalizations l10n) {
  final opening = ref.watch(
    conversationSelectionProvider.select(
      (state) => (isLoading: state.isLoading, title: state.pendingTitle),
    ),
  );
  if (opening.isLoading) {
    final title = opening.title;
    return (
      alone: title == null ? l10n.loadingShort : chatTitleText(l10n, title),
      ownModel: null,
      isUnknown: title == null,
    );
  }
  final chat = ref.watch(activeConversationProvider);
  if (chat == null) return (alone: null, ownModel: null, isUnknown: false);
  final model = ref.watch(openChatModelShownProvider);
  // A shared chat is asked nothing.
  final alone = model.pending || isSharedLinkChatId(chat.id);
  return (
    alone: alone ? chatTitleText(l10n, chat.title) : null,
    ownModel: model.own,
    isUnknown: false,
  );
}

/// What the message box calls the open chat's model, the [bot]'s name in its
/// own chat; null while it may not be named.
String? watchOpenChatModelName(WidgetRef ref, {String? bot}) {
  final shown = ref.watch(openChatModelShownProvider);
  if (shown.pending) return null;
  return bot ??
      shown.own ??
      ref.watch(
        selectedModelProvider.select(
          (model) => model == null ? null : displayNameForModel(model),
        ),
      );
}
