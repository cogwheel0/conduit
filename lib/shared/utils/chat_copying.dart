import 'package:conduit_core/features/chat/providers/chat_copies.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../widgets/platform_ui/platform_ui.dart';

/// Says that the server makes a copy of chat or session [id], until what this
/// returns is called. Null, with nothing said, while one is on its way already.
VoidCallback? startChatCopy(BuildContext context, String id) {
  final copies = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(chatCopiesProvider);
  if (!copies.add(id)) return null;
  final notice = AdaptiveSnackBar.show(
    Navigator.of(context, rootNavigator: true).context,
    message: AppLocalizations.of(context)!.chatCopying,
    // Taken away before, by the answer.
    duration: const Duration(minutes: 5),
    whileMeant: () => copies.contains(id),
  );
  return () {
    if (copies.remove(id)) notice();
  };
}
