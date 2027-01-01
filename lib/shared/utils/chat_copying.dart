import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/providers/chat_copies.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../widgets/platform_ui/platform_ui.dart';

/// A copy that is there by then is made without a word.
const chatCopyQuiet = Duration(milliseconds: 400);

/// What a notice takes to come in and to go out.
const _inAndOut = Duration(milliseconds: 500);

/// Marks that the server makes a copy of chat or session [id], until what this
/// returns is called, and says so where that takes longer than [chatCopyQuiet].
/// Null while one is on its way already.
VoidCallback? startChatCopy(BuildContext context, String id) {
  final copies = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(chatCopiesProvider);
  if (!copies.add(id)) return null;
  final page = Navigator.of(context, rootNavigator: true).context;
  final message = AppLocalizations.of(context)!.chatCopying;
  ShownNotice? notice;
  late DateTime shown;
  final quiet = Timer(chatCopyQuiet, () {
    if (!page.mounted) return;
    shown = clock.now();
    notice = AdaptiveSnackBar.show(
      page,
      message: message,
      // Taken away before, by the answer.
      duration: const Duration(minutes: 5),
      whileMeant: () => copies.contains(id),
    );
  });
  var over = false;
  return () {
    if (over) return;
    over = true;
    copies.remove(id);
    quiet.cancel();
    if (notice case final notice?) {
      final left = _inAndOut - clock.now().difference(shown);
      left > Duration.zero ? Timer(left, notice.call) : notice();
    }
  };
}
