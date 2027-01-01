import '../../../utils/changes_on_their_way.dart';
import '../models/terminal_models.dart';

/// A change of a folder's files that its server has not answered yet: the entry at
/// [from] goes, and [to] comes.
final class TerminalFileChange extends ChangeOnItsWay<List<TerminalFileEntry>> {
  TerminalFileChange({
    required this.folder,
    this.from,
    this.to,
    this.taken = false,
  });

  final Object folder;
  final String? from;
  final TerminalFileEntry? to;

  @override
  final bool taken;

  bool _touches(String path) => path == from || path == to?.path;

  @override
  bool concerns(Object place) => place == folder;

  @override
  bool waitsFor(TerminalFileChange earlier) =>
      earlier.folder == folder && [?from, ?to?.path].any(earlier._touches);

  @override
  List<TerminalFileEntry> appliedTo(List<TerminalFileEntry> shown) {
    if (taken) return shown;
    final at = shown.indexWhere((entry) => entry.path == from);
    final entries = [...shown];
    if (at >= 0) entries.removeAt(at);
    final to = this.to;
    if (to == null || entries.any((entry) => entry.path == to.path)) {
      return entries;
    }
    if (from != null && at < 0) return entries;
    // Open Terminal's own order: by name, files and folders alike.
    final next = entries.indexWhere(
      (entry) => entry.name.compareTo(to.name) > 0,
    );
    return entries..insert(next < 0 ? entries.length : next, to);
  }
}

/// The changes on their way, over the files as they were last read.
final class TerminalFileChanges
    extends ChangesOnTheirWay<List<TerminalFileEntry>, TerminalFileChange> {
  /// Whether what is shown at [path] in [folder] came to be, once that is known;
  /// null where it is there.
  Future<bool>? coming(Object folder, String path) => onTheirWay
      .where(
        (change) =>
            !change.taken && change.folder == folder && change.to?.path == path,
      )
      .lastOrNull
      ?.made;
}
