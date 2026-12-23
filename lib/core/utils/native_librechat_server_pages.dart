import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../services/native_sheet_bridge.dart';
import 'native_sheet_utils.dart' show buildNativeLoadingDetail;

/// Prefix of the page of one LibreChat server accounts here are on; its
/// URI-encoded address follows.
const nativeLibreChatServerPagePrefix = 'librechat-server:';

String nativeLibreChatServerPageId(String baseUrl) =>
    '$nativeLibreChatServerPagePrefix${Uri.encodeComponent(baseUrl)}';

/// The pages the LibreChat server rows open, filled in as they appear.
List<NativeSheetDetailConfig> readLibreChatServerLoadingPages(
  T Function<T>(ProviderListenable<T> provider) read,
  AppLocalizations l10n,
) => [
  for (final account in {
    for (final account
        in read(libreChatRegistryProvider).value?.accounts ??
            const <LibreChatAccount>[])
      account.server.baseUrl: account,
  }.values)
    buildNativeLoadingDetail(
      l10n: l10n,
      id: nativeLibreChatServerPageId(account.server.baseUrl),
      title: account.serverTitle ?? account.host,
    ),
];
