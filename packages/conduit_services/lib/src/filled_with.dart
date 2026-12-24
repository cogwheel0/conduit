import 'package:collection/collection.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

// An edit of something saved carries what its window was filled with
// (`filledWith`). What the edit holds alike was not changed there, and stays
// as saved now: another window may have changed it since.

/// A field of the edit: [now] where the user changed it from [filled], else
/// as [saved].
T unlessChanged<T>(T now, T filled, T saved) =>
    const DeepCollectionEquality().equals(now, filled) ? saved : now;

/// [unlessChanged] for a base URL, which a window may write without the
/// slash at its end.
String urlUnlessChanged(String now, String filled, String saved) {
  String bare(String url) => url.trim().replaceFirst(RegExp(r'/+$'), '');
  return unlessChanged(bare(now), bare(filled), saved);
}

/// The header [rows] of an edit, without those removed elsewhere, and with
/// those added there ([keep] makes the row of one kept as saved). [keeps] is
/// the saved header a row keeps the value of, null once a value was typed.
List<T> headerRowsUnlessChanged<T>(
  List<T> rows, {
  required Iterable<String> filled,
  required Iterable<String> saved,
  required String Function(T row) name,
  required String? Function(T row) keeps,
  required T Function(String name) keep,
}) {
  Set<String> keys(Iterable<String> names) => {
    for (final name in names) name.trim().toLowerCase(),
  };
  final before = keys(filled);
  final stored = keys(saved);
  final here = keys(rows.map(name));
  bool removed(String name) =>
      before.contains(name.trim().toLowerCase()) &&
      !stored.contains(name.trim().toLowerCase());
  bool added(String name) =>
      !before.contains(name.toLowerCase()) &&
      !here.contains(name.toLowerCase());
  return [
    for (final row in rows)
      if (keeps(row) case final kept? when removed(kept)) ...[] else row,
    for (final name in saved)
      if (added(name)) keep(name),
  ];
}

/// The connection was moved to another server since the window was filled:
/// what was typed, another address included, was meant for the old one.
const RpcError connectionMovedElsewhere = RpcError(
  code: ConduitErrorCodes.conflict,
  debugMessage: 'the connection changed elsewhere; reopen it',
);

/// [edit] with what it holds as its window was filled taken from [saved],
/// whose mode the protocol calls [mode].
HermesConnectionEdit hermesEditOver(
  HermesConnectionEdit edit,
  HermesConfig saved, {
  required String mode,
}) {
  final filled = edit.filledWith;
  if (filled == null) return edit;
  final origin = HermesConfig.connectionOrigin(saved.baseUrl);
  if (HermesConfig.connectionOrigin(filled.baseUrl) != origin) {
    throw connectionMovedElsewhere;
  }
  // Moved here: what was set elsewhere was meant for the saved server.
  if (HermesConfig.connectionOrigin(edit.baseUrl) != origin) return edit;
  final rows = edit.accessHeaders;
  return edit.copyWith(
    name: unlessChanged(edit.name, filled.name, null),
    baseUrl: urlUnlessChanged(edit.baseUrl, filled.baseUrl, saved.baseUrl),
    mode: unlessChanged(edit.mode, filled.mode, mode),
    desktopAuthKind: unlessChanged(
      edit.desktopAuthKind,
      filled.desktopAuthKind,
      saved.desktopAuthKind.name,
    ),
    desktopProfile: unlessChanged(
      edit.desktopProfile,
      filled.desktopProfile,
      saved.desktopProfile,
    ),
    allowSelfSignedCertificates: unlessChanged(
      edit.allowSelfSignedCertificates,
      filled.allowSelfSignedCertificates,
      saved.allowSelfSignedCertificates,
    ),
    tailscaleRouting: unlessChanged(
      edit.tailscaleRouting,
      filled.tailscaleRouting,
      saved.tailscaleRouting.storageValue,
    ),
    accessHeaders: rows == null
        ? null
        : headerRowsUnlessChanged(
            rows,
            filled: filled.accessHeaderNames,
            saved: saved.accessHeaders.keys,
            name: (row) => row.name,
            keeps: (row) =>
                row.value == null ? row.savedName ?? row.name : null,
            keep: (name) => HermesAccessHeaderEdit(name: name),
          ),
  );
}
