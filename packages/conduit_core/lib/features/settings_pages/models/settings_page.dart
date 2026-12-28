import 'package:freezed_annotation/freezed_annotation.dart';

part 'settings_page.freezed.dart';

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

  /// Read only text that may run long: the value, or with none the
  /// subtitle.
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

/// A colour a row's symbol is drawn in, by what it means: each renderer
/// draws its own platform's colour for it.
enum SettingsSymbolTint {
  /// On, working, reachable: an online device.
  positive,
}

/// The keyboard a text row brings up.
enum SettingsKeyboard { url, email, number, decimal }

/// Which of the account's passwords a secure row holds.
enum SettingsPasswordRole { current, newPassword }

/// Where a client draws Settings.
enum SettingsPlatform { ios, android }

/// Who a page is described for: its platform, and the row kinds it draws.
@freezed
abstract class SettingsClient with _$SettingsClient {
  const factory SettingsClient({
    required SettingsPlatform platform,

    /// A kind left out is replaced before the page is answered
    /// (`settingsRowFor`).
    required Set<SettingsRowKind> kinds,
  }) = _SettingsClient;
}

/// One page, as one client asked for it.
@freezed
abstract class SettingsPageRequest with _$SettingsPageRequest {
  const factory SettingsPageRequest({
    required String pageId,
    required SettingsClient client,
  }) = _SettingsPageRequest;
}

/// What a row holds, and what a client sends back for it.
@freezed
sealed class SettingsValue with _$SettingsValue {
  /// A switch.
  const factory SettingsValue.flag(bool on) = SettingsFlag;

  /// Text, an option's id, a date or a time.
  const factory SettingsValue.text(String text) = SettingsText;
  const factory SettingsValue.number(double number) = SettingsNumber;

  /// Row ids in their new order, for [SettingsSection.reorderId].
  const factory SettingsValue.order(List<String> ids) = SettingsOrder;
}

/// The glyphs a Settings page may show, by their SF Symbol names: the
/// iPhone draws a name as it is, and every other renderer maps it to an icon
/// of its own. `test/fixtures/settings_symbols.json` lists the same names, and
/// each renderer's tests check that it draws every one of them.
enum SettingsSymbol {
  arrowClockwise('arrow.clockwise'),
  arrowCounterclockwise('arrow.counterclockwise'),
  arrowTriangleBranch('arrow.triangle.branch'),
  arrowTriangleMerge('arrow.triangle.merge'),
  bolt('bolt'),
  checkmarkCircle('checkmark.circle'),
  circle('circle'),
  circleFill('circle.fill'),
  clockArrowCirclepath('clock.arrow.circlepath'),
  cpu('cpu'),
  cubeBox('cube.box'),
  display('display'),
  docOnDoc('doc.on.doc'),
  ellipsisCircle('ellipsis.circle'),
  exclamationmarkTriangle('exclamationmark.triangle'),
  folder('folder'),
  gearshape2('gearshape.2'),
  globe('globe'),
  infoCircle('info.circle'),
  iphone('iphone'),
  key('key'),
  link('link'),
  lock('lock'),
  magnifyingglass('magnifyingglass'),
  network('network'),
  noteTextBadgePlus('note.text.badge.plus'),
  number('number'),
  paperplane('paperplane'),
  photo('photo'),
  photoOnRectangle('photo.on.rectangle'),
  puzzlepieceExtension('puzzlepiece.extension'),
  rectanglePortraitAndArrowRight('rectangle.portrait.and.arrow.right'),
  slashCircle('slash.circle'),
  sparkles('sparkles'),
  speakerWave2('speaker.wave.2'),
  squareAndArrowUp('square.and.arrow.up'),
  squareOnSquare('square.on.square'),
  textBubble('text.bubble'),
  textCursor('text.cursor'),
  trash('trash'),
  wandAndStars('wand.and.stars'),
  waveformPath('waveform.path'),
  xmarkCircle('xmark.circle');

  const SettingsSymbol(this.sfName);

  final String sfName;
}

/// A choice of a picker, segment or tiles row.
@freezed
abstract class SettingsOption with _$SettingsOption {
  const factory SettingsOption({
    required String id,
    required String label,
    String? subtitle,
    SettingsSymbol? symbol,
    @Default(true) bool enabled,
    @Default(false) bool destructive,

    /// The filter group of a [SettingsRowKind.searchablePicker] option.
    String? filterGroup,

    /// Colours (ARGB) previewing the option in light appearance, and in
    /// dark.
    List<int>? swatches,
    List<int>? darkSwatches,
  }) = _SettingsOption;
}

@freezed
abstract class SettingsRow with _$SettingsRow {
  const factory SettingsRow({
    /// What an act on the row names. Minted by the core; opaque to clients.
    required String id,
    required String title,
    @Default(SettingsRowKind.navigation) SettingsRowKind kind,
    String? subtitle,

    @Default(SettingsSymbol.circle) SettingsSymbol symbol,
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

    /// The page a tap opens (`settingsPageProvider` describes it).
    String? opens,

    /// Whether the row shows a chevron; null leaves it to the renderer.
    bool? showsDisclosure,
    @Default(false) bool destructive,

    /// Drawn in the accent colour, as an action.
    @Default(false) bool accent,

    /// Marked as the one in use.
    @Default(false) bool checked,
    @Default(false) bool disabled,

    /// Working on what it does: a spinner beside it.
    @Default(false) bool pending,

    /// The colour of its symbol; none is the page's.
    SettingsSymbolTint? symbolTint,

    /// Asked before the row acts; the title is the answer that goes ahead.
    String? confirmMessage,
  }) = _SettingsRow;
}

@freezed
abstract class SettingsSection with _$SettingsSection {
  const factory SettingsSection({
    required List<SettingsRow> rows,
    String? title,
    String? footer,

    /// The rows can be dragged into another order, which is sent as an act
    /// on this id with [SettingsValue.order].
    String? reorderId,
  }) = _SettingsSection;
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
}

/// One Settings page, in the language of the app, for one client.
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
}
