import 'package:conduit_core/models/account_metadata.dart';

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

/// The native Settings root on screen and the account it was built for.
final class NativeProfileRoot {
  const NativeProfileRoot({
    required this.account,
    required this.pages,
    required this.showProfile,
    required this.api,
    required this.userId,
  });

  final NativeProfileRootAccount? account;
  final NativeProfileSheetPages? pages;

  /// Puts the profile given on its page and in the editors; with none, the one
  /// read from the server again.
  final Future<void> Function([AccountMetadata? saved])? showProfile;
  final Object? api;
  final String? userId;

  /// The same root for an account that is called [name] by now.
  NativeProfileRoot named(String name) => NativeProfileRoot(
    account: NativeProfileRootAccount(
      displayName: name,
      email: account!.email,
    ),
    pages: pages,
    showProfile: showProfile,
    api: api,
    userId: userId,
  );
}
