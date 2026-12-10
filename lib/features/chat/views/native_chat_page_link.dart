import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/models/personal_valves.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart'
    show kHermesFilesOnlyInHermesChatsMessage;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../../../l10n/app_localizations.dart';
import '../../../platform/conduit_platform_apis.g.dart';
import '../../../platform/native_chat_page.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart'
    show ConduitNativeToolbarMenuItem;

/// Flutter's chat page's side of the native chat page ([NativeChatPage]):
/// what the page tells it, and whether Flutter's page is covered by it.
///
/// Only a build with native screens makes one. Its owner gives the
/// hand-offs and rebuilds when [covered] changes.
class NativeChatPageLink {
  NativeChatPageLink({
    required NativeChatPageHandOffs Function(NativeChatPageLink link) handOffs,
    required VoidCallback onCoveredChanged,
    NativeChatPage? page,
  }) : _page = page ?? NativeChatPage.instance,
       _onCoveredChanged = onCoveredChanged {
    _handOffs = handOffs(this);
    _page
      ..handOffs = _handOffs
      ..covering.addListener(_onCoveredChanged);
  }

  final NativeChatPage _page;
  final VoidCallback _onCoveredChanged;
  late final NativeChatPageHandOffs _handOffs;

  /// The More menu as the top bar last listed it, and the chat it was
  /// listed for. The bar may list it more than once a build (a narrow bar
  /// tries a compact one); the last listing is the one it shows.
  List<ConduitNativeToolbarMenuItem> _listed = const [];
  String? _listedChatId;

  /// The menu the page was last told, under [_moreRevision].
  List<ConduitNativeToolbarMenuItem> _more = const [];
  String? _moreChatId;
  int _moreRevision = 0;

  bool get _owns => identical(_page.handOffs, _handOffs);

  /// Flutter's chat composer under the page, while it is built.
  NativeComposerPort? composer;

  /// What Flutter's composer holds now, for the chat [chatId] (null: a new
  /// chat), changed by anything but the page.
  ///
  /// A draft with a model or a skill picked into it is the standard
  /// composer's: the page mirrors text only, and an edit or a send from it
  /// would lose what was picked.
  void composerDraft(String? chatId, String text, {bool read = true}) {
    if (!_owns) return;
    _page.composerDraft(chatId, text, read: read);
    if (composer?.holdsMentions ?? false) _page.flutterPageNeeded();
  }

  /// The composer's dictation, for the page to draw.
  void composerDictation(PlatformNativeChatDictation dictation) {
    if (_owns) _page.composerDictation(dictation);
  }

  /// How loud the dictation hears the person, 0 to 10.
  void dictationLevel(int level) {
    if (_owns) _page.dictationLevel(level);
  }

  /// Says [message], a passing notice the composer would draw under the
  /// page, on the page, with a button labelled [action] that runs
  /// [onAction]; false when the page does not cover it (the composer shows
  /// it itself).
  bool composerNotice(
    String message, {
    String? action,
    void Function()? onAction,
  }) {
    if (!covered) return false;
    _page.composerNotice(message, action: action, onAction: onAction);
    return true;
  }

  /// Has the page present [picker] for the composer; what it picks comes
  /// back with [token].
  void presentPicker(
    PlatformNativeChatPicker picker,
    List<String>? extensions,
    int token,
  ) {
    if (covered) _page.presentPicker(picker, extensions, token);
  }

  /// Has the page show Tool settings for [targets] in its own sheet; false
  /// when the page does not cover the composer (it opens its own).
  bool presentToolSettings(List<PersonalValvesTarget> targets) {
    if (!covered) return false;
    _page.presentToolSettings([
      for (final target in targets)
        PlatformNativeChatValveTarget(
          function: target.kind == PersonalValvesTargetKind.function,
          id: target.id,
          label: target.label,
        ),
    ]);
    return true;
  }

  /// Has the page show MCP Content in its own sheet; false when the page
  /// does not cover the composer (it opens its own).
  bool presentMcpContent() {
    if (!covered) return false;
    _page.presentMcpContent();
    return true;
  }

  /// What the composer's plus and tray hold, as the cover over Flutter's
  /// page watches them through [ref] (its watches run while it covers;
  /// the composer's own are paused).
  void watchComposer(WidgetRef ref, {required String hermesFilesOnly}) {
    if (!_owns) return;
    _page.composerAttach(
      composer?.attachActions(ref.watch),
      nativeTrayItems(
        ref.watch(attachedFilesProvider),
        ref.watch(contextAttachmentsProvider),
        hermesFilesOnly: hermesFilesOnly,
      ),
    );
  }

  /// The attach panel as the composer lists it now, apart from the cover's
  /// watch: some entries follow the draft, which the cover does not hear.
  void composerActions(List<PlatformKeyboardAttachmentActionConfig>? actions) {
    if (_owns) _page.composerAttach(actions, null);
  }

  /// Whether Flutter's page draws a plain page under the native one.
  bool get covered => _owns && _page.covering.value;

  /// Whether Flutter's chat page is on screen in the phone layout.
  void pageVisible(bool visible) {
    if (_owns) _page.pageVisible(visible);
  }

  /// The top bar's More menu, as it lists it for the chat [chatId].
  void moreListed(List<ConduitNativeToolbarMenuItem> items, String? chatId) {
    _listed = items;
    _listedChatId = chatId;
  }

  /// Takes the bar's last listing as the menu the page is told. The
  /// revision changes only when its items or its chat do.
  void _settleMore() {
    final same =
        _listedChatId == _moreChatId &&
        _listed.length == _more.length &&
        [
          for (var i = 0; i < _listed.length; i++)
            _sameItem(_listed[i], _more[i]),
        ].every((same) => same);
    _more = _listed;
    _moreChatId = _listedChatId;
    if (!same) _moreRevision++;
  }

  static bool _sameItem(
    ConduitNativeToolbarMenuItem a,
    ConduitNativeToolbarMenuItem b,
  ) =>
      a.label == b.label &&
      a.iosSymbol == b.iosSymbol &&
      a.isDestructive == b.isDestructive &&
      a.enabled == b.enabled;

  /// Runs the item at [index] of the menu told with [revision], as the top
  /// bar would. The page runs an item only once it has slid away, and the
  /// bar may have listed another menu by then (another chat opened, or the
  /// chat changed): the item was picked from the old one, and does not run.
  void runMoreItem(int index, int revision) {
    if (revision != _moreRevision) return;
    if (index < 0 || index >= _more.length) return;
    final item = _more[index];
    if (item.enabled) item.onSelected();
  }

  /// Whether the page is chosen, and what it shows of the open chat when it
  /// is. Called from Flutter's page's build; the page acts after it.
  void update({required bool chosen, required NativeChatFacts? facts}) {
    if (!_owns) return;
    _page.choose(chosen);
    if (!chosen || facts == null) return;
    _settleMore();
    _page.show(
      PlatformNativeChatPageState(
        chatId: facts.chatId,
        title: facts.title,
        model: facts.model,
        showsModel: facts.showsModel,
        readOnly: facts.readOnly,
        temporary: facts.temporary,
        hermes: facts.hermes,
        answering: facts.answering,
        moreItems: [
          for (final item in _more)
            PlatformNativeChatPageMoreItem(
              label: item.label,
              symbol: item.iosSymbol,
              destructive: item.isDestructive,
              enabled: item.enabled,
            ),
        ],
        moreRevision: _moreRevision,
        rightToLeft: facts.rightToLeft,
        languageTag: facts.languageTag,
        pageColor: facts.pageColor,
        pageTextColor: facts.pageTextColor,
        // The draft is the composer's; the page merges it in.
        draft: '',
        // The page merges in what the composer knows of it.
        draftRead: PlatformNativeChatDraftRead.unknown,
        draftRevision: 0,
        sendOnEnter: facts.sendOnEnter,
        regenerates: facts.regenerates,
        deletes: facts.deletes,
        inlineActions: facts.inlineActions,
        readAloudMessageId: facts.readAloudMessageId,
        readAloud: facts.readAloud,
        readAloudUsable: facts.readAloudUsable,
        // The composer's; the page merges them in.
        dictation: PlatformNativeChatDictation.idle,
        composerNoticeRevision: 0,
        tray: const [],
      ),
    );
  }

  /// Flutter's page holds something only it can show (a prompt, files in
  /// its tray): the native page steps aside.
  void flutterPageNeeded() {
    if (covered) _page.flutterPageNeeded();
  }

  void dispose() {
    _page.covering.removeListener(_onCoveredChanged);
    if (_owns) {
      _page
        ..pageVisible(false)
        ..handOffs = null;
    }
  }
}

/// What Flutter's top bar works out that the native chat page shows.
final class NativeChatFacts {
  const NativeChatFacts({
    required this.chatId,
    required this.title,
    required this.model,
    required this.showsModel,
    required this.readOnly,
    required this.temporary,
    required this.hermes,
    required this.answering,
    required this.rightToLeft,
    required this.languageTag,
    required this.pageColor,
    required this.pageTextColor,
    required this.sendOnEnter,
    required this.regenerates,
    required this.deletes,
    required this.inlineActions,
    required this.readAloudMessageId,
    required this.readAloud,
    required this.readAloudUsable,
  });

  final String? chatId;
  final String? title;
  final String model;
  final bool showsModel;
  final bool readOnly;
  final bool temporary;
  final bool hermes;
  final bool answering;
  final bool rightToLeft;
  final String? languageTag;
  final int pageColor;
  final int pageTextColor;

  /// Return on a hardware keyboard sends.
  final bool sendOnEnter;

  /// Answers in the chat can be regenerated, and its questions edited (not
  /// a coding agent's chat).
  final bool regenerates;

  /// Its messages can be deleted here (not a LibreChat chat's).
  final bool deletes;

  /// The answer actions the person put inline, in order; null for the
  /// automatic layout.
  final List<String>? inlineActions;

  /// The answer the app reads aloud, and how.
  final String? readAloudMessageId;
  final PlatformNativeChatReadAloud readAloud;

  /// The app's speech can read (or has not been asked to yet).
  final bool readAloudUsable;
}

/// Flutter's chat composer as the native chat page reaches it: the draft
/// the two share, and the buttons the page's own hand over to.
abstract interface class NativeComposerPort {
  /// Puts [text], typed on the native page for the chat [chatId] (null: a
  /// new chat), in the composer, as if typed there; false when the composer
  /// holds another chat's draft by now.
  bool applyDraft(String? chatId, String text);

  /// Opens the attach menu, as the composer's plus does.
  void openAttachments();

  /// Starts dictation, as the composer's microphone does, without
  /// focusing the composer's field.
  void startDictation();

  /// Stops dictating; the words so far stay in the draft.
  void stopDictation();

  /// Stops dictating without keeping anything: the draft goes back to what
  /// it was, the recording is discarded, and no audio is sent. Done once
  /// the returned future is.
  Future<void> cancelDictation();

  /// The page is about to send the draft as its send [send]: the draft's
  /// saved recordings are noted for it.
  void sendStarted(int send);

  /// The page's send [send] was taken ([accepted]): the noted recordings
  /// are discarded, as the composer's own send discards them.
  void sendSettled(int send, bool accepted);

  /// Whether the draft has a model or a skill picked into it (`@`, `$`):
  /// more than its text, which is all the page mirrors.
  bool get holdsMentions;

  /// The attach panel as the standard page's plus lists it now, its
  /// providers read through [read]; null while it cannot tell (the composer
  /// is not ready yet, as while a chat loads).
  List<PlatformKeyboardAttachmentActionConfig>? attachActions(
    T Function<T>(ProviderListenable<T> provider) read,
  );

  /// Runs the attach panel's action [id], as the standard page's panel does.
  void runAttachAction(String id);
}

/// Flutter's chat page under the native one: a plain page of [color] while
/// [covered], with everything kept but not drawn, not focusable, unheard by
/// VoiceOver and with its tickers off. The tree is the same either way, so
/// nothing in it is rebuilt from scratch when the native page comes or goes.
///
/// Riverpod pauses the watches of everything under a ticker that is off, so
/// nothing the cover hides hears a prompt arrive. While covered, the cover
/// itself, above its ticker, asks [needsFlutter] whether Flutter's page
/// holds something only it can show, and if so tells [link].
class NativeChatPageCover extends ConsumerWidget {
  const NativeChatPageCover({
    super.key,
    required this.covered,
    required this.color,
    required this.child,
    this.link,
    this.needsFlutter,
  });

  final bool covered;
  final Color color;
  final Widget child;
  final NativeChatPageLink? link;
  final bool Function(WidgetRef ref)? needsFlutter;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (covered) {
      if (needsFlutter?.call(ref) ?? false) link?.flutterPageNeeded();
      link?.watchComposer(
        ref,
        hermesFilesOnly:
            AppLocalizations.of(context)?.hermesFilesOnlyInHermesChats ??
            kHermesFilesOnlyInHermesChatsMessage,
      );
    }
    return _cover();
  }

  Widget _cover() => ColoredBox(
    color: covered ? color : const Color(0x00000000),
    child: ExcludeFocus(
      excluding: covered,
      child: Offstage(
        offstage: covered,
        child: TickerMode(enabled: !covered, child: child),
      ),
    ),
  );
}

/// The composer's tray as the native page shows it: names, sizes and
/// states, a local image's file for its thumbnail, never contents. Upload
/// progress in tens, so a running upload changes the page a few times. A
/// failed file says what the standard page's card says ([hermesFilesOnly]
/// for the Hermes refusal).
List<PlatformNativeChatTrayItem> nativeTrayItems(
  List<FileUploadState> files,
  List<ChatContextAttachment> context, {
  required String hermesFilesOnly,
}) => [
  for (final file in files)
    PlatformNativeChatTrayItem(
      key: composerTrayFileKey(file),
      name: file.fileName,
      size: file.fileSize,
      image: file.isImage ?? false,
      context: false,
      status: switch (file.status) {
        FileUploadStatus.pending => PlatformNativeChatTrayStatus.pending,
        FileUploadStatus.uploading => PlatformNativeChatTrayStatus.uploading,
        // Ready only once a send can take it (`isSendableTrayFile`).
        FileUploadStatus.completed =>
          isSendableTrayFile(file)
              ? PlatformNativeChatTrayStatus.completed
              : PlatformNativeChatTrayStatus.pending,
        FileUploadStatus.failed => PlatformNativeChatTrayStatus.failed,
      },
      progress: file.status == FileUploadStatus.uploading
          ? (file.progress.clamp(0, 1) * 10).floor() * 10
          : null,
      error: file.status == FileUploadStatus.failed
          ? (file.error == kHermesFilesOnlyInHermesChatsMessage
                ? hermesFilesOnly
                : file.error?.trim().isNotEmpty == true
                ? file.error!.trim()
                : 'Upload failed')
          : null,
      thumbnailPath: (file.isImage ?? false) && !file.isRemote
          ? file.file.path
          : null,
    ),
  for (final attachment in context)
    PlatformNativeChatTrayItem(
      key: composerTrayContextKey(attachment),
      name: attachment.displayName,
      image: false,
      context: true,
      status: PlatformNativeChatTrayStatus.completed,
    ),
];
