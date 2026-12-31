import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/hermes/widgets/hermes_connection_switcher.dart'
    show hermesMarkedConnectionIdProvider;
import '../../l10n/app_localizations.dart';
import '../utils/native_sheet_utils.dart' show NativeProfileRootAccount;
import 'native_sheet_bridge.dart';

/// What the Settings sheet took as it opened besides its first page, in the
/// language of the [AppLocalizations] given.
typedef NativeProfileSheetPages =
    ({
      NativeProfileSheetUser? profile,
      List<NativeSheetDetailConfig> details,
      NativeEditProfileSheetConfig editors,
    })
    Function(AppLocalizations l10n);

/// Calls [again] whenever another Hermes connection is marked, which the first page
/// may name: one picked, or the one in use again once a switch failed.
ProviderSubscription<String?> followHermesMark(
  ProviderContainer container,
  void Function() again,
) => container.listen(hermesMarkedConnectionIdProvider, (_, _) => again());

/// The native Settings root on screen and the account it was built for.
final class NativeProfileRoot {
  NativeProfileRoot({
    required this.account,
    required this.pages,
    required this.showProfile,
    required this.api,
    required this.userId,
  });

  NativeProfileRootAccount? account;
  final NativeProfileSheetPages? pages;

  /// Puts the profile the app holds, with the edits on their way, on its page
  /// and in the editors; with `read`, once it was read from the server again.
  final Future<void> Function({bool read})? showProfile;
  final Object? api;
  final String? userId;
}
