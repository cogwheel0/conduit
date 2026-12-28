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
    required this.retryProfile,
    required this.api,
    required this.userId,
  });

  final NativeProfileRootAccount? account;
  final NativeProfileSheetPages? pages;

  /// Reads the account's profile again, for its page and the editors.
  final Future<void> Function()? retryProfile;
  final Object? api;
  final String? userId;
}
