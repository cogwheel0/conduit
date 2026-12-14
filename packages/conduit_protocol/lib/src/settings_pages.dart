import 'package:freezed_annotation/freezed_annotation.dart';

part 'settings_pages.freezed.dart';
part 'settings_pages.g.dart';

// `settingsPages.*`: Settings as the core describes it, for a client that
// draws rows by their kind and knows nothing of what each one sets.
//
// The text on these pages is prose, in the app's language: the one place
// the core words what the user reads (`RpcError` has the rule this is the
// exception to). A row's id is the core's to mint; a client sends it back
// and reads nothing from it.

/// How a Settings row is drawn and what it sends back.
enum SettingsRowKind {
  /// Leads to the page [SettingsRow.opens] names; with none, a tap acts.
  navigation,

  /// Text. What is typed stays the client's until the person commits it
  /// (Done or Return), which sends it; it is sent too before any other row
  /// of the page acts. A page sent again keeps the text being typed in a
  /// row whose value did not change, and restarts every other field.
  textField,
  multilineTextField,

  /// Text that is never shown as typed.
  secureTextField,

  /// One of [SettingsRow.options], chosen on a list of its own.
  dropdown,

  /// [dropdown] with a search field, and a filter where the options have
  /// groups.
  searchablePicker,
  toggle,

  /// One of a few [SettingsRow.options], chosen in place.
  segment,
  slider,

  /// Read only: a title, and a subtitle under it.
  info,

  /// Read only text that may run long.
  readOnlyText,

  /// A choice among a few looks, each previewed by its option's swatches.
  appearanceTiles,

  /// A day. The value is local time as ISO 8601 without a zone;
  /// [SettingsRow.min] and [SettingsRow.max] are the first and last days,
  /// in milliseconds since the epoch.
  date,

  /// A time of day, held as [date] is.
  time,

  /// One read-only line of a comparison: the title is the line, the value
  /// `added`, `removed` or `context`, the subtitle what is read aloud.
  diffLine,

  /// Source code, monospaced, filling the page it is the only row of; a
  /// disabled one reads only.
  code,
}

/// The keyboard a text row brings up.
enum SettingsKeyboard { url, email, number, decimal }

/// Which of the account's passwords a secure row holds.
enum SettingsPasswordRole { current, newPassword }

/// Where a client draws Settings: some rows are one platform's alone.
/// A colour a row's symbol is drawn in, by what it means; each client draws
/// its own platform's colour for it.
enum SettingsSymbolTint {
  /// On, working, reachable: an online device.
  positive,
}

enum SettingsPlatform { ios, android }

/// What a row holds, and what a client sends back for it: exactly one
/// field, by the row's kind.
@freezed
abstract class SettingsValue with _$SettingsValue {
  const factory SettingsValue({
    /// A switch.
    bool? flag,

    /// Text, the id of the option chosen, a date or a time.
    String? text,

    /// A slider's value.
    double? number,

    /// Row ids in their new order, for [SettingsSection.reorderId].
    List<String>? order,
  }) = _SettingsValue;

  factory SettingsValue.fromJson(Map<String, dynamic> json) =>
      _$SettingsValueFromJson(json);
}

/// A choice of a picker, segment or tiles row.
@freezed
abstract class SettingsOption with _$SettingsOption {
  const factory SettingsOption({
    required String id,
    required String label,
    String? subtitle,

    /// An SF Symbol name.
    String? symbol,
    @Default(true) bool enabled,
    @Default(false) bool destructive,

    /// The filter group of a [SettingsRowKind.searchablePicker] option.
    String? filterGroup,

    /// Colours (ARGB) previewing the option in light appearance, and in
    /// dark.
    List<int>? swatches,
    List<int>? darkSwatches,
  }) = _SettingsOption;

  factory SettingsOption.fromJson(Map<String, dynamic> json) =>
      _$SettingsOptionFromJson(json);
}

@freezed
abstract class SettingsRow with _$SettingsRow {
  const factory SettingsRow({
    /// What `settingsPages.act` names.
    required String id,
    required SettingsRowKind kind,
    required String title,
    String? subtitle,

    /// An SF Symbol name, the vocabulary every renderer maps from.
    required String symbol,
    SettingsValue? value,
    String? placeholder,
    @Default(<SettingsOption>[]) List<SettingsOption> options,

    /// A slider's bounds, or a date row's first and last days.
    double? min,
    double? max,

    /// A slider's steps; none is continuous.
    int? divisions,
    SettingsKeyboard? keyboard,
    SettingsPasswordRole? passwordRole,

    /// The unfiltered label of a searchable picker's filter.
    String? filterAllLabel,

    /// The page a tap opens, with `settingsPages.open`.
    String? opens,

    /// Whether the row shows a chevron; absent leaves it to the renderer.
    bool? showsDisclosure,
    @Default(false) bool destructive,

    /// Drawn in the accent colour, as an action.
    @Default(false) bool accent,

    /// Marked as the one in use.
    @Default(false) bool checked,
    @Default(false) bool disabled,

    /// Working on what it does: a spinner beside it.
    @Default(false) bool pending,

    /// The colour of its symbol; absent is the page's.
    SettingsSymbolTint? symbolTint,

    /// Asked before the row acts; the title is the answer that goes ahead.
    String? confirmMessage,
  }) = _SettingsRow;

  factory SettingsRow.fromJson(Map<String, dynamic> json) =>
      _$SettingsRowFromJson(json);
}

@freezed
abstract class SettingsSection with _$SettingsSection {
  const factory SettingsSection({
    @Default(<SettingsRow>[]) List<SettingsRow> rows,
    String? title,
    String? footer,

    /// The rows can be dragged into another order, which is sent as
    /// `settingsPages.act` on this id with [SettingsValue.order].
    String? reorderId,
  }) = _SettingsSection;

  factory SettingsSection.fromJson(Map<String, dynamic> json) =>
      _$SettingsSectionFromJson(json);
}

/// The question a page asks before unsaved changes are dropped.
@freezed
abstract class SettingsDiscardPrompt with _$SettingsDiscardPrompt {
  const factory SettingsDiscardPrompt({
    required String title,
    required String message,
    required String discardLabel,
    required String keepLabel,
  }) = _SettingsDiscardPrompt;

  factory SettingsDiscardPrompt.fromJson(Map<String, dynamic> json) =>
      _$SettingsDiscardPromptFromJson(json);
}

/// One Settings page, whole: the reply to `settingsPages.open` and
/// `settingsPages.act`, and the payload of `settingsPages.changed`. A
/// client draws the newest one it was sent; one equal to what it shows
/// changes nothing.
@freezed
abstract class SettingsPage with _$SettingsPage {
  const factory SettingsPage({
    required String id,
    required String title,
    @Default(<SettingsSection>[]) List<SettingsSection> sections,

    /// The row id Done sends, for a page that saves as a whole.
    String? confirmId,
    String? confirmLabel,

    /// Asked when the page is left holding text not committed, or [edited].
    /// With none, leaving drops it unasked.
    SettingsDiscardPrompt? discardPrompt,

    /// Working on what Done sent: Done waits, and the rows take no taps.
    @Default(false) bool busy,

    /// Holds changes not saved yet: leaving asks [discardPrompt].
    @Default(false) bool edited,
  }) = _SettingsPage;

  factory SettingsPage.fromJson(Map<String, dynamic> json) =>
      _$SettingsPageFromJson(json);
}

/// Params for `settingsPages.open`.
@freezed
abstract class SettingsPageOpen with _$SettingsPageOpen {
  const factory SettingsPageOpen({
    required String pageId,
    required SettingsPlatform platform,

    /// The row kinds this client draws. A row of any other kind arrives as
    /// the nearest simpler kind listed, or as an `info` row with its title
    /// and a line saying this version cannot show it. `navigation` and
    /// `info` are drawn by every client, listed or not.
    required List<SettingsRowKind> kinds,
  }) = _SettingsPageOpen;

  factory SettingsPageOpen.fromJson(Map<String, dynamic> json) =>
      _$SettingsPageOpenFromJson(json);
}

/// Params for `settingsPages.act`: a row tapped, or changed to [value].
@freezed
abstract class SettingsPageAct with _$SettingsPageAct {
  const factory SettingsPageAct({
    required String pageId,

    /// A row's id, or a section's [SettingsSection.reorderId].
    required String rowId,
    SettingsValue? value,
  }) = _SettingsPageAct;

  factory SettingsPageAct.fromJson(Map<String, dynamic> json) =>
      _$SettingsPageActFromJson(json);
}

/// Params for `settingsPages.leave`.
@freezed
abstract class SettingsPageRef with _$SettingsPageRef {
  const factory SettingsPageRef({required String pageId}) = _SettingsPageRef;

  factory SettingsPageRef.fromJson(Map<String, dynamic> json) =>
      _$SettingsPageRefFromJson(json);
}
