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
/// slash at its end. Changed, it is sent as typed.
String urlUnlessChanged(String now, String filled, String saved) {
  String bare(String url) => url.trim().replaceFirst(RegExp(r'/+$'), '');
  return bare(now) == bare(filled) ? saved : now;
}

String _key(String header) => header.trim().toLowerCase();

/// What a form did to the headers it was [filled] with, over those [saved]
/// now, as rows again. Headers are told apart by name, in any case. [from] is
/// the saved header a row takes its value from; null once a value was typed.
///
/// - Set (a value typed) or renamed: as the form has it. A rename whose header
///   is gone has no value to take, which is for the caller to refuse.
/// - Kept: as saved now, and gone when it was removed elsewhere.
/// - Removed (one of [filled] that no row stands for): gone.
/// - Added elsewhere: kept too ([keep] makes the row), but not when the
///   connection [moved]: those were meant for the saved server.
List<T> headersOver<T>(
  List<T> rows, {
  required Iterable<String> filled,
  required Iterable<String> saved,
  required String Function(T row) name,
  required String? Function(T row) from,
  required T Function(String name) keep,
  bool moved = false,
}) {
  final before = {for (final name in filled) _key(name): name};
  final now = {for (final name in saved) _key(name): name};
  final here = {for (final row in rows) _key(name(row))};
  Iterable<T> over(T row) {
    final kept = from(row);
    final key = _key(name(row));
    if (kept == null || _key(kept) != key) return [row];
    final stored = now[key];
    if (stored == null) return before.containsKey(key) ? [] : [row];
    // Spelled as saved, unless it was respelled here.
    return [name(row).trim() == before[key] ? keep(stored) : row];
  }

  return [
    for (final row in rows) ...over(row),
    if (!moved)
      for (final MapEntry(:key, :value) in now.entries)
        if (!before.containsKey(key) && !here.contains(key)) keep(value),
  ];
}

/// Header values by name as an edit [given] over those a form was [filled]
/// with: an empty map clears the ones it showed, none it never saw.
Map<String, String>? headerValuesOver(
  Map<String, String>? given,
  Iterable<String> filled,
) => given == null || given.isNotEmpty
    ? given
    : filled.isEmpty
    ? null
    : {for (final name in filled) name: ''};

/// The connection was moved to another server since the window was filled:
/// what was typed, another address included, was meant for the old one. The
/// `reason` tells a form it can only be closed.
const RpcError connectionMovedElsewhere = RpcError(
  code: ConduitErrorCodes.conflict,
  args: <String, String>{'reason': 'moved'},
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
  final moved = HermesConfig.connectionOrigin(edit.baseUrl) != origin;
  final headers = switch (edit.accessHeaders) {
    null => null,
    final rows => headersOver(
      rows,
      filled: filled.accessHeaderNames,
      saved: saved.accessHeaders.keys,
      name: (row) => row.name,
      from: (row) => row.value == null ? row.savedName ?? row.name : null,
      keep: (name) => HermesAccessHeaderEdit(name: name),
      moved: moved,
    ),
  };
  // Moved here: what was set elsewhere was meant for the saved server.
  if (moved) return edit.copyWith(accessHeaders: headers);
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
    accessHeaders: headers,
  );
}
