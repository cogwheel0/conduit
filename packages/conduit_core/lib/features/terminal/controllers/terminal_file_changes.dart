import 'dart:async';

import '../models/terminal_models.dart';

/// A change of a folder's files that its server has not answered yet: the entry at
/// [from] goes, and [to] comes.
final class TerminalFileChange {
  TerminalFileChange({
    required this.folder,
    this.from,
    this.to,
    this.taken = false,
  });

  final Object folder;
  final String? from;
  final TerminalFileEntry? to;

  /// Whether another entry has the name of [to]. That is the server's to refuse,
  /// and the files are as they were until they are read again.
  final bool taken;
  final _made = Completer<bool>();

  bool _touches(String path) => path == from || path == to?.path;

  List<TerminalFileEntry> _appliedTo(List<TerminalFileEntry> entries) {
    if (taken) return entries;
    final at = entries.indexWhere((entry) => entry.path == from);
    final shown = [...entries];
    if (at >= 0) shown.removeAt(at);
    final to = this.to;
    if (to == null || shown.any((entry) => entry.path == to.path)) return shown;
    if (from != null && at < 0) return shown;
    // Open Terminal's own order: by name, files and folders alike.
    final next = shown.indexWhere((entry) => entry.name.compareTo(to.name) > 0);
    return shown..insert(next < 0 ? shown.length : next, to);
  }
}

/// The changes on their way, over the files as they were last read.
final class TerminalFileChanges {
  final _onTheirWay = <TerminalFileChange>[];

  /// Those that were made, each with the newest request for a list by then: what an
  /// older one brings may be from before.
  final _made = <({TerminalFileChange change, int at})>[];
  ({Object folder, List<TerminalFileEntry> entries})? _read;

  /// What [folder] shows, now that its server lists [entries], for request [asked].
  List<TerminalFileEntry> read(
    Object folder,
    List<TerminalFileEntry> entries,
    int asked,
  ) {
    _made.removeWhere(
      (made) => made.change.folder == folder && made.at < asked,
    );
    final listed = [
      for (final made in _made)
        if (made.change.folder == folder) made.change,
    ].fold(entries, (listed, change) => change._appliedTo(listed));
    _read = (folder: folder, entries: listed);
    return shown(folder, listed);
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
          // Whatever becomes of one that isn't shown, what is shown was there.
          other._made.future.then((made) => made || other.taken),
    ];
    _onTheirWay.add(change);
    return !(await Future.wait(before)).contains(false);
  }

  /// Whether what is shown at [path] in [folder] came to be, once that is known;
  /// null where it is there.
  Future<bool>? coming(Object folder, String path) => _onTheirWay
      .where(
        (change) =>
            !change.taken && change.folder == folder && change.to?.path == path,
      )
      .lastOrNull
      ?._made
      .future;

  /// [change] was [made], or not; [at]: the newest request for a list by now.
  void end(TerminalFileChange change, {required bool made, required int at}) {
    if (!_onTheirWay.remove(change)) return;
    if (made) {
      _made.add((change: change, at: at));
      final read = _read;
      if (read != null && read.folder == change.folder) {
        _read = (folder: read.folder, entries: change._appliedTo(read.entries));
      }
    }
    change._made.complete(made);
  }

  /// Another terminal is shown: nothing waits for what the last one was asked.
  void forget() {
    final forgotten = [..._onTheirWay];
    _onTheirWay.clear();
    _made.clear();
    for (final change in forgotten) {
      change._made.complete(false);
    }
  }
}
