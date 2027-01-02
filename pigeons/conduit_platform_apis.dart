import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/platform/conduit_platform_apis.g.dart',
    dartOptions: DartOptions(),
    kotlinOut: 'android/app/src/main/kotlin/app/cogwheel/conduit/ConduitPlatformApis.g.kt',
    kotlinOptions: KotlinOptions(package: 'app.cogwheel.conduit'),
    swiftOut: 'ios/Runner/ConduitPlatformApis.g.swift',
    swiftOptions: SwiftOptions(),
    dartPackageName: 'conduit',
  ),
)
enum PlatformBackgroundStreamKind { chat, voice }

enum PlatformNativePasteKind { text, images, unsupported }

enum PlatformPccAvailability { available, unavailable, unsupported }

enum PlatformAppleModel { onDevice, privateCloudCompute }

enum PlatformPccQuotaStatus {
  belowLimit,
  approachingLimit,
  limitReached,
  unknown,
}

enum PlatformPccEventKind { content, usage, fallback, error, done }

enum PlatformPushTransport { apns, fcm, unifiedPush }

enum PlatformNativeSheetItemKind {
  navigation,
  textField,
  multilineTextField,
  secureTextField,
  dropdown,
  searchablePicker,
  toggle,
  segment,
  slider,
  info,
  readOnlyText,
  source,
  statusUpdate,

  /// A choice among a few looks, drawn as preview tiles with a label and a
  /// selection mark under each, as Display & Brightness draws Light and Dark.
  /// Each option's swatches paint its preview; one with dark swatches too
  /// previews both halves.
  appearanceTiles,

  /// A day as a compact date control: value is local ISO 8601 without a
  /// zone; min and max are the first and last days, in epoch milliseconds.
  date,

  /// A time of day as a compact time control; value as for [date].
  time,

  /// One read-only line of a comparison: title is the line; value is
  /// `added`, `removed` or `context`; subtitle is what VoiceOver reads.
  diffLine,

  /// Source code, monospaced, filling the page it is the only row of; value
  /// is the code, sent back as a text row's is; disabled reads only.
  code,
}

class PlatformBackgroundStreamLease {
  PlatformBackgroundStreamLease({
    required this.id,
    required this.kind,
    required this.requiresMicrophone,
    required this.startedAtMillis,
  });

  String id;
  PlatformBackgroundStreamKind kind;
  bool requiresMicrophone;
  int startedAtMillis;
}

class PlatformBackgroundStartRequest {
  PlatformBackgroundStartRequest({
    required this.streamIds,
    required this.requiresMicrophone,
    required this.leases,
  });

  List<String> streamIds;
  bool requiresMicrophone;
  List<PlatformBackgroundStreamLease> leases;
}

class PlatformBackgroundStopRequest {
  PlatformBackgroundStopRequest({required this.streamIds});

  List<String> streamIds;
}

class PlatformBackgroundKeepAliveRequest {
  PlatformBackgroundKeepAliveRequest({
    required this.streamCount,
    required this.leases,
  });

  int streamCount;
  List<PlatformBackgroundStreamLease> leases;
}

class PlatformBackgroundAudioSessionOwnerRequest {
  PlatformBackgroundAudioSessionOwnerRequest({required this.isExternal});

  bool isExternal;
}

class PlatformServiceFailureEvent {
  PlatformServiceFailureEvent({
    required this.error,
    required this.errorType,
    required this.streamIds,
  });

  String error;
  String errorType;
  List<String> streamIds;
}

class PlatformTimeLimitWarningEvent {
  PlatformTimeLimitWarningEvent({required this.remainingMinutes});

  int remainingMinutes;
}

class PlatformStreamsSuspendingEvent {
  PlatformStreamsSuspendingEvent({
    required this.streamIds,
    required this.reason,
  });

  List<String> streamIds;
  String reason;
}

class PlatformBackgroundTaskExtendedEvent {
  PlatformBackgroundTaskExtendedEvent({
    required this.streamIds,
    required this.estimatedTime,
  });

  List<String> streamIds;
  int estimatedTime;
}

class PlatformAppIntentImagePayload {
  PlatformAppIntentImagePayload({
    required this.filename,
    required this.filePath,
  });

  String filename;
  String filePath;
}

class PlatformAppIntentResponse {
  PlatformAppIntentResponse({
    required this.success,
    this.value,
    this.error,
    this.ownedFilePath,
  });

  bool success;
  String? value;
  String? error;
  String? ownedFilePath;
}

class PlatformNativePasteImageItem {
  PlatformNativePasteImageItem({
    required this.mimeType,
    required this.filePath,
  });

  String mimeType;
  String filePath;
}

class PlatformNativePastePayload {
  PlatformNativePastePayload({
    required this.kind,
    this.text,
    this.items,
    this.deliveryId,
  });

  PlatformNativePasteKind kind;
  String? text;
  List<PlatformNativePasteImageItem>? items;
  String? deliveryId;
}

/// Whether a keyboard attachment row turns an option on and off, or runs a
/// command (attaching a file, opening a sheet).
enum PlatformKeyboardAttachmentActionKind { toggle, command }

class PlatformKeyboardAttachmentActionConfig {
  PlatformKeyboardAttachmentActionConfig({
    required this.id,
    required this.label,
    this.subtitle,
    required this.sfSymbol,
    required this.section,
    this.sectionTitle,
    required this.kind,
    this.stateLabel,
    required this.enabled,
    required this.selected,
    required this.dismissesKeyboard,
  });

  String id;
  String label;
  String? subtitle;
  String sfSymbol;
  String section;

  /// Localized heading of [section], or null when it shows none.
  String? sectionTitle;
  PlatformKeyboardAttachmentActionKind kind;

  /// Localized on/off state a toggle row reads to VoiceOver.
  String? stateLabel;
  bool enabled;
  bool selected;
  bool dismissesKeyboard;
}

class PlatformKeyboardAttachmentConfig {
  PlatformKeyboardAttachmentConfig({required this.actions});

  List<PlatformKeyboardAttachmentActionConfig> actions;
}

class PlatformKeyboardAttachmentActionEvent {
  PlatformKeyboardAttachmentActionEvent({required this.id});

  String id;
}

class PlatformKeyboardAttachmentVisibilityEvent {
  PlatformKeyboardAttachmentVisibilityEvent({required this.visible});

  bool visible;
}

class PlatformRect {
  PlatformRect({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  double x;
  double y;
  double width;
  double height;
}

class PlatformDropdownOption {
  PlatformDropdownOption({
    required this.id,
    required this.label,
    this.subtitle,
    this.sfSymbol,
    required this.enabled,
    required this.destructive,
  });

  String id;
  String label;
  String? subtitle;
  String? sfSymbol;
  bool enabled;
  bool destructive;
}

class PlatformImageViewerItem {
  PlatformImageViewerItem({required this.path, this.title});

  String path;
  String? title;
}

class PlatformImageViewerRequest {
  PlatformImageViewerRequest({
    required this.items,
    required this.initialIndex,
    this.sourceRect,
  });

  List<PlatformImageViewerItem> items;
  int initialIndex;

  /// Global logical rect of the tapped thumbnail, used for the zoom transition.
  PlatformRect? sourceRect;
}

class PlatformDropdownRequest {
  PlatformDropdownRequest({
    this.title,
    this.message,
    this.cancelLabel,
    required this.options,
    this.sourceRect,
  });

  String? title;
  String? message;
  String? cancelLabel;
  List<PlatformDropdownOption> options;
  PlatformRect? sourceRect;
}

class PlatformNativeSheetOption {
  PlatformNativeSheetOption({
    required this.id,
    required this.label,
    this.subtitle,
    this.sfSymbol,
    required this.enabled,
    required this.destructive,
    required this.ancestorHasMoreSiblings,
    required this.showBranch,
    required this.hasMoreSiblings,
    this.filterGroup,
    this.swatchesArgb,
    this.darkSwatchesArgb,
    this.sampleLabel,
  });

  String id;
  String label;
  String? subtitle;
  String? sfSymbol;
  bool enabled;
  bool destructive;
  List<bool> ancestorHasMoreSiblings;
  bool showBranch;
  bool hasMoreSiblings;
  String? filterGroup;
  /// Colours (ARGB) that preview a palette, in light and dark appearance.
  List<int>? swatchesArgb;
  List<int>? darkSwatchesArgb;
  /// Names the play button at the row's end; null for a row without one.
  String? sampleLabel;
}

class PlatformNativeSheetTheme {
  PlatformNativeSheetTheme({
    required this.isDark,
    required this.backgroundArgb,
    required this.surfaceArgb,
    required this.elevatedSurfaceArgb,
    required this.inputArgb,
    required this.foregroundArgb,
    required this.secondaryForegroundArgb,
    required this.iconArgb,
    required this.borderArgb,
    required this.accentArgb,
    required this.accentFillArgb,
    required this.destructiveArgb,
  });

  bool isDark;
  int backgroundArgb;
  int surfaceArgb;
  int elevatedSurfaceArgb;
  int inputArgb;
  int foregroundArgb;
  int secondaryForegroundArgb;
  int iconArgb;
  int borderArgb;
  int accentArgb;
  int accentFillArgb;
  int destructiveArgb;
}

class PlatformNativeSheetItem {
  PlatformNativeSheetItem({
    required this.id,
    required this.title,
    this.subtitle,
    required this.sfSymbol,
    this.iconAsset,
    this.iconSize,
    this.showsDisclosure,
    required this.destructive,
    required this.dismissOnSelect,
    this.actionId,
    this.actionValue,
    this.url,
    required this.kind,
    this.value,
    this.placeholder,
    required this.options,
    this.sourceIndex,
    this.sourceUrl,
    this.sourceType,
    this.snippet,
    this.faviconUrl,
    required this.queries,
    required this.links,
    required this.pending,
    this.min,
    this.max,
    this.divisions,
    this.avatarName,
    this.avatarBytes,
    this.checked,
    this.accent,
    this.usesProfileAvatar,
    this.filterAllLabel,
    this.confirmMessage,
    this.disabled,
    this.keyboard,
    this.passwordRole,
    this.rowActions,
    this.symbolColor,
  });

  String id;
  String title;
  String? subtitle;
  String sfSymbol;
  String? iconAsset;
  double? iconSize;
  bool? showsDisclosure;
  bool destructive;
  bool dismissOnSelect;
  String? actionId;
  Object? actionValue;
  String? url;
  PlatformNativeSheetItemKind kind;
  Object? value;
  String? placeholder;
  List<PlatformNativeSheetOption> options;
  int? sourceIndex;
  String? sourceUrl;
  String? sourceType;
  String? snippet;
  String? faviconUrl;
  List<String> queries;
  List<PlatformNativeSheetLink> links;
  bool pending;
  double? min;
  double? max;
  int? divisions;

  /// Shown as a round picture -- [avatarBytes], else this name's initials --
  /// in place of the symbol.
  String? avatarName;
  Uint8List? avatarBytes;

  /// Marks the row in use with a check.
  bool? checked;

  /// Draws the row in the accent color, as an action.
  bool? accent;

  /// The sheet's profile summary: a large avatar beside title and subtitle.
  bool? usesProfileAvatar;

  String? filterAllLabel;

  /// Asked before the row acts; the row's title confirms.
  String? confirmMessage;

  /// Shown dimmed, and does nothing when tapped.
  bool? disabled;

  /// The keyboard a text row brings up: `url`, `email`, `number`, `emoji`, or
  /// the default when null.
  String? keyboard;

  /// For a secure row holding the account's own password: `current`, or
  /// `newPassword` for one being set. Null marks any other secret (an API
  /// key, a token), which the system must not offer to save as a password.
  String? passwordRole;

  /// What else the row can do, besides what a tap does: a long press lists
  /// them, and a swipe offers them where the page is not reordering.
  List<PlatformNativeSheetRowAction>? rowActions;

  /// The colour the row's symbol is drawn in, as ARGB, in place of the
  /// page's tint: a calendar's own colour, say.
  int? symbolColor;
}

/// One more thing a row can do, sent as its own control id.
class PlatformNativeSheetRowAction {
  PlatformNativeSheetRowAction({
    required this.id,
    required this.label,
    this.sfSymbol,
    required this.destructive,
    this.confirmMessage,
    this.detailId,
  });

  String id;
  String label;
  String? sfSymbol;
  bool destructive;

  /// Asked before it acts; the label confirms.
  String? confirmMessage;

  /// The page it opens instead of sending its id.
  String? detailId;
}

class PlatformNativeSheetLink {
  PlatformNativeSheetLink({required this.url, this.title, this.faviconUrl});

  String url;
  String? title;
  String? faviconUrl;
}

class PlatformNativeSheetSection {
  PlatformNativeSheetSection({
    this.title,
    this.footer,
    required this.items,
    this.reorderActionId,
  });

  String? title;
  String? footer;
  List<PlatformNativeSheetItem> items;
  String? reorderActionId;
}

class PlatformNativeEditProfileSheetConfig {
  PlatformNativeEditProfileSheetConfig({
    required this.title,
    required this.saveLabel,
    required this.cancelLabel,
    required this.okLabel,
    required this.footerText,
    required this.nameLabel,
    required this.nameRequiredMessage,
    required this.customGenderRequiredMessage,
    required this.bioLabel,
    required this.bioHint,
    required this.genderLabel,
    required this.genderPreferNotToSay,
    required this.genderMale,
    required this.genderFemale,
    required this.genderCustom,
    required this.customGenderLabel,
    required this.customGenderHint,
    required this.birthDateLabel,
    required this.selectBirthDateLabel,
    required this.clearLabel,
    required this.uploadFromDeviceLabel,
    required this.useInitialsLabel,
    required this.removeAvatarLabel,
    required this.currentAvatarLabel,
  });

  String title;
  String saveLabel;
  String cancelLabel;
  String okLabel;
  String footerText;
  String nameLabel;
  String nameRequiredMessage;
  String customGenderRequiredMessage;
  String bioLabel;
  String bioHint;
  String genderLabel;
  String genderPreferNotToSay;
  String genderMale;
  String genderFemale;
  String genderCustom;
  String customGenderLabel;
  String customGenderHint;
  String birthDateLabel;
  String selectBirthDateLabel;
  String clearLabel;
  String uploadFromDeviceLabel;
  String useInitialsLabel;
  String removeAvatarLabel;
  String currentAvatarLabel;
}

class PlatformNativeProfileSheetUser {
  PlatformNativeProfileSheetUser({
    required this.displayName,
    required this.email,
    required this.initials,
    this.avatarUrl,
    this.avatarBytes,
    required this.avatarIsTemplate,
    required this.avatarHeaders,
    this.bio,
    this.gender,
    this.dateOfBirth,
    this.profileImageUrl,
  });

  String displayName;
  String email;
  String initials;
  String? avatarUrl;
  Uint8List? avatarBytes;
  bool avatarIsTemplate;
  Map<String, String> avatarHeaders;
  String? bio;
  String? gender;
  String? dateOfBirth;
  String? profileImageUrl;
}

class PlatformNativeSheetDetail {
  PlatformNativeSheetDetail({
    required this.id,
    required this.title,
    this.subtitle,
    required this.items,
    required this.sections,
    this.confirmActionId,
    this.confirmActionLabel,
    this.maxHeightFraction,
    this.trailingActionId,
    this.trailingActionSfSymbol,
    this.trailingActionDetailId,
    this.discardTitle,
    this.discardMessage,
    this.discardConfirmLabel,
    this.discardCancelLabel,
    this.busy,
    this.announcement,
    this.notice,
    this.edited,
    this.search,
    this.calendar,
  });

  String id;
  String title;
  String? subtitle;
  List<PlatformNativeSheetItem> items;
  List<PlatformNativeSheetSection> sections;
  String? confirmActionId;
  String? confirmActionLabel;
  double? maxHeightFraction;

  /// A bar button that closes the sheet and then sends this action.
  String? trailingActionId;
  String? trailingActionSfSymbol;

  /// With it, the bar button pushes this page and sends no action.
  String? trailingActionDetailId;

  /// What the page asks before its unsaved changes are dropped, by Back,
  /// a swipe back, or the sheet swiped away. Null drops them without asking.
  String? discardTitle;
  String? discardMessage;
  String? discardConfirmLabel;
  String? discardCancelLabel;

  /// Working on what Done sent: Done waits, and the rows take no taps.
  bool? busy;

  /// Read out by assistive technology as the page is described with it.
  String? announcement;

  /// The row that says [announcement], shown over the page, not in its list.
  PlatformNativeSheetItem? notice;

  /// Holds changes not yet saved, made on this page or on the pages it
  /// leads to: leaving asks the discard question.
  bool? edited;

  /// A search field above the rows, filtering them as the person types.
  PlatformNativeSheetSearch? search;

  /// A month calendar above the rows, the rows being the chosen day's.
  PlatformNativeSheetMonthCalendar? calendar;
}

/// A page's month calendar: the system's month grid, with marks under the
/// days that hold something. Paging to another month goes back as a change
/// of `<id>:month` with the month's first day, and choosing a day as a
/// change of `<id>:day` with that day, each as `yyyy-MM-dd`.
class PlatformNativeSheetMonthCalendar {
  PlatformNativeSheetMonthCalendar({
    required this.id,
    required this.month,
    required this.selectedDay,
    required this.marks,
    this.locale,
  });

  String id;

  /// The language the grid's month and weekday names are in, as a BCP 47
  /// tag: the app's own, which may not be the device's. Null for the device's.
  String? locale;

  /// The first day of the month to show, `yyyy-MM-dd`. The grid keeps the
  /// month the person paged to unless this changes.
  String month;

  /// The chosen day, `yyyy-MM-dd`.
  String selectedDay;

  /// The days that hold something, with the colours to mark them in.
  List<PlatformNativeSheetCalendarMark> marks;
}

/// A day of a month calendar that holds something: a dot under it in each
/// of [colors] (ARGB), up to three.
class PlatformNativeSheetCalendarMark {
  PlatformNativeSheetCalendarMark({required this.day, required this.colors});

  /// `yyyy-MM-dd`.
  String day;
  List<int> colors;
}

/// A page's search field: what is typed goes back as a change of [id] a
/// moment after typing pauses, and as the empty text on cancel.
class PlatformNativeSheetSearch {
  PlatformNativeSheetSearch({
    required this.id,
    this.placeholder,
    required this.value,
  });

  String id;
  String? placeholder;

  /// The query the page's rows answer; typing stays unless this changes.
  String value;
}

class PlatformNativeProfileSheetConfig {
  PlatformNativeProfileSheetConfig({
    required this.profile,
    this.profileMenuTitle,
    required this.editProfileLabel,
    this.editProfileSheet,
    this.supportTitle,
    this.supportSubtitle,
    required this.menuItems,
    required this.supportItems,
    required this.sections,
    required this.detailSheets,
  });

  PlatformNativeProfileSheetUser profile;
  String? profileMenuTitle;
  String editProfileLabel;
  PlatformNativeEditProfileSheetConfig? editProfileSheet;
  String? supportTitle;
  String? supportSubtitle;
  List<PlatformNativeSheetItem> menuItems;
  List<PlatformNativeSheetItem> supportItems;
  List<PlatformNativeSheetSection> sections;
  List<PlatformNativeSheetDetail> detailSheets;
}

class PlatformNativeSheetModelOption {
  PlatformNativeSheetModelOption({
    required this.id,
    required this.name,
    this.subtitle,
    this.sfSymbol,
    this.avatarUrl,
    this.avatarBytes,
    required this.avatarHeaders,
    required this.tags,
  });

  String id;
  String name;
  String? subtitle;
  String? sfSymbol;
  String? avatarUrl;
  Uint8List? avatarBytes;
  Map<String, String> avatarHeaders;
  List<String> tags;
}

class PlatformNativeSheetModelSelectorRequest {
  PlatformNativeSheetModelSelectorRequest({
    required this.presentationId,
    required this.title,
    this.selectedModelId,
    required this.models,
    required this.pinnedModelIds,
    required this.featuredModelIds,
    required this.allowsPinning,
    this.pinTitle,
    this.unpinTitle,
    required this.moreModelsTitle,
    required this.searchModelsTitle,
    required this.reasoningEffortTitle,
    required this.reasoningEffortValue,
    required this.reasoningEffortOptions,
    required this.reasoningEffortLabels,
    required this.allowsCustomReasoningEffort,
    required this.customReasoningEffortTitle,
    required this.customReasoningEffortHint,
    required this.modelControls,
    required this.modelControlDefaultTitle,
  });

  String presentationId;
  String title;
  String? selectedModelId;
  List<PlatformNativeSheetModelOption> models;
  List<String> pinnedModelIds;
  List<String> featuredModelIds;
  bool allowsPinning;
  String? pinTitle;
  String? unpinTitle;
  String moreModelsTitle;
  String searchModelsTitle;
  String reasoningEffortTitle;
  String reasoningEffortValue;
  List<String> reasoningEffortOptions;
  Map<String, String> reasoningEffortLabels;
  bool allowsCustomReasoningEffort;
  String customReasoningEffortTitle;
  String customReasoningEffortHint;

  /// The selected model's own settings (effort, service tier), a row each.
  List<PlatformNativeSheetModelControl> modelControls;

  /// What a control's row says while nothing is picked and it has no default.
  String modelControlDefaultTitle;
}

/// One of a model's own settings, as the model selector offers it.
class PlatformNativeSheetModelControl {
  PlatformNativeSheetModelControl({
    required this.key,
    required this.title,
    this.value,
    required this.options,
    required this.labels,
  });

  String key;
  String title;

  /// The option that applies now, or null when none does.
  String? value;
  List<String> options;
  Map<String, String> labels;
}

class PlatformNativeSheetOptionsSelectorRequest {
  PlatformNativeSheetOptionsSelectorRequest({
    required this.title,
    this.subtitle,
    this.selectedOptionId,
    required this.searchable,
    required this.options,
    this.filterAllLabel,
  });

  String title;
  String? subtitle;
  String? selectedOptionId;
  bool searchable;
  List<PlatformNativeSheetOption> options;

  String? filterAllLabel;
}

/// One answer to a question asked over the sheet.
class PlatformNativeSheetAlertAction {
  PlatformNativeSheetAlertAction({
    required this.id,
    required this.label,
    required this.style,
  });

  String id;
  String label;

  /// `default`, `cancel` or `destructive`.
  String style;
}

/// A question asked over whatever the sheet shows.
class PlatformNativeSheetAlertRequest {
  PlatformNativeSheetAlertRequest({
    required this.title,
    this.message,
    required this.actions,
  });

  String title;
  String? message;
  List<PlatformNativeSheetAlertAction> actions;
}

/// A sign-in page shown in a web view over Settings.
class PlatformWebSignInRequest {
  PlatformWebSignInRequest({
    required this.sessionId,
    required this.title,
    required this.url,
    required this.pageScript,
    required this.checkScript,
    required this.checkUrl,
    required this.cancelLabel,
    required this.reloadLabel,
    required this.loadFailedMessage,
  });

  /// Names this sign-in in the questions the web view asks Dart.
  String sessionId;
  String title;

  /// The page it opens on, where [pageScript] runs first in every frame.
  String url;
  String pageScript;

  /// Body of an async JavaScript function (argument `url`: [checkUrl]): is
  /// the user signed in? Run on a page Dart agrees to.
  String checkScript;
  String checkUrl;
  String cancelLabel;
  String reloadLabel;
  String loadFailedMessage;
}

class PlatformNativeSheetDatePickerRequest {
  PlatformNativeSheetDatePickerRequest({
    required this.title,
    required this.initialDateIso8601,
    required this.firstDateIso8601,
    required this.lastDateIso8601,
    this.doneLabel,
    this.cancelLabel,
  });

  String title;
  String initialDateIso8601;
  String firstDateIso8601;
  String lastDateIso8601;
  String? doneLabel;
  String? cancelLabel;
}

class PlatformNativeSheetTextEditorRequest {
  PlatformNativeSheetTextEditorRequest({
    required this.title,
    required this.value,
    this.placeholder,
    this.sendLabel,
    required this.valueId,
    required this.sendActionId,
    required this.closeActionId,
    this.emitChanges = false,
  });

  String title;
  String value;
  String? placeholder;
  String? sendLabel;
  String valueId;
  String sendActionId;
  String closeActionId;
  bool emitChanges;
}

class PlatformNativeSheetResultRequest {
  PlatformNativeSheetResultRequest({
    required this.root,
    required this.detailSheets,
  });

  PlatformNativeSheetDetail root;
  List<PlatformNativeSheetDetail> detailSheets;
}

class PlatformNativeSheetApplyDetailPatchRequest {
  PlatformNativeSheetApplyDetailPatchRequest({
    required this.detailId,
    required this.items,
    required this.sections,
    this.title,
    this.subtitle,
    required this.clearSubtitle,
    this.detailSheets,
    this.whole,
  });

  String detailId;
  List<PlatformNativeSheetItem> items;
  List<PlatformNativeSheetSection> sections;
  String? title;
  String? subtitle;
  bool clearSubtitle;
  List<PlatformNativeSheetDetail>? detailSheets;

  /// The page in full, replacing everything it was -- its bar actions and
  /// discard question too, which a patch of rows keeps.
  PlatformNativeSheetDetail? whole;
}

class PlatformNativeSheetControlChangedEvent {
  PlatformNativeSheetControlChangedEvent({required this.id, this.value});

  String id;
  Object? value;
}

class PlatformNativeSheetDetailAppearedEvent {
  PlatformNativeSheetDetailAppearedEvent({required this.detailId});

  String detailId;
}

class PlatformNativeSheetModelPinToggledEvent {
  PlatformNativeSheetModelPinToggledEvent({required this.modelId});

  String modelId;
}

class PlatformNativeSheetReasoningEffortChangedEvent {
  PlatformNativeSheetReasoningEffortChangedEvent({required this.value});

  String value;
}

class PlatformNativeSheetModelControlChangedEvent {
  PlatformNativeSheetModelControlChangedEvent({
    required this.key,
    required this.value,
  });

  String key;
  String value;
}

class PlatformNativeEditProfileCommittedEvent {
  PlatformNativeEditProfileCommittedEvent({
    this.name,
    this.profileImageUrl,
    this.bio,
    this.gender,
    this.dateOfBirth,
  });

  String? name; // In every field, null is unchanged and '' is emptied.
  String? profileImageUrl;
  String? bio;
  String? gender;
  String? dateOfBirth;
}

class PlatformNativeSheetActionResult {
  PlatformNativeSheetActionResult({
    required this.actionId,
    required this.values,
  });

  String actionId;
  Map<String, Object?> values;
}

class PlatformPccStatus {
  PlatformPccStatus({
    required this.availability,
    required this.quotaStatus,
    required this.quotaLimitReached,
    required this.canIncreaseQuota,
    this.message,
    this.quotaResetAtMilliseconds,
    this.contextSize,
    this.supportsCurrentLocale,
  });

  PlatformPccAvailability availability;
  PlatformPccQuotaStatus quotaStatus;
  bool quotaLimitReached;
  bool canIncreaseQuota;
  String? message;
  int? quotaResetAtMilliseconds;
  int? contextSize;
  bool? supportsCurrentLocale;
}

class PlatformPccImage {
  PlatformPccImage({required this.mimeType, required this.bytes});

  String mimeType;
  Uint8List bytes;
}

class PlatformPccMessage {
  PlatformPccMessage({
    required this.role,
    required this.content,
    required this.images,
  });

  String role;
  String content;
  List<PlatformPccImage> images;
}

class PlatformPccToolDefinition {
  PlatformPccToolDefinition({
    required this.name,
    required this.toolDescription,
    required this.inputSchemaJson,
  });

  String name;
  String toolDescription;
  String inputSchemaJson;
}

class PlatformPccToolCall {
  PlatformPccToolCall({
    required this.runId,
    required this.callId,
    required this.name,
    required this.argumentsJson,
  });

  String runId;
  String callId;
  String name;
  String argumentsJson;
}

class PlatformPccToolResult {
  PlatformPccToolResult({required this.content, required this.cancelled});

  String content;
  bool cancelled;
}

class PlatformPccCompletionRequest {
  PlatformPccCompletionRequest({
    required this.runId,
    required this.model,
    required this.messages,
    required this.tools,
    required this.allowOnDeviceFallback,
    this.reasoningLevel,
    this.temperature,
    this.maximumResponseTokens,
    this.topP,
    this.topK,
    this.seed,
    this.greedySampling,
    this.responseSchemaName,
    this.responseSchemaJson,
  });

  String runId;
  PlatformAppleModel model;
  List<PlatformPccMessage> messages;
  List<PlatformPccToolDefinition> tools;
  bool allowOnDeviceFallback;
  String? reasoningLevel;
  double? temperature;
  int? maximumResponseTokens;
  double? topP;
  int? topK;
  int? seed;
  bool? greedySampling;
  String? responseSchemaName;
  String? responseSchemaJson;
}

class PlatformPccStreamEvent {
  PlatformPccStreamEvent({
    required this.runId,
    required this.kind,
    this.content,
    this.inputTokenCount,
    this.outputTokenCount,
    this.reasoningTokenCount,
    this.totalTokenCount,
  });

  String runId;
  PlatformPccEventKind kind;
  String? content;
  int? inputTokenCount;
  int? outputTokenCount;
  int? reasoningTokenCount;
  int? totalTokenCount;
}

@HostApi()
abstract class BackgroundStreamingHostApi {
  void startBackgroundExecution(PlatformBackgroundStartRequest request);
  void stopBackgroundExecution(PlatformBackgroundStopRequest request);
  void keepAlive(PlatformBackgroundKeepAliveRequest request);
  bool checkBackgroundRefreshStatus();
  bool checkNotificationPermission();
  void setExternalAudioSessionOwner(
    PlatformBackgroundAudioSessionOwnerRequest request,
  );
  int getActiveStreamCount();
  List<PlatformBackgroundStreamLease> getActiveStreamLeases();
  void stopAllBackgroundExecution();
}

@FlutterApi()
abstract class BackgroundStreamingFlutterApi {
  int checkStreams();
  void streamsSuspending(PlatformStreamsSuspendingEvent event);
  void backgroundTaskExpiring();
  void backgroundTaskExtended(PlatformBackgroundTaskExtendedEvent event);
  void backgroundKeepAlive();
  void serviceFailed(PlatformServiceFailureEvent event);
  void timeLimitApproaching(PlatformTimeLimitWarningEvent event);
  void microphonePermissionFallback();
}

@FlutterApi()
abstract class AppIntentFlutterApi {
  @async
  PlatformAppIntentResponse askChat(String invocationId, String? prompt);

  @async
  PlatformAppIntentResponse startVoiceCall(String invocationId);

  @async
  PlatformAppIntentResponse sendText(String invocationId, String text);

  @async
  PlatformAppIntentResponse sendUrl(String invocationId, String url);

  @async
  PlatformAppIntentResponse sendImage(
    String invocationId,
    PlatformAppIntentImagePayload payload,
  );
}

@HostApi()
abstract class AppIntentHostApi {
  void setReady(bool ready);
}

@HostApi()
abstract class NativePasteHostApi {
  @async
  bool requestPaste();
}

@FlutterApi()
abstract class NativePasteFlutterApi {
  @async
  bool onPaste(PlatformNativePastePayload payload);
}

@HostApi()
abstract class NativeKeyboardAttachmentHostApi {
  void configure(PlatformKeyboardAttachmentConfig config);
  bool toggle(PlatformKeyboardAttachmentConfig config);
  void hide();
}

@FlutterApi()
abstract class NativeKeyboardAttachmentFlutterApi {
  void onAction(PlatformKeyboardAttachmentActionEvent event);
  void onVisibilityChanged(PlatformKeyboardAttachmentVisibilityEvent event);
}

@HostApi()
abstract class NativeDropdownHostApi {
  @async
  String? show(PlatformDropdownRequest request);

  /// Prepares native menu presentation and reports availability.
  bool initializeContextMenu();

  @async
  String? showContextMenu(int id, PlatformDropdownRequest menu, Uint8List png);

  /// Answers as that menu starts to close, or with [gone] once it is gone.
  @async
  void contextMenuCloses(int id, bool gone);

  void cancelContextMenu(int requestId);
}

/// iOS only. Presents local image files in Quick Look.
@HostApi()
abstract class NativeImageViewerHostApi {
  /// Completes when the viewer is dismissed. Fails when it cannot be shown.
  @async
  void present(PlatformImageViewerRequest request);
}

/// A native screen Flutter can open: one value per screen moved to native.
enum PlatformNativeScreen {
  /// Debug and profile builds only: proves the way in and out, and opens the
  /// measuring transcript.
  placeholder,

  /// The sidebar's archived chats, as a screen of their own.
  archivedChats,
}

/// How a native screen ended.
enum PlatformNativeScreenExit {
  /// Not shown: no such screen here, or another native screen is up.
  unavailable,

  /// The person went back.
  closed,

  /// The person picked a chat for Flutter to open, named by `chatId`.
  openChat,

  /// The person asked to share the chat named by `chatId`: Flutter shows its
  /// share sheet for it.
  shareChat,
}

class PlatformNativeScreenRequest {
  PlatformNativeScreenRequest({required this.screen});

  PlatformNativeScreen screen;
}

class PlatformNativeScreenResult {
  PlatformNativeScreenResult({required this.exit, this.chatId});

  PlatformNativeScreenExit exit;

  /// The chat to open, for [PlatformNativeScreenExit.openChat], or to share,
  /// for [PlatformNativeScreenExit.shareChat]: an id as the protocol's
  /// `chats.list` gives it.
  String? chatId;
}

/// Native screens over the Flutter view. iOS debug builds show them; release
/// builds and Android answer [PlatformNativeScreenExit.unavailable].
@HostApi()
abstract class NativeScreenHostApi {
  /// Completes once the screen is off, saying how: Flutter acts after that.
  @async
  PlatformNativeScreenResult present(PlatformNativeScreenRequest request);

  /// Takes the screen shown away at once, if there is one: Flutter has gone
  /// somewhere else underneath. Its `present` then completes as closed.
  void dismiss();
}

/// What a native drawer shows: one value per drawer content.
enum PlatformNativeDrawerContent {
  /// The sidebar's Chats history.
  chatList,
}

/// What Flutter shows under the drawer, which the drawer marks.
class PlatformNativeDrawerShown {
  PlatformNativeDrawerShown({
    this.chatId,
    this.folderId,
    this.destination,
    required this.destinations,
    required this.histories,
    required this.history,
    this.roomId,
    this.profileImage,
    required this.pageCornerRadius,
    required this.pageColor,
    required this.pageTextColor,
  });

  /// The chat open in Flutter, as the protocol's `chats.list` names it.
  String? chatId;

  /// The folder whose page Flutter shows.
  String? folderId;

  /// The destination page Flutter shows, one of [destinations].
  String? destination;

  /// The sidebar's destinations besides its chats, in its order, by the
  /// core's tab rule: `hermes`, `notes`, `terminal`, `channels`.
  List<String> destinations;

  /// The histories the sidebar has, in its order: `chats` and `hermes`
  /// with an account and Hermes, `chats` alone without Hermes, `hermes`
  /// alone while Hermes is the only backend. The switcher shows with two.
  List<String> histories;

  /// The Hermes room Flutter shows, which the Rooms section marks.
  String? roomId;

  /// The history the sliding sidebar shows, `chats` or `hermes`
  /// (`sidebarSelectedHistoryTabProvider`): the drawer's switcher shows the
  /// same, with Hermes among [destinations].
  String history;

  /// The sidebar profile button's image, as its native glass button draws
  /// it: the account's photo or initials centred on a 44 pt canvas (PNG).
  /// Null while it loads, or with no account to show.
  Uint8List? profileImage;

  /// What the page pushed aside looks like, as the sliding sidebar draws
  /// it: the corner radius it reaches when open (the screen's), the page's
  /// colour behind those corners and under its veil, and its text's colour,
  /// toward which the veil greys and in which its edge is drawn (ARGB).
  double pageCornerRadius;
  int pageColor;
  int pageTextColor;
}

class PlatformNativeDrawerRequest {
  PlatformNativeDrawerRequest({
    required this.content,
    required this.rightToLeft,
    required this.shown,
  });

  PlatformNativeDrawerContent content;

  /// Flutter's layout direction: the drawer comes from the trailing edge in
  /// a right-to-left language.
  bool rightToLeft;

  PlatformNativeDrawerShown shown;
}

/// What the drawer asks Flutter to do.
enum PlatformNativeDrawerHandOffKind {
  /// Open the chat named by `id`, as the protocol's `chats.list` gives it.
  openChat,
  newChat,
  openSettings,

  /// Open the folder page of the folder named by `id`.
  openFolder,

  /// Open the page of the sidebar destination named by `id`: `hermes`,
  /// `notes`, `terminal` or `channels`.
  openDestination,

  /// Share the chat named by `id` with the app's share sheet, which shows
  /// once the drawer has gone.
  shareChat,

  /// Open the Hermes session named by `id`, as `hermes.sessions` gives it.
  openHermesSession,

  /// Start a chat with Hermes, as the Hermes history's New Chat does.
  newHermesChat,

  /// Show the Scheduled Agents sheet, once the drawer has gone.
  openScheduledAgents,

  /// Open the Bot Chat of the bot named by `id` (its profile name).
  openHermesBot,

  /// Open the Hermes room named by `id`.
  openHermesRoom,

  /// Show the sheet that makes a Hermes room, once the drawer has gone.
  newHermesRoom,
}

class PlatformNativeDrawerHandOff {
  PlatformNativeDrawerHandOff({required this.kind, this.id});

  PlatformNativeDrawerHandOffKind kind;
  String? id;
}

/// How Flutter took a hand-off.
enum PlatformNativeDrawerHandOffOutcome {
  /// Done: the drawer closes.
  committed,

  /// Dropped, as when something newer took over: the drawer stays. Settings
  /// is the exception: it waits for the drawer to go before it opens, so
  /// when it is dropped the drawer has already gone.
  cancelled,

  /// It did not work, and Flutter shows its usual message, which it draws
  /// under the drawer: the drawer closes so it can be read.
  failed,

  /// This build does not do it yet: the drawer stays.
  unsupported,
}

/// A native drawer over the live Flutter view, iOS only. Flutter keeps its
/// view in the window and keeps drawing; it recognises the opening drag
/// (it alone knows which of its own views own a sideways drag) and streams
/// it here, and the drawer finishes or cancels the movement on release.
/// Builds without native screens answer `false` to `open` and `dragStarted`
/// and ignore the rest. Android registers no handler: every call fails with
/// a channel error, which Flutter takes as `false`.
@HostApi()
abstract class NativeDrawerHostApi {
  /// Slides the drawer in. False when it cannot show now: this build has
  /// none, or something is presented over Flutter.
  bool open(PlatformNativeDrawerRequest request);

  /// Flutter's opening drag began: the drawer appears, closed, to follow it.
  /// False as for [open].
  bool dragStarted(PlatformNativeDrawerRequest request);

  /// The drag is [offset] points toward open from where it began. The touch
  /// happened at [touchMicros] on the clock of iOS's touch timestamps, or 0
  /// in a release build, which measures nothing.
  void dragMoved(double offset, int touchMicros);

  /// The drag ended, moving at [velocity] points a second toward open: the
  /// drawer settles open or closed.
  void dragEnded(double velocity);

  /// Slides the drawer away, if it is up: Flutter went somewhere else.
  void close();

  /// What Flutter shows changed while the drawer is up.
  void update(PlatformNativeDrawerShown shown);
}

@FlutterApi()
abstract class NativeDrawerFlutterApi {
  /// Asks Flutter to act, then acts on the answer
  /// ([PlatformNativeDrawerHandOffOutcome]).
  @async
  PlatformNativeDrawerHandOffOutcome handOff(
    PlatformNativeDrawerHandOff request,
  );

  /// The drawer has gone, or did not show after all.
  void closed();

  /// The drawer shows the archived chats, or no longer does. They page into
  /// the chat list the app's sidebar shares: while they show, the sidebar
  /// leaves that list's archived chats as they are, and sets them back after.
  void archivedShown(bool shown);

  /// The drawer's switcher picked [history], `chats` or `hermes`: the
  /// sidebar shows it from now on, in the drawer and without it.
  void historySelected(String history);
}

/// What the chat page's top bar offers in the temporary switch's place
/// (the core's `chatBarActions`).
enum PlatformNativeChatTemporaryAction {
  none,

  /// The switch: [PlatformNativeChatPageState.temporary] is its state.
  toggle,

  /// Save Chat: the temporary chat with messages becomes a stored one.
  save,
}

/// What Flutter's composer knows of the draft it names
/// ([PlatformNativeChatPageState.draftChatId]).
enum PlatformNativeChatDraftRead {
  /// Nothing told yet for the chat shown: its saved draft may still be
  /// read, and would replace anything typed for it before.
  unknown,

  /// Its saved draft was read: [PlatformNativeChatPageState.draft] is it.
  read,

  /// Its read failed: the field is the person's own, as Flutter's field
  /// goes on after a failed read; a stored draft may still exist.
  unread,
}

/// The app's read-aloud as the native chat page shows it.
enum PlatformNativeChatReadAloud {
  idle,

  /// Getting the engine or the audio ready.
  preparing,

  /// Speaking, or paused.
  speaking,
  failed,
}

/// The app's dictation in the composer, as the native chat page draws it.
enum PlatformNativeChatDictation {
  idle,

  /// Asked to start: permissions, the engine and the recording getting ready.
  starting,

  /// Listening: the words reach the draft as they come.
  listening,

  /// Stopped; the server engine is turning the recording into text.
  transcribing,
}

/// A system picker the native chat page presents for the composer.
enum PlatformNativeChatPicker {
  files,
  photos,
  camera,

  /// The address of a web page to read into the chat.
  webPage,
}

/// Where an item of the composer's tray stands.
enum PlatformNativeChatTrayStatus { pending, uploading, completed, failed }

/// An item of the app's composer tray, as the native chat page shows it: a
/// file, or context (a web page, a knowledge base). Never its contents.
class PlatformNativeChatTrayItem {
  PlatformNativeChatTrayItem({
    required this.key,
    required this.name,
    this.size,
    required this.image,
    required this.context,
    required this.status,
    this.progress,
    this.error,
    this.thumbnailPath,
  });

  /// Names the item to the services (the core's tray key) and in a removal.
  String key;
  String name;

  /// In bytes, when known.
  int? size;
  bool image;

  /// Context, not a file.
  bool context;
  PlatformNativeChatTrayStatus status;

  /// While uploading: 0 to 100, in tens.
  int? progress;

  /// Why it failed, as the standard page's card says it.
  String? error;

  /// A local image's file, for its thumbnail.
  String? thumbnailPath;
}

/// What the native chat page shows of the app's open chat, and how it looks.
class PlatformNativeChatPageState {
  PlatformNativeChatPageState({
    this.chatId,
    this.title,
    required this.model,
    required this.showsModel,
    required this.readOnly,
    required this.temporary,
    required this.hermes,
    required this.answering,
    required this.responding,
    required this.temporaryAction,
    required this.temporaryActionEnabled,
    required this.computer,
    required this.showsNewChat,
    required this.rightToLeft,
    this.languageTag,
    required this.pageColor,
    required this.pageTextColor,
    required this.draft,
    this.draftChatId,
    required this.draftRead,
    required this.draftRevision,
    required this.sendOnEnter,
    required this.regenerates,
    required this.deletes,
    this.inlineActions,
    this.readAloudMessageId,
    required this.readAloud,
    required this.readAloudUsable,
    required this.dictation,
    this.composerNotice,
    required this.composerNoticeRevision,
    this.composerNoticeAction,
    this.attachActions,
    required this.tray,
    this.pasteOwner,
  });

  /// The app's open chat, as the protocol's `chats.list` names it; null on
  /// a new chat.
  String? chatId;

  /// The chat's title; null when it has none yet.
  String? title;

  /// The model pill's label, as Flutter's top bar shows it.
  String model;

  /// Whether the top bar shows the model pill.
  bool showsModel;
  bool readOnly;
  bool temporary;

  /// A Hermes chat.
  bool hermes;

  /// An answer is streaming in the chat; [responding]: one is being written.
  bool answering;
  bool responding;

  /// The top bar's temporary switch, or Save Chat in its place, as Flutter's
  /// bar offers it; [temporaryActionEnabled] false while the switch cannot
  /// change the chat any more (its first message is being sent).
  PlatformNativeChatTemporaryAction temporaryAction;
  bool temporaryActionEnabled;

  /// The top bar offers Computer: the terminal has a desktop or a browser.
  bool computer;

  /// The top bar offers New Chat: there is a chat or a message to leave.
  bool showsNewChat;

  /// Flutter's layout direction.
  bool rightToLeft;

  /// The app's language, as a BCP 47 tag.
  String? languageTag;

  /// The page's and its text's colours (ARGB).
  int pageColor;
  int pageTextColor;

  /// What Flutter's composer holds for [draftChatId] (null: a new chat), the
  /// draft both composers share; Flutter's composer keeps it.
  String draft;
  String? draftChatId;

  /// What Flutter's composer knows of [draftChatId]'s draft: the page's field
  /// takes typing, and a refused message's text, only once it is read.
  PlatformNativeChatDraftRead draftRead;

  /// The last of the page's own draft edits ([PlatformNativeChatPageHandOff]
  /// `draft`, by its `revision`) Flutter has taken: the page shows [draft]
  /// only once Flutter has every edit it made.
  int draftRevision;

  /// Return on a hardware keyboard sends (the app's setting).
  bool sendOnEnter;

  /// Answers in this chat can be regenerated, and its questions edited:
  /// not a coding agent's chat.
  bool regenerates;

  /// Its messages can be deleted here: not a LibreChat chat's.
  bool deletes;

  /// Settings › Chats › Message Actions: the answer actions drawn inline,
  /// by id, in order; null for the automatic layout.
  List<String>? inlineActions;

  /// The answer the app reads aloud, by the id it reads it by, and how.
  String? readAloudMessageId;
  PlatformNativeChatReadAloud readAloud;

  /// The app's speech can read (or has not been asked to yet).
  bool readAloudUsable;

  /// The composer's dictation.
  PlatformNativeChatDictation dictation;

  /// What Flutter's composer would say in a passing notice, which it would draw
  /// under the page: the page says it once per [composerNoticeRevision].
  String? composerNotice;
  int composerNoticeRevision;

  /// What the composer's notice offers to do about it, as its button's
  /// label (Retry, Open Settings): pressed, it comes back as a
  /// `composerNoticeAction` hand-off with the notice's revision; null: none.
  String? composerNoticeAction;

  /// The composer's attach panel, as the standard page's plus lists it for
  /// the chat's backend and model; empty: plus is hidden; null: not listed
  /// yet (plus shows, with the last list the page had).
  List<PlatformKeyboardAttachmentActionConfig>? attachActions;

  /// The composer's tray: its files and context; [pasteOwner]: the attach
  /// generation a pasted image is taken for, null where none is taken.
  List<PlatformNativeChatTrayItem> tray;
  int? pasteOwner;
}

/// What the native chat page asks Flutter to do.
enum PlatformNativeChatPageHandOffKind {
  /// Open the sidebar, as the top bar's button does.
  sidebar,

  /// The page's sideways pan began: show the drawer to follow it.
  sidebarDrag,

  /// Show the model picker.
  pickModel,
  newChat,
  openSettings,

  /// Open Computer, as the top bar's button does: Flutter's page over the
  /// chat, which the native page leaves the screen to while it is up.
  openComputer,

  /// Open the chat `chatId` (a copy just made), as a tap in the sidebar does.
  openChat,

  /// Show Flutter's chat page for the same chat until the next chat opens.
  stepAside,

  /// The page's composer now holds `text` for the chat `chatId` (null: a
  /// new chat); `revision` counts the page's edits.
  draft,

  /// Step aside, then open the composer's attach menu, as its plus does.
  attach,

  /// Start dictation, as the composer's microphone does; the page stays and
  /// draws it.
  dictate,

  /// Stop dictating: the words so far stay in the draft.
  stopDictation,

  /// Stop dictating and put the draft back as it was before; the
  /// recording is discarded.
  cancelDictation,

  /// The page sends the draft of `chatId` as message `revision` and empties
  /// its field: the draft's saved recordings are noted, unless it is `queued`.
  sendStarted,

  /// The send `revision` was taken (`accepted`), or refused: taken, the
  /// recordings noted for it go, and a draft under what was sent is back.
  sendSettled,

  /// Run the attach panel's action `text` (an id), as the standard page's
  /// panel does: a picker the page presents (`presentPicker`), a switch, or
  /// one Flutter draws, which runs once the page has stepped aside.
  attachAction,

  /// Attach the files the page picked and copied (`paths`, shown as
  /// `names`), as the composer's own Files (or, with `images`, Photos and
  /// Camera) attaches its picks; `revision` is the picker's token.
  attachFiles,

  /// Take the tray item `text` (its key) out of the tray.
  removeAttachment,

  /// Read the answer `messageIds` names aloud (a grouped response's in
  /// order, its last the one the reading goes by), or the version `version`
  /// shown in its place, as its bar's Read aloud does; the page stays.
  readAloud,

  /// Stop reading aloud; the page stays.
  stopReadAloud,

  /// The person pressed the action the composer's notice `revision`
  /// offered ([PlatformNativeChatPageState.composerNoticeAction]).
  composerNoticeAction,

  /// Attach images pasted (`paths`, shown as `names`) for `revision`'s owner.
  pasteImages,

  /// Start a voice call; its screen is Flutter's page's, which shows it.
  voiceCall,
}

class PlatformNativeChatPageHandOff {
  PlatformNativeChatPageHandOff({
    required this.kind,
    this.revision,
    this.text,
    this.chatId,
    this.anchorMessageId,
    this.anchorOffset,
    this.anchorFraction,
    this.anchorAtEnd,
    this.messageIds,
    this.version,
    this.accepted,
    this.queued,
  });

  PlatformNativeChatPageHandOffKind kind;
  int? revision;
  String? text;
  String? chatId;

  /// Where the person was reading when the page stepped aside, for Flutter's
  /// page to open the chat there: the top message on screen and how far its
  /// top stands below the list's top (negative: above). Null at the end.
  String? anchorMessageId;
  double? anchorOffset;

  /// Instead of [anchorOffset], when the list's top is inside a message: how
  /// far through its height (0 at its top), which the two pages draw apart.
  double? anchorFraction;

  /// The person was at the latest message: Flutter's page opens there too.
  bool? anchorAtEnd;

  /// The messages a `readAloud` reads.
  List<String>? messageIds;

  /// The answer's version a `readAloud` reads instead, as an index.
  int? version;

  /// Whether the send a `sendSettled` names was taken.
  bool? accepted;

  /// A `sendStarted` for the queue or a running turn: the recordings stay.
  bool? queued;

  /// The files an `attachFiles` or `pasteImages` attaches, and their names.
  List<String>? paths;
  List<String>? names;

  /// Whether an `attachFiles`' files are photos.
  bool? images;
}

/// A tool, filter or pipe whose personal settings the composer's Tool
/// settings offers, for the native chat page's own sheet. Never a value:
/// the sheet reads and saves them over the app's protocol host.
class PlatformNativeChatValveTarget {
  PlatformNativeChatValveTarget({
    required this.function,
    required this.id,
    required this.label,
  });

  /// A function (a filter, or the pipe behind the model); else a tool.
  bool function;
  String id;
  String label;
}

/// The native chat page, iOS only: a page that owns the screen over the live
/// Flutter view and shows the app's open chat. Flutter keeps its view in the
/// window and keeps drawing (a plain page while this one is up). Builds
/// without native screens answer `false` to `show` and ignore the rest.
/// Android registers no handler: every call fails with a channel error,
/// which Flutter takes as `false`.
@HostApi()
abstract class NativeChatPageHostApi {
  /// Presents the page, or keeps it presented and shows [state]. True when
  /// it is up or will be once nothing else is presented over Flutter; false
  /// when it cannot show.
  bool show(PlatformNativeChatPageState state);

  /// What the page shows changed while it is up.
  void update(PlatformNativeChatPageState state);

  /// Takes the page away: sliding out when [stepAside], at once otherwise.
  /// It goes once nothing is presented over it any more.
  void dismiss(bool stepAside);

  /// How loud the dictation hears the person, 0 to 10, a few times a second.
  void dictationLevel(int level);

  /// Sends [text], what a dictation left in the draft, as Return would.
  void sendDictation(String text);

  /// Presents [picker] for the composer, which has checked that the chat takes
  /// it: what is picked comes back with [token], as an `attachFiles` hand-off's
  /// `revision` or through `attachWebPage`, and is taken only while its chat,
  /// account and model still show. [fileExtensions], for Files; null: any.
  void presentPicker(
    PlatformNativeChatPicker picker,
    List<String>? fileExtensions,
    int token,
  );

  /// Shows Tool settings for [targets] (what the composer lists for the
  /// chat's model, tools and filters) in the page's own sheet, over it.
  void presentToolSettings(List<PlatformNativeChatValveTarget> targets);

  /// Shows MCP Content (a Direct connection's MCP servers' prompts and
  /// resources) in the page's own sheet; what is inserted reaches the
  /// composer as the page's own draft edit.
  void presentMcpContent();
}

/// Why a web page was not read into the chat, in the app's words, and
/// whether asking again with another address can work: not once the chat,
/// account or model it was asked for has changed.
class PlatformNativeChatWebPageRefusal {
  PlatformNativeChatWebPageRefusal({required this.words, required this.retry});

  /// Empty: nothing to say (the chat page has gone).
  String words;
  bool retry;
}

@FlutterApi()
abstract class NativeChatPageFlutterApi {
  /// Asks Flutter to act; false when it did not.
  @async
  bool handOff(PlatformNativeChatPageHandOff request);

  /// The page has gone, or did not show after all.
  void gone();

  /// Reads the web page at [url] into the composer's context, as the
  /// standard page's Web Page does, for the address asked for with [token];
  /// null when it did, else why not.
  @async
  PlatformNativeChatWebPageRefusal? attachWebPage(String url, int token);
}

/// Android only. Writes images to the shared Pictures collection.
@HostApi()
abstract class ImageGalleryHostApi {
  bool canSaveImages();

  @async
  void saveImage(String path, String mimeType, String displayName);
}

/// Android only. The certificate authorities the user installed in Settings,
/// each as PEM text.
@HostApi()
abstract class UserCertificatesHostApi {
  /// Async so the host reads the store off its main thread.
  @async
  List<String> userCaCertificates();
}

@HostApi()
abstract class NativeSheetHostApi {
  void setTheme(PlatformNativeSheetTheme theme);
  @async
  bool presentProfileMenu(PlatformNativeProfileSheetConfig config);

  bool dismiss();
  /// Closes what holds nothing unsaved; whether the app is free, else [tell]s.
  @async bool uncover(String? tell);
  bool requestAppStoreReview();

  @async
  String? presentModelSelector(PlatformNativeSheetModelSelectorRequest request);

  void updateModelSelectorModels(
    String presentationId,
    List<PlatformNativeSheetModelOption> models,
  );

  void updateModelSelectorReasoningEffort(
    String presentationId,
    String value,
    List<String> options,
    bool allowsCustom,
  );

  /// Shows [controls] as the open selector's control rows again, as the
  /// account holds them (after a pick that could not be saved).
  void updateModelSelectorModelControls(
    String presentationId,
    List<PlatformNativeSheetModelControl> controls,
  );

  @async
  String? presentOptionsSelector(
    PlatformNativeSheetOptionsSelectorRequest request,
  );

  @async
  String? presentDatePicker(PlatformNativeSheetDatePickerRequest request);

  @async
  PlatformNativeSheetActionResult? presentTextEditor(
    PlatformNativeSheetTextEditorRequest request,
  );

  @async
  PlatformNativeSheetActionResult? presentResultSheet(
    PlatformNativeSheetResultRequest request,
  );

  bool applyDetailPatch(PlatformNativeSheetApplyDetailPatchRequest request);
  /// What the play buttons of the open list [itemId] show; [notice]: why none plays.
  void updateOptionSamples(String itemId, String? playingId, bool enabled, String stopLabel, String? notice);

  /// Closes the open page [detailId] of the native Settings sheet, going
  /// back to the page that opened it. Returns whether it was open.
  bool closeDetail(String detailId);

  /// Asks [request] over whatever is on screen, the Settings sheet and its
  /// pages included, without closing them. Answers the id of the action
  /// chosen, or null when nothing could be shown.
  @async
  String? presentAlert(PlatformNativeSheetAlertRequest request);

  /// Opens [request]'s page in a web view over Settings, for the user to
  /// sign in there. Each main-frame navigation is Dart's to allow
  /// ([NativeSheetFlutterApi.webSignInAllowsNavigation]); on each page Dart
  /// names ([NativeSheetFlutterApi.webSignInChecksPage]) the web view runs
  /// the request's check. Answers true once the check says the user is
  /// signed in, closing the web view; false when it is closed before.
  @async
  bool presentWebSignIn(PlatformWebSignInRequest request);
}

@FlutterApi()
abstract class NativeSheetFlutterApi {
  void onDismissed();
  void onLogoutRequested();
  void onControlChanged(PlatformNativeSheetControlChangedEvent event);
  void onQuestionShown(String id);
  void onDetailAppeared(PlatformNativeSheetDetailAppearedEvent event);

  /// Page [event]'s detail is gone: popped, or its sheet closed.
  void onDetailLeft(PlatformNativeSheetDetailAppearedEvent event);
  void onModelPinToggled(PlatformNativeSheetModelPinToggledEvent event);
  void onReasoningEffortChanged(
    PlatformNativeSheetReasoningEffortChangedEvent event,
  );
  void onModelControlChanged(PlatformNativeSheetModelControlChangedEvent event);
  void commitEditProfile(PlatformNativeEditProfileCommittedEvent event);

  /// Whether the open result sheet closes with [result]; else its rows say why.
  @async
  bool mayConfirmSheet(PlatformNativeSheetActionResult result);

  /// Whether sign-in [sessionId]'s main frame may load [url]; null ends it.
  @async
  bool? webSignInAllowsNavigation(String sessionId, String url);

  /// Whether sign-in [sessionId] should run its check on the loaded [url].
  @async
  bool webSignInChecksPage(String sessionId, String url);
}

@HostApi()
abstract class PccHostApi {
  @async
  PlatformPccStatus getStatus(PlatformAppleModel model);

  @async
  bool showQuotaIncreaseSuggestion();

  void start(PlatformPccCompletionRequest request);
  void cancel(String runId);
}

@FlutterApi()
abstract class PccFlutterApi {
  void onEvent(PlatformPccStreamEvent event);

  @async
  PlatformPccToolResult onToolCall(PlatformPccToolCall call);
}

/// One end-to-end-encrypted push subscription: a P-256 key pair and auth
/// secret kept by the platform (Keychain on iOS, Keystore-wrapped on Android),
/// for one Open WebUI account or Hermes connection. See docs/push/PROTOCOL.md.
class PlatformPushSubscription {
  PlatformPushSubscription({
    required this.sid,
    required this.scope,
    required this.p256dh,
    required this.auth,
    required this.createdAtMillis,
    this.endpoint,
    this.transport,
  });

  /// 16 random bytes, base64url. Names the key pair in every push.
  String sid;

  /// `owui:<accountId>` or `hermes:<connectionId>`.
  String scope;

  /// Uncompressed P-256 public key, base64url.
  String p256dh;

  /// 16-byte auth secret, base64url.
  String auth;
  int createdAtMillis;
  String? endpoint;
  PlatformPushTransport? transport;
}

class PlatformPushToken {
  PlatformPushToken({
    required this.transport,
    required this.token,
    required this.app,
    required this.env,
  });

  PlatformPushTransport transport;

  /// Hex APNs device token or FCM registration token.
  String token;

  /// Bundle id or application id the relay addresses.
  String app;

  /// `prod` or `dev` (the APNs sandbox).
  String env;
}

/// What the Notification Service Extension / Android receiver needs to show
/// a push without the Flutter engine. Mirrored into shared storage.
class PlatformPushConfig {
  PlatformPushConfig({
    required this.enabled,
    required this.sound,
    required this.enabledKinds,
    required this.disabledScopes,
    required this.scopeDisabledKinds,
    required this.scopeLabels,
    required this.showScopeLabel,
    required this.strings,
  });

  bool enabled;
  bool sound;

  /// `cp/1` kinds the user wants shown: reply, reply_failed, channel, cron, test.
  List<String> enabledKinds;
  List<String> disabledScopes;

  /// Kinds of [enabledKinds] that a scope itself has off, by scope.
  Map<String, List<String>> scopeDisabledKinds;

  /// Account or connection name per scope, shown as the subtitle.
  Map<String, String> scopeLabels;
  bool showScopeLabel;

  /// Localized strings keyed fallbackTitle, fallbackBody, replyTitle,
  /// replyFailedTitle, replyFailedBody, channelTitle, cronTitle, testTitle,
  /// testBody.
  Map<String, String> strings;
}

/// A decrypted push, handed to Dart while the app is in the foreground.
class PlatformPushMessage {
  PlatformPushMessage({required this.sid, required this.scope, required this.payloadJson});

  String sid;
  String scope;

  /// The `cp/1` plaintext.
  String payloadJson;
}

/// A tapped push notification.
class PlatformPushTap {
  PlatformPushTap({required this.scope, required this.payloadJson});

  String scope;

  /// The `cp/1` plaintext the notification was built from.
  String payloadJson;
}

@HostApi()
abstract class PushHostApi {
  List<PlatformPushTransport> availableTransports();

  @async
  bool requestPermission();

  /// The device token, registering first if needed; null without the transport.
  @async
  PlatformPushToken? currentToken(PlatformPushTransport transport);

  /// Generates a fresh key pair, auth secret and sid for [scope].
  PlatformPushSubscription createSubscription(String scope);
  List<PlatformPushSubscription> listSubscriptions();
  void setEndpoint(String sid, String endpoint, PlatformPushTransport transport);
  void deleteSubscription(String sid);
  void setConfig(PlatformPushConfig config);

  /// Records [dedupKey] as shown, false when already claimed. A push replaces [localNotificationId], or
  /// alerts for it: before [alertsAtMillis], or whenever it was claimed only once (not yet with the system).
  bool claimNotification(String dedupKey, String? localNotificationId, int? alertsAtMillis);
  /// Gives back the app's claim under [localNotificationId]: it never alerted.
  void releaseNotification(String dedupKey, String localNotificationId);

  /// Removes delivered notifications of [scope], or of the thread it names.
  void cancelScope(String scope);
  /// The thread (iOS) or group (Android) of each one shown now, by its id.
  @async
  Map<String, String> deliveredNotifications();
  /// When the server built each reply push among them (Unix seconds), by its id.
  @async Map<String, int> deliveredReplyTimes();
  /// Removes those [deliveredNotifications] named [ids], and no other.
  void cancelDelivered(List<String> ids);
  /// The push notification that launched the app, once.
  PlatformPushTap? takeLaunchTap();

  /// Test nonces the extension or receiver decrypted for [sid] since last call.
  List<String> takeVerifiedNonces(String sid);

  /// Installed UnifiedPush distributors (package names). Android only.
  List<String> unifiedPushDistributors();

  /// Registers [sid] with [distributor] and answers its endpoint, or null when
  /// the distributor refuses or does not answer in time.
  @async
  String? registerUnifiedPush(String sid, String distributor);
  void unregisterUnifiedPush(String sid);

  /// Stops using [transport] until a token is asked for again: Android turns
  /// FCM's auto-init off, deletes the token and stops starting Firebase at
  /// launch; iOS unregisters from APNs.
  void releaseTransport(PlatformPushTransport transport);
}

@FlutterApi()
abstract class PushFlutterApi {
  void onToken(PlatformPushToken token);
  void onForegroundPush(PlatformPushMessage message);
  void onTap(PlatformPushTap tap);
  void onTestReceived(String sid, String nonce);

  /// The push service dropped [sid] (UnifiedPush unregistered it).
  void onUnregistered(String sid);
  void onUnifiedPushEndpoint(String sid, String endpoint);
}

/// How a system-browser sign-in ended.
enum PlatformBrowserAuthOutcome { success, cancelled, unavailable, failed }

/// A sign-in page to open in the system browser, and the redirect that ends
/// it. The redirect is matched exactly: scheme, host (empty when the redirect
/// has none, as `com.googleusercontent.apps.<id>:/oauth2redirect` does), path.
class PlatformBrowserAuthRequest {
  PlatformBrowserAuthRequest({
    required this.authorizationUrl,
    required this.callbackScheme,
    required this.callbackHost,
    required this.callbackPath,
    required this.preferEphemeralSession,
  });

  String authorizationUrl;
  String callbackScheme;
  String callbackHost;
  String callbackPath;

  /// Asks the browser not to share cookies with its other sessions.
  bool preferEphemeralSession;
}

class PlatformBrowserAuthResult {
  PlatformBrowserAuthResult({
    required this.outcome,
    this.callbackUrl,
    this.errorCode,
    this.channel,
  });

  PlatformBrowserAuthOutcome outcome;

  /// The redirect the browser ended on, for [PlatformBrowserAuthOutcome.success].
  String? callbackUrl;

  /// Why the sign-in did not finish: `presentation_failed`, `no_browser`,
  /// `start_failed`, `unexpected_callback`, `auth_tab_required`,
  /// `superseded` or `invalid_request`.
  String? errorCode;

  /// The browser surface used: `web_authentication_session` (iOS),
  /// `auth_tab`, `custom_tabs` or `external_browser` (Android).
  String? channel;
}

/// iOS and Android. Runs a sign-in page in the system browser, where
/// passkeys and security keys work, and returns the redirect it ends on.
/// The host ends every sign-in with a [PlatformBrowserAuthResult]; only a
/// failure of the channel itself throws, as a `PlatformException`.
@HostApi()
abstract class BrowserAuthHostApi {
  /// Completes when the browser reaches the redirect, is dismissed, or
  /// fails. Starting another sign-in ends this one as `superseded`.
  @async
  PlatformBrowserAuthResult authenticate(PlatformBrowserAuthRequest request);

  /// Ends the sign-in in progress as cancelled, if any.
  void cancel();
}
