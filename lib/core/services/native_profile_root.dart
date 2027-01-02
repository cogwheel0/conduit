import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/hermes/widgets/hermes_connection_switcher.dart'
    show hermesConnectionPressedProvider;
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

/// The Hermes connection to show as in use: the one picked last until the switch to
/// it has ended; null while Hermes is off.
final hermesShownInUseIdProvider = Provider<String?>(
  (ref) =>
      ref.watch(hermesConnectionPressedProvider) ??
      (ref.watch(hermesEnabledProvider)
          ? ref.watch(hermesActiveConnectionIdProvider)
          : null),
);

/// What the first page says of Hermes: the name of the connection in use, or how many
/// others there are.
final _hermesOnFirstPageProvider =
    Provider<({String? id, String? name, int saved})>((ref) {
      final id = ref.watch(hermesShownInUseIdProvider);
      final saved = ref.watch(hermesConnectionsProvider);
      final name = saved.where((c) => c.id == id).firstOrNull?.name;
      return (id: id, name: name, saved: saved.length);
    });

/// Calls [again] whenever what the first page says of Hermes changed.
ProviderSubscription<Object> followHermes(
  ProviderContainer container,
  void Function() again,
) => container.listen(_hermesOnFirstPageProvider, (_, _) => again());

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
  final Future<void> Function({bool read, bool quiet})? showProfile;
  final Object? api;
  final String? userId;
}
