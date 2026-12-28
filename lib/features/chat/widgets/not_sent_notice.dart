import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// How long a notice that a message was not sent means something: while its
/// page shows the chat it was for, under the account it was for.
bool Function() whileChatShown(BuildContext context) {
  final container = ProviderScope.containerOf(context, listen: false);
  (Object, String?) shown() {
    final chat = container.read(activeConversationProvider);
    return (
      container.read(chatRefusalOwnerProvider),
      chat == null ? null : conversationScopedId(chat),
    );
  }

  final asked = shown();
  return () => context.mounted && shown() == asked;
}
