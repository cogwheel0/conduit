import 'dart:async';

import '../models/terminal_models.dart';

/// A change of a folder's files that its server has not answered yet: the entry at
/// [from] goes, and [to] comes, in its place or where a new one belongs.
final class TerminalFileChange {
  TerminalFileChange({required this.folder, this.from, this.to});

  final Object folder;
  final String? from;
  final TerminalFileEntry? to;
  final _made = Completer<bool>();

  bool _touches(String path) => path == from || path == to?.path;

  List<TerminalFileEntry> _appliedTo(List<TerminalFileEntry> entries) {
    final at = entries.indexWhere((entry) => entry.path == from);
    final shown = [...entries];
    if (at >= 0) shown.removeAt(at);
    final to = this.to;
    if (to == null || shown.any((entry) => entry.path == to.path)) return shown;
    if (from != null) return at < 0 ? shown : (shown..insert(at, to));
    final name = to.name.toLowerCase();
    final next = shown.indexWhere(
      (entry) =>
          !entry.isDirectory || entry.name.toLowerCase().compareTo(name) > 0,
    );
    return shown..insert(next < 0 ? shown.length : next, to);
  }
}

/// The changes on their way, over the files as they were last read.
final class TerminalFileChanges {
  final _onTheirWay = <TerminalFileChange>[];
  ({Object folder, List<TerminalFileEntry> entries})? _read;

  /// What [folder] shows, now that its server lists [entries].
  List<TerminalFileEntry> read(Object folder, List<TerminalFileEntry> entries) {
    _read = (folder: folder, entries: entries);
    return shown(folder, entries);
  }

  /// What [folder] shows; [entries] where nothing was read of it here.
  List<TerminalFileEntry> shown(
    Object folder,
    List<TerminalFileEntry> entries,
  ) {
    final read = _read;
    if (read == null || read.folder != folder) {
      _read = (folder: folder, entries: entries);
    }
    return [
      for (final change in _onTheirWay)
        if (change.folder == folder) change,
    ].fold(_read!.entries, (shown, change) => change._appliedTo(shown));
  }

  /// [change] is on its way. Answers once those before it that are of the same
  /// path have ended: false where one of them failed, as it is of something else
  /// then than what was shown.
  Future<bool> begin(TerminalFileChange change) async {
    final before = [
      for (final other in _onTheirWay)
        if (other.folder == change.folder &&
            [?change.from, ?change.to?.path].any(other._touches))
          other._made.future,
    ];
    _onTheirWay.add(change);
    return !(await Future.wait(before)).contains(false);
  }

  /// Whether what is shown at [path] in [folder] came to be, once that is known;
  /// null where it is there.
  Future<bool>? coming(Object folder, String path) => _onTheirWay
      .where((change) => change.folder == folder && change.to?.path == path)
      .lastOrNull
      ?._made
      .future;

  void end(TerminalFileChange change, {required bool made}) {
    _onTheirWay.remove(change);
    final read = _read;
    if (made && read != null && read.folder == change.folder) {
      _read = (folder: read.folder, entries: change._appliedTo(read.entries));
    }
    change._made.complete(made);
  }
}
