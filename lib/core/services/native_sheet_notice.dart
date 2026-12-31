import 'native_sheet_bridge.dart';

/// The line of a page that is shown over it.
extension NativeSheetNotice on NativeSheetDetailConfig {
  /// The row above the page's first control that says [announcement]: why a
  /// change was refused, say. It comes and goes while the page is used, so it is
  /// shown over the page's lower edge, where it moves no row from under the
  /// finger. Null where the page has nothing else.
  NativeSheetItemConfig? get notice => _withoutNotice?.notice;

  /// [sections] and [items] without the [notice].
  List<NativeSheetSectionConfig> get shownSections =>
      _withoutNotice?.sections ?? sections;
  List<NativeSheetItemConfig> get shownItems => _withoutNotice?.items ?? items;

  ({
    NativeSheetItemConfig notice,
    List<NativeSheetSectionConfig> sections,
    List<NativeSheetItemConfig> items,
  })?
  get _withoutNotice {
    if (announcement?.isEmpty ?? true) return null;
    NativeSheetItemConfig? notice;
    for (final item in items.followedBy(sections.expand((s) => s.items))) {
      if (item.kind != NativeSheetItemKind.info) break;
      if (item.title == announcement) {
        notice = item;
        break;
      }
    }
    if (notice == null) return null;
    List<NativeSheetItemConfig> without(List<NativeSheetItemConfig> rows) => [
      for (final row in rows)
        if (!identical(row, notice)) row,
    ];
    final shown = [
      for (final section in sections)
        if (without(section.items) case final rows
            when rows.isNotEmpty || section.footer != null)
          NativeSheetSectionConfig(
            items: rows,
            title: section.title,
            footer: section.footer,
            reorderActionId: section.reorderActionId,
          ),
    ];
    final rest = without(items);
    return shown.isEmpty && rest.isEmpty
        ? null
        : (notice: notice, sections: shown, items: rest);
  }
}
