import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';

// What the lists call a chat that is opened for an account or a connection
// that may not be in use yet. While another's list loads, the rows shown are
// still the last one's, and two servers can have a chat of the same id: only
// rows that belong to the one asked for count. Empty where they don't say.

/// Chat [id] of [account], or of the account in charge.
String listedChatName(
  T Function<T>(ProviderListenable<T> provider) read,
  String id, {
  PrimaryAccountRef? account,
}) {
  final inCharge = read(primaryAccountProvider);
  final owner = account ?? inCharge;
  final list = read(conversationsProvider);
  final rows = list.value;
  if (rows == null || owner.id == null) return '';
  final (storage, theirs) = switch (owner.kind) {
    PrimaryAccountKind.openWebUi => (
      ChatStorageKind.openWebUi,
      read(conversationsProvider.notifier).openWebUiAccountOf(rows) ==
          owner.id,
    ),
    PrimaryAccountKind.libreChat => (
      ChatStorageKind.libreChat,
      owner == inCharge && !list.isLoading && !list.hasError,
    ),
  };
  if (!theirs) return '';
  return rows
          .where((chat) => chat.id == id && chatStorageKindOf(chat) == storage)
          .firstOrNull
          ?.title ??
      '';
}

/// Session [id] of the Hermes connection [connectionId].
String listedHermesName(Ref ref, String id, {required String connectionId}) {
  final service = ref.read(hermesApiServiceProvider);
  if (service?.config.connectionId != connectionId) return '';
  final rows = hermesStillRead(service, ref.read(hermesSessionsProvider));
  final session = rows?.where((session) => session.id == id).firstOrNull;
  return session == null ? '' : hermesSessionListTitle(session) ?? '';
}
