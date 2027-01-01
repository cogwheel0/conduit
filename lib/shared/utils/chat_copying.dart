import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/providers/chat_copies.dart';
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

/// A copy that is there by then is made without a word.
const chatCopyQuiet = Duration(milliseconds: 400);

/// What a notice takes to come in and to go out.
const _inAndOut = Duration(milliseconds: 500);

/// Marks that the server makes a copy of chat [id], until what this returns is
/// called, and says so where that takes longer than [chatCopyQuiet]. Null while one
/// is on its way already. It is the account's in charge: once another one is, nothing
/// of it is left, and that one can copy a chat of the same id.
VoidCallback? startChatCopy(BuildContext context, String id) =>
    _startCopy(context, id, personInChargeProvider);

/// [startChatCopy] of Hermes session [id], which is the connection's in use.
VoidCallback? startHermesSessionCopy(BuildContext context, String id) =>
    _startCopy(
      context,
      id,
      hermesConfigProvider.select<Object>(hermesConnectionIdentity),
    );

VoidCallback? _startCopy(
  BuildContext context,
  String id,
  ProviderListenable<Object> ownerInUse,
) {
  final container = ProviderScope.containerOf(context, listen: false);
  final copies = container.read(chatCopiesProvider);
  final copy = (container.read(ownerInUse), id);
  if (!copies.add(copy)) return null;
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
      whileMeant: () => copies.contains(copy),
    );
  });
  late final ProviderSubscription<Object> owner;
  var over = false;
  void end({required bool atOnce}) {
    if (over) return;
    over = true;
    owner.close();
    copies.remove(copy);
    quiet.cancel();
    if (notice case final notice?) {
      final left = _inAndOut - clock.now().difference(shown);
      !atOnce && left > Duration.zero
          ? Timer(left, notice.call)
          : notice();
    }
  }

  owner = container.listen(ownerInUse, (_, now) {
    if (now != copy.$1) end(atOnce: true);
  });
  return () => end(atOnce: false);
}
