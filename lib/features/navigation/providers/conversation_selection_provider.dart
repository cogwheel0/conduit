import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:riverpod/riverpod.dart';

import 'chat_back_provider.dart';

export 'package:conduit_core/features/navigation/providers/conversation_selection.dart';

final conversationSelectionProvider =
    NotifierProvider<ConversationSelection, ConversationSelectionState>(
      ConversationSelection.new,
    );

class ConversationSelection extends ConversationSelectionController {
  @override
  void beforePublish(Conversation selected) {
    ref
        .read(chatBackOpensListProvider.notifier)
        .switchTo(selected, chatOnScreen: chatPageOnScreen());
  }
}
