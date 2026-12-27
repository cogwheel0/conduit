import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/server_names.dart' show libreChatServerName;
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../services/native_sheet_bridge.dart';
import 'native_sheet_utils.dart' show buildNativeLoadingDetail;

/// Prefix of the page of one LibreChat server accounts here are on; its
/// URI-encoded address follows.
const nativeLibreChatServerPagePrefix = 'librechat-server:';

String nativeLibreChatServerPageId(String baseUrl) =>
    '$nativeLibreChatServerPagePrefix${Uri.encodeComponent(baseUrl)}';

/// The rows of [accounts] in Accounts, under their servers' own: each opens the
/// server's page, how it is reached. [accountRow] is given what tells the
/// account's server from the others.
List<NativeSheetItemConfig> libreChatServerRows(
  List<LibreChatAccount> accounts, {
  required NativeSheetItemConfig Function(
    LibreChatAccount account,
    String serverName,
  )
  accountRow,
}) {
  final byServer = <String, List<LibreChatAccount>>{};
  for (final account in accounts) {
    byServer.putIfAbsent(account.server.baseUrl, () => []).add(account);
  }
  return [
    for (final MapEntry(key: baseUrl, value: onServer) in byServer.entries) ...[
      NativeSheetItemConfig(
        id: nativeLibreChatServerPageId(baseUrl),
        title: libreChatServerName(onServer.first, accounts: accounts),
        sfSymbol: 'server.rack',
      ),
      for (final account in onServer)
        accountRow(account, libreChatServerName(account, accounts: accounts)),
    ],
  ];
}

/// The pages the LibreChat server rows open, filled in as they appear.
List<NativeSheetDetailConfig> readLibreChatServerLoadingPages(
  T Function<T>(ProviderListenable<T> provider) read,
  AppLocalizations l10n,
) {
  final accounts =
      read(libreChatRegistryProvider).value?.accounts ??
      const <LibreChatAccount>[];
  return [
    for (final account in {
      for (final account in accounts) account.server.baseUrl: account,
    }.values)
      buildNativeLoadingDetail(
        l10n: l10n,
        id: nativeLibreChatServerPageId(account.server.baseUrl),
        title: libreChatServerName(account, accounts: accounts),
      ),
  ];
}
