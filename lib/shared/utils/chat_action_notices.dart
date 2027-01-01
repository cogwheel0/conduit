import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/providers/chat_actions_under_way.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show hermesConnectionIdentity;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show personInChargeProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../../l10n/app_localizations.dart';
import '../widgets/platform_ui/platform_ui.dart';

/// What is done by then is done without a word.
const chatActionQuiet = Duration(milliseconds: 400);

/// What a notice takes to come in and to go out.
const _inAndOut = Duration(milliseconds: 500);

/// Marks that the server makes a copy of chat [id], until what this returns is
/// called, and says so where that takes longer than [chatActionQuiet]. Null while one
/// is on its way already. It is the account's in charge: once another one is, nothing
/// of it is left, and that one can copy a chat of the same id.
VoidCallback? startChatCopy(BuildContext context, String id) => _start(
  context,
  (ChatAction.copy, id),
  personInChargeProvider,
  AppLocalizations.of(context)!.chatCopying,
);

/// [startChatCopy] of Hermes session [id], which is the connection's in use.
VoidCallback? startHermesSessionCopy(BuildContext context, String id) => _start(
  context,
  (ChatAction.copy, id),
  _hermesConnectionInUse,
  AppLocalizations.of(context)!.chatCopying,
);

/// [startChatCopy] for the last turn of Hermes session [id] being undone.
VoidCallback? startHermesUndo(BuildContext context, String id) => _start(
  context,
  (ChatAction.undo, id),
  _hermesConnectionInUse,
  AppLocalizations.of(context)!.hermesUndoingLastTurn,
);

/// [startChatCopy] for a title that the server's model writes for chat [id].
VoidCallback? startChatTitle(BuildContext context, String id) => _start(
  context,
  (ChatAction.title, id),
  personInChargeProvider,
  AppLocalizations.of(context)!.generatingTitle,
);

/// [startChatCopy] for temporary chat [id] being saved: all of it goes to the server.
VoidCallback? startChatSave(BuildContext context, String id) => _start(
  context,
  (ChatAction.save, id),
  personInChargeProvider,
  AppLocalizations.of(context)!.saving,
);

final _hermesConnectionInUse = hermesConfigProvider.select<Object>(
  hermesConnectionIdentity,
);

VoidCallback? _start(
  BuildContext context,
  (ChatAction, String) what,
  ProviderListenable<Object> ownerInUse,
  String message,
) {
  final container = ProviderScope.containerOf(context, listen: false);
  final underWay = container.read(chatActionsUnderWayProvider);
  final (action, id) = what;
  final asked = (container.read(ownerInUse), action, id);
  if (!underWay.add(asked)) return null;
  final page = Navigator.of(context, rootNavigator: true).context;
  ShownNotice? notice;
  late DateTime shown;
  final quiet = Timer(chatActionQuiet, () {
    if (!page.mounted) return;
    shown = clock.now();
    notice = AdaptiveSnackBar.show(
      page,
      message: message,
      // Taken away before, by the answer.
      duration: const Duration(minutes: 5),
      whileMeant: () => underWay.contains(asked),
      untilDone: true,
    );
  });
  late final ProviderSubscription<Object> owner;
  var over = false;
  void end({required bool atOnce}) {
    if (over) return;
    over = true;
    owner.close();
    underWay.remove(asked);
    quiet.cancel();
    if (notice case final notice?) {
      final left = _inAndOut - clock.now().difference(shown);
      !atOnce && left > Duration.zero ? Timer(left, notice.call) : notice();
    }
  }

  owner = container.listen(ownerInUse, (_, now) {
    if (now != asked.$1) end(atOnce: true);
  });
  return () => end(atOnce: false);
}
