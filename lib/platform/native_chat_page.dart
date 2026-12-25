import 'dart:async';

import 'package:conduit_core/database/models/chat_transcript_window.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show
        AnimationStatus,
        NavigatorObserver,
        Page,
        Route,
        RouteInformation,
        TransitionRoute;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart' show GoRouter;

import 'conduit_platform_apis.g.dart';
import 'native_drawer.dart' show NativeDrawer, nativeDrawerChosenProvider;
import 'native_screens.dart' show routeChangeClosesNativeScreen;

/// Whether the native chat page shows over Flutter's: never in a release
/// build until it has a transcript, and only with the native chat list
/// ([chatList]), since Flutter's own sidebar would be drawn under the page,
/// out of reach.
bool nativeChatPageApplies({
  required bool release,
  required bool chatList,
  required bool chosen,
}) => !release && chatList && chosen;

/// Whether the chat page is the native one ([nativeChatPageApplies]): the
/// native chat list is chosen (an iPhone, a build with native screens, not
/// Hermes-only) and so is the page, in Labs.
final nativeChatPageChosenProvider = Provider<bool>(
  (ref) => nativeChatPageApplies(
    release: kReleaseMode,
    chatList: ref.watch(nativeDrawerChosenProvider),
    chosen: ref.watch(nativeScreenChosenProvider(chatPageScreen)),
  ),
);

/// Whether the router going to [route] opens a chat: a navigation by the
/// rule native screens close on ([routeChangeClosesNativeScreen]), to the
/// chat page. Every way into a chat ends with one (the sidebar, a
/// notification, an intent, the share sheet). The native chat page stays up
/// for it, showing the chat that opened, and comes back for it after a step
/// aside. Any other navigation leaves the chat page, and the native one goes.
bool routeChangeOpensChatPage(RouteInformation route) =>
    routeChangeClosesNativeScreen(route) && route.uri.path == Routes.chat;

/// Whether the native chat page or the native drawer is over Flutter's
/// page: what Flutter draws over its page, such as an in-app banner, goes
/// unseen under the page and half seen beside the drawer.
final flutterPageCoveredProvider = Provider<bool Function()>(
  (ref) =>
      () =>
          NativeChatPage.instance.covering.value ||
          NativeDrawer.instance.isOpen,
);

/// What Flutter does when the native chat page hands something off, given
/// by Flutter's chat page under it.
class NativeChatPageHandOffs {
  const NativeChatPageHandOffs({
    required this.openSidebar,
    required this.dragSidebar,
    required this.pickModel,
    required this.newChat,
    required this.openSettings,
    required this.openComputer,
    required this.resolveChat,
    required this.openChat,
    required this.applyDraft,
    required this.openAttachments,
    required this.startDictation,
    required this.stopDictation,
    required this.cancelDictation,
    required this.sendStarted,
    required this.sendSettled,
    required this.runAttachAction,
    required this.attachFiles,
    required this.pasteImages,
    required this.removeAttachment,
    required this.attachWebPage,
    required this.readAloud,
    required this.stopReadAloud,
    required this.startVoiceCall,
    required this.keepReadingPosition,
    this.whereShown,
  });

  /// Opens the sidebar, as the top bar's button does.
  final void Function() openSidebar;

  /// Shows the native drawer to follow the page's own drag; false when it
  /// cannot.
  final bool Function() dragSidebar;

  final void Function() pickModel;
  final void Function() newChat;
  final void Function() openSettings;

  /// Opens Computer, as the top bar's button does. What it opens is drawn
  /// over the chat route, which takes the page away while it is up.
  final void Function() openComputer;

  /// Finds the chat a copy the page made is, as the core's
  /// `resolveHandedBackChat` does: at once when listed, else after a wait.
  final FutureOr<Conversation?> Function(String chatId) resolveChat;

  /// Opens [chat], as a tap in the sidebar does.
  final Future<void> Function(Conversation chat) openChat;

  /// What Flutter shows, compared by `==`: a lookup that has to wait is
  /// dropped when this changed meanwhile, as `NativeScreens.present` does.
  final Object? Function()? whereShown;

  /// Puts [text], typed on the native page for the chat [chatId] (null: a
  /// new chat), into Flutter's composer, which keeps the draft; false when
  /// the composer holds another chat's draft by now.
  final bool Function(String? chatId, String text) applyDraft;

  /// Opens the composer's attach menu, as its plus does.
  final void Function() openAttachments;

  /// Starts dictation, as the composer's microphone does, without
  /// focusing Flutter's field: the page draws it.
  final void Function() startDictation;

  /// Stops dictating; the words so far stay.
  final void Function() stopDictation;

  /// Stops dictating and puts the draft back as it was before; the
  /// recording goes.
  final void Function() cancelDictation;

  /// The page is about to send the draft as its send [send].
  final void Function(int send, String? chatId, {required bool queued})
  sendStarted;

  /// The page's send [send] was taken ([accepted]) or refused.
  final void Function(int send, bool accepted) sendSettled;

  /// Runs the attach panel's action [id], as the standard page's panel
  /// does.
  final void Function(String id) runAttachAction;

  /// Attaches the files the page's pickers picked and copied ([paths],
  /// shown as [names]; photos when [images]) for the picker [token].
  final void Function(
    List<String> paths,
    List<String> names,
    bool images,
    int token,
  )
  attachFiles;

  /// Attaches the images pasted into the page's field and copied ([paths],
  /// shown as [names]) in the attach generation [owner], as photos picked
  /// while it still shows.
  final void Function(List<String> paths, List<String> names, int owner)
  pasteImages;

  /// Takes the tray item [key] out of the composer's tray.
  final void Function(String key) removeAttachment;

  /// Reads the web page at [url] into the composer's context, for the
  /// picker [token]; null when it did, else why not.
  final Future<PlatformNativeChatWebPageRefusal?> Function(
    String url,
    int token,
  )
  attachWebPage;

  /// Reads the answer [messageIds] names aloud (a grouped response's in
  /// order), or the [version] shown in its place, as its footer's Read aloud
  /// does; false when there is nothing to read.
  final bool Function(List<String> messageIds, int? version) readAloud;

  /// Stops reading aloud.
  final void Function() stopReadAloud;

  /// Starts a voice call, as the composer's round button does: once it is
  /// up, Flutter's page, which shows it, is needed.
  final void Function() startVoiceCall;

  /// Opens Flutter's transcript at [anchor] once it shows again; at the
  /// latest message when it is null.
  final void Function(ChatScrollAnchor? anchor) keepReadingPosition;
}

/// The native chat page over the live Flutter view
/// (`NativeChatPageHostApi`): a page that owns the screen and shows the
/// app's open chat, while Flutter's chat page under it draws a plain page
/// ([covering]).
///
/// It is up while it is chosen, Flutter's chat page is the one on screen
/// (the router's top-most page, with its tickers on), and the person has not
/// stepped aside to Flutter's page since the last chat opened.
class NativeChatPage implements NativeChatPageFlutterApi {
  NativeChatPage({NativeChatPageHostApi? api})
    : api = api ?? NativeChatPageHostApi();

  static final NativeChatPage instance = NativeChatPage();

  final NativeChatPageHostApi api;

  /// Set by Flutter's chat page while it is built.
  NativeChatPageHandOffs? handOffs;

  /// Whether Flutter's chat page should draw a plain page: from the request
  /// to show the native one until iOS says it has gone.
  final ValueNotifier<bool> covering = ValueNotifier(false);

  bool _chosen = false;
  bool _visible = false;
  bool _onChatRoute = true;
  bool _aside = false;

  /// What Flutter's chat page says the page shows; the draft is merged in
  /// as it is sent ([_current]).
  PlatformNativeChatPageState? _state;

  /// The draft both composers share: what Flutter's composer holds, for
  /// the chat it holds it for, and the last of the page's own edits it took.
  String _draft = '';
  String? _draftChatId;

  /// What the composer knows of [_draftChatId]'s draft: unknown until it
  /// tells the chat shown, and again once another chat shows that it has
  /// not told (its saved draft is being read).
  PlatformNativeChatDraftRead _draftRead = PlatformNativeChatDraftRead.unknown;
  int _draftRevision = 0;

  /// The composer's dictation, and the last passing notice it would have
  /// shown under the page (each counted, so the page says it once).
  PlatformNativeChatDictation _dictation = PlatformNativeChatDictation.idle;
  String? _notice;
  int _noticeRevision = 0;

  /// What each notice offers to do about it, by its revision: its button's
  /// label, and what the button does (Retry, Open Settings). An alert stays
  /// up, or waits its turn, after a later notice comes, so each keeps its
  /// own until pressed, the page goes, or [keptNoticeActions] later ones
  /// push it out.
  final Map<int, ({String label, void Function() run})> _noticeActions = {};

  /// How many notices' actions are kept: few notices offer one (a draft
  /// read or save that failed, dictation refused), and the page says one
  /// notice at a time.
  static const keptNoticeActions = 4;

  /// The composer's attach panel (null until the composer has listed it;
  /// kept across pages and chats until it lists it again) and tray.
  List<PlatformKeyboardAttachmentActionConfig>? _attachActions;
  List<PlatformNativeChatTrayItem> _tray = const [];

  /// The dictation's level: the last sent, and the latest waiting for the
  /// next slot.
  int? _levelSent;
  int? _levelWaiting;
  Timer? _levelSlot;
  static const _levelInterval = Duration(milliseconds: 50);

  /// What a dictation left to be sent ([sendDictation]), until the page has
  /// heard that it is over.
  String? Function()? _dictated;

  /// What iOS has the page show: shown with it, or an update it answered.
  PlatformNativeChatPageState? _told;

  /// An update on its way to iOS, not answered yet.
  PlatformNativeChatPageState? _sending;

  _Phase _phase = _Phase.idle;

  /// The composer's plus or microphone to press once the page has gone,
  /// and whose composer that is.
  ({void Function(NativeChatPageHandOffs) press, NativeChatPageHandOffs owner})?
  _pendingComposer;

  /// Flutter's page said it was needed while the page was on its way: it
  /// steps aside once it is up.
  bool _neededOnTheWay = false;

  bool _syncScheduled = false;

  GoRouter? _router;
  RouteInformation? _route;

  /// Listens for what the page asks.
  void attach() => NativeChatPageFlutterApi.setUp(this);

  /// The person's choice ([nativeChatPageChosenProvider]). Turning it off
  /// takes the page away at once and forgets a step aside.
  void choose(bool chosen) {
    if (_chosen == chosen) return;
    _chosen = chosen;
    if (!chosen) _aside = false;
    _scheduleSync();
  }

  /// Whether Flutter's chat page is on screen in the phone layout: its
  /// tickers on (not under a page pushed onto it, not in a branch not
  /// shown).
  void pageVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    _scheduleSync();
  }

  /// What the page shows of the open chat, as Flutter's chat page works it
  /// out each time it builds.
  ///
  /// The same state again still syncs while iOS lacks it: an update that
  /// failed is sent again the next time the chat page builds.
  void show(PlatformNativeChatPageState state) {
    if (state == _state &&
        (_phase != _Phase.showing ||
            _current == _told ||
            _current == _sending)) {
      return;
    }
    if (state.chatId != _state?.chatId && state.chatId != _draftChatId) {
      _draftRead = PlatformNativeChatDraftRead.unknown;
    }
    _state = state;
    _scheduleSync();
  }

  /// What Flutter's composer holds now, for the chat [chatId] (null: a new
  /// chat), changed by anything but the page: a chat's draft loaded, a
  /// prefill, a dictation, its own send. [read] is false when the chat's
  /// saved draft could not be read: the field is the person's own.
  void composerDraft(String? chatId, String text, {bool read = true}) {
    final known = read
        ? PlatformNativeChatDraftRead.read
        : PlatformNativeChatDraftRead.unread;
    if (text == _draft && chatId == _draftChatId && known == _draftRead) {
      return;
    }
    _draft = text;
    _draftChatId = chatId;
    _draftRead = known;
    _scheduleSync();
  }

  /// The composer's dictation changed.
  void composerDictation(PlatformNativeChatDictation dictation) {
    if (dictation == _dictation) return;
    _dictation = dictation;
    _scheduleSync();
  }

  /// The composer's attach panel and tray changed (or not: the same again
  /// sends nothing). Null [actions]: the composer cannot tell yet, and the
  /// last list stays; null [tray]: unchanged.
  void composerAttach(
    List<PlatformKeyboardAttachmentActionConfig>? actions,
    List<PlatformNativeChatTrayItem>? tray,
  ) {
    final listed = actions ?? _attachActions;
    final held = tray ?? _tray;
    if (listEquals(listed, _attachActions) && listEquals(held, _tray)) return;
    _attachActions = listed;
    _tray = held;
    _scheduleSync();
  }

  /// Has the page present [picker] for the composer, while it is up; what
  /// it picks comes back with [token].
  void presentPicker(
    PlatformNativeChatPicker picker,
    List<String>? extensions,
    int token,
  ) {
    if (_phase != _Phase.showing) return;
    unawaited(
      api.presentPicker(picker, extensions, token).catchError((
        Object error,
        StackTrace stack,
      ) {
        _logFailure('present-picker', error, stack);
      }),
    );
  }

  /// Has the page show Tool settings for [targets] in its own sheet, while
  /// it is up.
  void presentToolSettings(List<PlatformNativeChatValveTarget> targets) {
    if (_phase != _Phase.showing || targets.isEmpty) return;
    unawaited(
      api.presentToolSettings(targets).catchError((
        Object error,
        StackTrace stack,
      ) {
        _logFailure('present-tool-settings', error, stack);
      }),
    );
  }

  /// Has the page show MCP Content in its own sheet, while it is up.
  void presentMcpContent() {
    if (_phase != _Phase.showing) return;
    unawaited(
      api.presentMcpContent().catchError((Object error, StackTrace stack) {
        _logFailure('present-mcp-content', error, stack);
      }),
    );
  }

  /// A passing notice the composer would show, said on the page instead,
  /// with what it offers to do about it ([action] labels the button that
  /// runs [onAction]).
  void composerNotice(
    String message, {
    String? action,
    void Function()? onAction,
  }) {
    _notice = message;
    _noticeRevision++;
    if (action != null && onAction != null) {
      _noticeActions[_noticeRevision] = (label: action, run: onAction);
      _noticeActions.removeWhere(
        (revision, _) => revision <= _noticeRevision - keptNoticeActions,
      );
    }
    _scheduleSync();
  }

  /// Has the page send [words], what a dictation left in the draft, as Return
  /// would, while it is up. They are asked for once the page has heard that the
  /// dictation is over, and shows what Flutter shows: null, and nothing goes out,
  /// when they are not to be sent any more.
  void sendDictation(String? Function() words) {
    if (_phase != _Phase.showing) return;
    _dictated = words;
    _scheduleSync();
  }

  void _sendDictated() {
    final words = _dictated;
    if (words == null || _dictation != PlatformNativeChatDictation.idle) return;
    _dictated = null;
    final text = words();
    if (text == null) return;
    unawaited(
      api.sendDictation(text).catchError((Object error, StackTrace stack) {
        _logFailure('send-dictation', error, stack);
      }),
    );
  }

  /// How loud the dictation hears the person, 0 to 10: to the page while it
  /// is up, a changed level at most every [_levelInterval].
  void dictationLevel(int level) {
    if (_phase != _Phase.showing) return;
    if (_levelSlot != null) {
      _levelWaiting = level;
      return;
    }
    if (level == _levelSent) return;
    _levelSent = level;
    unawaited(
      api.dictationLevel(level).catchError((Object error, StackTrace stack) {
        _logFailure('dictation-level', error, stack);
      }),
    );
    _levelSlot = Timer(_levelInterval, () {
      _levelSlot = null;
      final waiting = _levelWaiting;
      _levelWaiting = null;
      if (waiting != null) dictationLevel(waiting);
    });
  }

  /// [_state] with the shared draft.
  PlatformNativeChatPageState? get _current {
    final state = _state;
    if (state == null) return null;
    return PlatformNativeChatPageState(
      chatId: state.chatId,
      title: state.title,
      model: state.model,
      showsModel: state.showsModel,
      readOnly: state.readOnly,
      temporary: state.temporary,
      hermes: state.hermes,
      answering: state.answering,
      responding: state.responding,
      temporaryAction: state.temporaryAction,
      temporaryActionEnabled: state.temporaryActionEnabled,
      computer: state.computer,
      showsNewChat: state.showsNewChat,
      rightToLeft: state.rightToLeft,
      languageTag: state.languageTag,
      pageColor: state.pageColor,
      pageTextColor: state.pageTextColor,
      draft: _draft,
      draftChatId: _draftChatId,
      draftRead: _draftRead,
      draftRevision: _draftRevision,
      sendOnEnter: state.sendOnEnter,
      regenerates: state.regenerates,
      deletes: state.deletes,
      inlineActions: state.inlineActions,
      readAloudMessageId: state.readAloudMessageId,
      readAloud: state.readAloud,
      readAloudUsable: state.readAloudUsable,
      dictation: _dictation,
      composerNotice: _notice,
      composerNoticeRevision: _noticeRevision,
      composerNoticeAction: _noticeActions[_noticeRevision]?.label,
      attachActions: _attachActions,
      tray: _tray,
      pasteOwner: state.pasteOwner,
    );
  }

  /// Flutter's chat page holds something only it can show: a prompt or an
  /// approval waiting in its composer, or files in its tray. The page steps
  /// aside so the person sees it.
  ///
  /// Said from Flutter's page's build: the page acts once the frame is done.
  void flutterPageNeeded() {
    scheduleMicrotask(() {
      if (_phase == _Phase.presenting) _neededOnTheWay = true;
      if (_aside || _phase != _Phase.showing) return;
      DebugLogger.log('step-aside-needed', scope: 'platform/native-chat-page');
      _stepAside();
    });
  }

  /// Follows [router]: the top-most page (a page pushed through the router
  /// included, which the delegate reports, pops too), and the chats opened.
  void followRouter(GoRouter router) {
    _router?.routerDelegate.removeListener(_stackChanged);
    _router?.routeInformationProvider.removeListener(_routeChanged);
    _router = router;
    _route = router.routeInformationProvider.value;
    router.routerDelegate.addListener(_stackChanged);
    router.routeInformationProvider.addListener(_routeChanged);
    _stackChanged();
  }

  void _stackChanged() {
    final router = _router;
    if (router == null) return;
    final configuration = router.routerDelegate.currentConfiguration;
    final onChat =
        configuration.isNotEmpty && router.state.matchedLocation == Routes.chat;
    if (onChat == _onChatRoute) return;
    _onChatRoute = onChat;
    _scheduleSync();
  }

  void _routeChanged() {
    final routes = _router?.routeInformationProvider;
    if (routes == null) return;
    // The router also notifies when it only refreshes, with the same value.
    final navigated = !identical(routes.value, _route);
    _route = routes.value;
    if (!navigated || !routeChangeOpensChatPage(routes.value)) return;
    if (_aside) {
      _aside = false;
      _scheduleSync();
    }
  }

  bool get _wanted =>
      _chosen &&
      _visible &&
      _onChatRoute &&
      !_aside &&
      _state != null &&
      !_flutterOver;

  /// What Flutter shows over its chat page by itself, per navigator.
  final Map<String, _OverChatPage> _over = {};

  bool get _flutterOver => _over.values.any((over) => over.routes.isNotEmpty);

  /// Watches the navigator [name] that Flutter's chat page sits in for what
  /// Flutter shows over the page by itself: a sheet, a dialog, or a page
  /// pushed without the router (one a native sheet's row hands off, say).
  /// The router does not move for those, and the page would hide them, so
  /// it goes while one is up and comes back once the last has slid out. A
  /// new watch of the same navigator replaces the last.
  NavigatorObserver watchNavigator(String name) =>
      _over[name] = _OverChatPage(_scheduleSync);

  /// Changes reach iOS once the frame that made them is done: Flutter's chat
  /// page reports from its build, and [covering] rebuilds it.
  void _scheduleSync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    scheduleMicrotask(() {
      _syncScheduled = false;
      _sync();
    });
  }

  void _sync() {
    final state = _current;
    switch (_phase) {
      case _Phase.idle:
        if (_wanted) unawaited(_present(state!));
      case _Phase.showing:
        if (!_wanted) {
          _leave(stepAside: false);
        } else if (state != _told && state != _sending) {
          unawaited(_update(state!));
        } else if (state == _told && _sending == null) {
          _sendDictated();
        }
      case _Phase.presenting || _Phase.leaving:
        // Settles once iOS answers; then this runs again.
        break;
    }
  }

  Future<void> _update(PlatformNativeChatPageState state) async {
    _sending = state;
    try {
      await api.update(state);
    } on Object catch (error, stackTrace) {
      _logFailure('update', error, stackTrace);
      if (identical(_sending, state)) _sending = null;
      _dictated = null;
      return;
    }
    if (!identical(_sending, state)) return;
    _sending = null;
    _told = state;
    // What the chat page wants may have changed back meanwhile to what iOS
    // had before, which was not sent then: it is now. A failed update is
    // not sent again from here, only when the chat page next builds.
    if (_phase == _Phase.showing) _sync();
  }

  Future<void> _present(PlatformNativeChatPageState state) async {
    _phase = _Phase.presenting;
    _told = state;
    _neededOnTheWay = false;
    covering.value = true;
    var shown = false;
    try {
      shown = await api.show(state);
    } on Object catch (error, stackTrace) {
      _logFailure('show', error, stackTrace);
    }
    if (_phase != _Phase.presenting) return;
    if (!shown) {
      // Flutter's page draws the chat; the next change asks again.
      _phase = _Phase.idle;
      _told = null;
      covering.value = false;
      return;
    }
    _phase = _Phase.showing;
    if (_neededOnTheWay) {
      _neededOnTheWay = false;
      DebugLogger.log('step-aside-needed', scope: 'platform/native-chat-page');
      _stepAside();
      return;
    }
    _sync();
  }

  void _stepAside() {
    _aside = true;
    if (_phase == _Phase.showing) _leave(stepAside: true);
  }

  void _leave({required bool stepAside}) {
    _phase = _Phase.leaving;
    _dictated = null;
    unawaited(
      api.dismiss(stepAside).catchError((Object error, StackTrace stack) {
        _logFailure('dismiss', error, stack);
      }),
    );
  }

  @override
  void gone() {
    _phase = _Phase.idle;
    _told = null;
    _sending = null;
    _dictated = null;
    // The next page shown counts its edits from the start, and has nothing
    // to say yet.
    _draftRevision = 0;
    _notice = null;
    _noticeActions.clear();
    _levelSlot?.cancel();
    _levelSlot = null;
    _levelSent = null;
    _levelWaiting = null;
    covering.value = false;
    final composer = _pendingComposer;
    _pendingComposer = null;
    if (composer != null && identical(handOffs, composer.owner)) {
      composer.press(composer.owner);
    }
    // Gone by itself (its window went) while still wanted: ask again.
    _scheduleSync();
  }

  /// Opens a copy the page made. One whose lookup had to wait is dropped
  /// when the person picked another chat or went elsewhere meanwhile, and
  /// that stays.
  Future<void> _openHandedChat(
    NativeChatPageHandOffs handOffs,
    String chatId,
  ) async {
    final shownAsked = handOffs.whereShown?.call();
    final resolving = handOffs.resolveChat(chatId);
    final Conversation? chat;
    if (resolving is Future<Conversation?>) {
      chat = await resolving;
      if (handOffs.whereShown?.call() != shownAsked) return;
    } else {
      chat = resolving;
    }
    if (chat != null) await handOffs.openChat(chat);
  }

  @override
  Future<bool> handOff(PlatformNativeChatPageHandOff request) async {
    final handOffs = this.handOffs;
    if (handOffs == null) {
      DebugLogger.warning(
        'hand-off-unhandled',
        scope: 'platform/native-chat-page',
        data: {'kind': request.kind.name},
      );
      return false;
    }
    try {
      if (request.anchorAtEnd ?? false) {
        handOffs.keepReadingPosition(null);
      } else if (request.anchorMessageId case final messageId?) {
        handOffs.keepReadingPosition(
          ChatScrollAnchor(
            messageId: messageId,
            offsetWithinMessage: request.anchorOffset ?? 0,
            fractionWithinMessage: request.anchorFraction,
          ),
        );
      }
      switch (request.kind) {
        case PlatformNativeChatPageHandOffKind.sidebar:
          handOffs.openSidebar();
        case PlatformNativeChatPageHandOffKind.sidebarDrag:
          return handOffs.dragSidebar();
        case PlatformNativeChatPageHandOffKind.pickModel:
          handOffs.pickModel();
        case PlatformNativeChatPageHandOffKind.newChat:
          handOffs.newChat();
        case PlatformNativeChatPageHandOffKind.openSettings:
          handOffs.openSettings();
        // It draws over the chat route, which the page leaves to while it is
        // up and comes back to after (`watchNavigator`): no step aside.
        case PlatformNativeChatPageHandOffKind.openComputer:
          handOffs.openComputer();
        case PlatformNativeChatPageHandOffKind.openChat:
          final chatId = request.chatId;
          if (chatId == null || chatId.isEmpty) return false;
          unawaited(_openHandedChat(handOffs, chatId));
        case PlatformNativeChatPageHandOffKind.stepAside:
          _stepAside();
        case PlatformNativeChatPageHandOffKind.draft:
          final text = request.text ?? '';
          final applied = handOffs.applyDraft(request.chatId, text);
          if (applied) {
            _draft = text;
            _draftChatId = request.chatId;
          }
          // Taken either way: the page shows what the composer holds once
          // the composer has seen every edit it made.
          _draftRevision = request.revision ?? _draftRevision;
          _scheduleSync();
          return applied;
        case PlatformNativeChatPageHandOffKind.attach:
          _pressAfterLeaving(handOffs, (owner) => owner.openAttachments());
        // Dictation runs in Flutter's composer under the page, which draws
        // it from what the composer tells.
        case PlatformNativeChatPageHandOffKind.dictate:
          handOffs.startDictation();
        case PlatformNativeChatPageHandOffKind.stopDictation:
          handOffs.stopDictation();
        case PlatformNativeChatPageHandOffKind.cancelDictation:
          handOffs.cancelDictation();
        case PlatformNativeChatPageHandOffKind.sendStarted:
          final send = request.revision;
          if (send == null) return false;
          handOffs.sendStarted(
            send,
            request.chatId,
            queued: request.queued ?? false,
          );
        case PlatformNativeChatPageHandOffKind.sendSettled:
          final send = request.revision;
          if (send == null) return false;
          handOffs.sendSettled(send, request.accepted ?? false);
        case PlatformNativeChatPageHandOffKind.attachAction:
          final id = request.text;
          if (id == null || id.isEmpty) return false;
          handOffs.runAttachAction(id);
        case PlatformNativeChatPageHandOffKind.attachFiles:
          final paths = [...?request.paths];
          final names = [...?request.names];
          final token = request.revision;
          if (paths.isEmpty || paths.length != names.length || token == null) {
            return false;
          }
          handOffs.attachFiles(paths, names, request.images ?? false, token);
        case PlatformNativeChatPageHandOffKind.pasteImages:
          final paths = [...?request.paths];
          final names = [...?request.names];
          final owner = request.revision;
          if (paths.isEmpty || paths.length != names.length || owner == null) {
            return false;
          }
          handOffs.pasteImages(paths, names, owner);
        case PlatformNativeChatPageHandOffKind.removeAttachment:
          final key = request.text;
          if (key == null) return false;
          handOffs.removeAttachment(key);
        // The app's own speech reads; nothing of it is drawn under the page.
        case PlatformNativeChatPageHandOffKind.readAloud:
          final ids = [...?request.messageIds];
          if (ids.isEmpty) return false;
          return handOffs.readAloud(ids, request.version);
        case PlatformNativeChatPageHandOffKind.stopReadAloud:
          handOffs.stopReadAloud();
        case PlatformNativeChatPageHandOffKind.composerNoticeAction:
          // Each runs once: its alert's Retry, pressed.
          final action = _noticeActions.remove(request.revision);
          if (action == null) return false;
          action.run();
        // The page stays until the call is up (`flutterPageNeeded`); one that
        // cannot start is said on it.
        case PlatformNativeChatPageHandOffKind.voiceCall:
          handOffs.startVoiceCall();
      }
      return true;
    } on Object catch (error, stackTrace) {
      _logFailure('hand-off', error, stackTrace);
      return false;
    }
  }

  @override
  Future<PlatformNativeChatWebPageRefusal?> attachWebPage(
    String url,
    int token,
  ) async {
    final handOffs = this.handOffs;
    // The page says the app's error wording for a failure it is told.
    if (handOffs == null) throw StateError('no chat page');
    try {
      return await handOffs.attachWebPage(url, token);
    } on Object catch (error, stackTrace) {
      _logFailure('attach-web-page', error, stackTrace);
      rethrow;
    }
  }

  /// Steps aside, then presses the composer's [press]: what it opens is
  /// drawn in Flutter's view, which the page would hide.
  void _pressAfterLeaving(
    NativeChatPageHandOffs owner,
    void Function(NativeChatPageHandOffs) press,
  ) {
    if (_phase == _Phase.idle) {
      press(owner);
      return;
    }
    _pendingComposer = (press: press, owner: owner);
    _stepAside();
  }

  void _logFailure(String event, Object error, StackTrace stackTrace) {
    DebugLogger.error(
      '$event-failed',
      scope: 'platform/native-chat-page',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

enum _Phase {
  idle,

  /// Asked iOS to show it; waiting for the answer.
  presenting,

  /// Up, or waiting in iOS for a pushed native screen to go.
  showing,

  /// Asked iOS to take it away; waiting for it to say it has gone.
  leaving,
}

/// The routes a navigator shows that the router did not push.
class _OverChatPage extends NavigatorObserver {
  _OverChatPage(this._changed);

  final VoidCallback _changed;
  final Set<Route<dynamic>> routes = {};

  void _add(Route<dynamic> route) {
    // The router's own pages: its stack, which the page follows already.
    if (route.settings is Page) return;
    if (routes.add(route)) _changed();
  }

  void _remove(Route<dynamic>? route) {
    if (route != null && routes.remove(route)) _changed();
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _add(route);

  /// The page comes back once [route] has slid out, not over it as it goes.
  void _popped(Route<dynamic> route) {
    final animation = route is TransitionRoute ? route.animation : null;
    if (animation == null || animation.isDismissed) return _remove(route);
    void outOfSight(AnimationStatus status) {
      if (!status.isDismissed) return;
      animation.removeStatusListener(outOfSight);
      _remove(route);
    }

    animation.addStatusListener(outOfSight);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _popped(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _remove(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    _remove(oldRoute);
    if (newRoute != null) _add(newRoute);
  }
}
