import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:cupertino_native_better/cupertino_native_better.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../core/services/native_sheet_cover.dart';
import '../../../../platform/notice_time.dart';
import '../../../../platform/touch_exploration.dart';
import '../../../theme/color_tokens.dart';
import '../../../theme/theme_extensions.dart';
import '../../measure_size.dart';
import 'adaptive_glass_controls.dart';
import 'hint_lines.dart';
import 'platform_ui_capabilities.dart';
import 'placeholder_caret_gap.dart';
import 'popup_anchor.dart';
import 'ios_text_magnifier.dart';

part 'adaptive_notice_action.dart';

enum AdaptiveSnackBarType { info, success, warning, error }

class AdaptiveSnackBar {
  AdaptiveSnackBar._();

  /// The lines a message may take whose words are a server's, a tool's or the
  /// system's. The app's own sentences are shown whole: the longest take
  /// eight on a small iPhone.
  static const foreignWordLines = 4;

  /// The message on an overlay, and the overlay.
  static OverlayEntry? _activeEntry;
  static OverlayState? _activeOverlay;
  static Widget Function(VoidCallback dismiss)? _activeBuild;

  /// What the message there was queued as, when it was.
  static _QueuedNotice? _activeNotice;

  /// The messages that wait their turn on an overlay: Android's behind the one
  /// there, as Material's own do, since one can hold the only Undo; and those
  /// not to be missed.
  static final List<_QueuedNotice> _queued = [];

  /// Android's on the page, the one there first. Material keeps them, until a
  /// popup lies over the page: then they go on in [_queued].
  static final List<_QueuedNotice> _onPage = [];

  /// The sidebar that has pushed the page aside, as it stands now; null while the
  /// page is there to show a notice. What is drawn on the page, in its scaffold or
  /// its own overlay, is off the screen meanwhile, and no screen reader finds it.
  static BuildContext? Function()? overPushedPage;

  /// The sidebar opens over the page. What the page shows and what waits there goes
  /// on over the sidebar, but for iOS's own toast, which can't be moved.
  static void pageIsAside() {
    final sidebar = overPushedPage?.call();
    final over = sidebar == null ? null : Overlay.maybeOf(sidebar);
    if (over == null) return;
    if (_activeBuild case final build? when _isIn(sidebar!, _activeOverlay)) {
      final notice = _activeNotice;
      final dismiss = _insert(over, build);
      _activeNotice = notice?..dismiss = dismiss;
    }
    final page = [
      for (final one in _onPage)
        if (!one.goes && one.messenger!.mounted) one,
    ];
    _onPage.clear();
    if (page.isEmpty) return;
    for (final messenger in {for (final one in page) one.messenger!}) {
      messenger
        ..clearSnackBars()
        ..removeCurrentSnackBar();
    }
    for (final one in page) {
      _queued.add(
        one
          ..overlay = over
          ..left = null
          ..overSidebar = true,
      );
    }
    if (_activeEntry == null) _showQueued();
  }

  static bool _isIn(BuildContext context, OverlayState? overlay) {
    if (overlay == null || !overlay.mounted) return false;
    var isIn = false;
    overlay.context.visitAncestorElements((one) {
      isIn = identical(one, context);
      return !isIn;
    });
    return isIn;
  }

  /// The sidebar makes way for the page. A notice that stays, or has a button, goes
  /// there for the rest of its time, where the page makes room for it; those that wait
  /// follow as their turn comes.
  static void pageIsBack() {
    final notice = _activeNotice;
    if (notice == null || !notice.overSidebar) return;
    if (!notice.stays) {
      final left = notice.time - clock.now().difference(notice.since!);
      // It would only flash up once more.
      if (!notice.hasAction || left < _aMoment) return;
      notice.left = left;
    }
    _removeActiveEntry();
    _queued.insert(0, notice..dismiss = null);
    _showQueued();
  }

  /// Shows [message]. What it returns, called, takes the message away again:
  /// nothing happens once it has gone by itself, and nothing for iOS's own toast.
  ///
  /// [maxLines] is for a message with words that are not the app's, which can
  /// be any length: what does not fit is neither shown nor read out. With
  /// [ownFirst], its first line is a sentence of the app's all the same: that is
  /// shown whole, and [maxLines] is for the lines after it.
  ///
  /// [whileMeant] marks one the user must not miss. It waits until no native
  /// sheet lies over the app, and for those before it, and is dropped if it is
  /// false by then. One with an action goes once it is false, and the action does
  /// nothing any more.
  ///
  /// [untilDone] marks one that stands while something is under way, until what
  /// this returns is called: a page's lowest controls don't wait for that under it.
  static ShownNotice show(
    BuildContext context, {
    required String message,
    AdaptiveSnackBarType type = AdaptiveSnackBarType.info,
    Duration duration = const Duration(seconds: 4),
    String? action,
    VoidCallback? onActionPressed,
    int? maxLines,
    bool ownFirst = false,
    bool Function()? whileMeant,
    bool untilDone = false,
  }) {
    if (ownFirst && !message.contains('\n')) maxLines = null;
    if (whileMeant != null && onActionPressed != null) {
      final act = onActionPressed;
      onActionPressed = () {
        if (whileMeant()) act();
      };
    }
    final sidebar = overPushedPage?.call();
    if (sidebar != null && PlatformUiCapabilities.isIOS) context = sidebar;
    // A navigator's own context (kept by callers whose page may be gone by
    // the time they report) sits above that navigator's overlay.
    final contextOverlay = Overlay.maybeOf(context);
    final nativeDuration = _nativeDuration(duration);
    if (PlatformUiCapabilities.usesNativeIOS26 &&
        contextOverlay != null &&
        action == null &&
        maxLines == null &&
        whileMeant == null &&
        nativeDuration != null) {
      final style = switch (type) {
        AdaptiveSnackBarType.info => CNToastStyle.info,
        AdaptiveSnackBarType.success => CNToastStyle.success,
        AdaptiveSnackBarType.warning => CNToastStyle.warning,
        AdaptiveSnackBarType.error => CNToastStyle.error,
      };
      CNToast.show(
        context: context,
        message: message,
        position: CNToastPosition.top,
        duration: nativeDuration,
        style: style,
      );
      return const ShownNotice._(_nothing);
    }

    if (!PlatformUiCapabilities.isIOS) {
      // What waits its turn there goes first, also once the popup has closed.
      final busy = (_activeOverlay?.mounted ?? false) && _activeEntry != null;
      final popup = busy ? null : _overPopup(context);
      final over = busy
          ? _activeOverlay
          : popup ?? (sidebar == null ? null : Overlay.maybeOf(sidebar));
      final overSidebar = busy
          ? _activeNotice?.overSidebar ?? false
          : popup == null && over != null;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (over == null && messenger == null) {
        return const ShownNotice._(_nothing);
      }
      // Only the one on screen can be closed: one still waiting behind
      // another, or sliding in, closes as soon as it is there.
      var visible = false;
      var unwanted = false;
      late ScaffoldFeatureController<SnackBar, SnackBarClosedReason> bar;
      late final _QueuedNotice notice;
      void close() {
        notice.takeAway();
        unwanted = true;
        // Only while it is the page's, and once: closed later, it takes the one
        // there along.
        if (visible &&
            !notice.goes &&
            _onPage.contains(notice) &&
            messenger!.mounted) {
          notice.goes = true;
          bar.close();
        }
      }

      final status = _statusColors(context, type);
      // All of [context] now: one that waits its turn can outlast it.
      //
      // Material keeps one with an action until it is used, over whatever
      // is at the bottom of the screen: a chat's message field. Only somebody
      // with a screen reader, or with switches say, needs that long to reach
      // the action.
      final persist =
          action != null && (readsByTouch(context) || noticeTime.untilClosed);
      final time = action != null && noticeTime.atLeast > duration
          ? noticeTime.atLeast
          : duration;
      final background =
          status?.base ??
          switch (type) {
            AdaptiveSnackBarType.info => Theme.of(
              context,
            ).snackBarTheme.backgroundColor,
            AdaptiveSnackBarType.success => Colors.green.shade700,
            AdaptiveSnackBarType.warning => Colors.orange.shade700,
            AdaptiveSnackBarType.error => Colors.red.shade700,
          };
      SnackBar snackBar({
        VoidCallback? dismiss,
        bool Function()? meant,
        VoidCallback? unmeant,
        bool onPage = false,
      }) => SnackBar(
        onVisible: () {
          notice.seen = true;
          visible = true;
          if (unwanted) close();
        },
        content: _WhileMeant(
          meant: meant,
          unmeant: unmeant,
          follows: action != null,
          child: _TakesRoom(
            after: switch (onPage) {
              // Somebody is to reach its button.
              true when action != null => Duration.zero,
              true when untilDone => _aMoment,
              _ => null,
            },
            child: _NoticeText(
              message,
              style: status == null ? null : TextStyle(color: status.onBase),
              maxLines: maxLines,
              ownFirst: ownFirst,
            ),
          ),
        ),
        duration: (onPage ? notice.left : null) ?? time,
        persist: persist,
        showCloseIcon: persist,
        closeIconColor: status?.onBase,
        backgroundColor: background,
        action: action == null
            ? null
            : _NoticeAction(
                closes: persist,
                label: action,
                textColor: status?.onBase,
                onPressed: () {
                  // Material closes it itself.
                  if (onPage) notice.goes = true;
                  dismiss?.call();
                  onActionPressed?.call();
                },
              ),
      );
      notice = _QueuedNotice(
        over,
        (dismiss) => _SnackBarOverPopup(
          bar: snackBar(dismiss: dismiss, meant: whileMeant, unmeant: dismiss),
          onDismiss: dismiss,
        ),
        whileMeant,
        time: time,
        hasAction: action != null,
        stays: persist || untilDone,
      )..overSidebar = overSidebar;
      if (messenger != null) {
        notice.showOnPage = () {
          if (!messenger.mounted) return;
          visible = false;
          _onPage.add(
            notice
              ..messenger = messenger
              ..overSidebar = false,
          );
          // Each scaffold that draws it finds that it means nothing any more. Taken
          // away twice, it would take the one behind it along.
          notice.goes = false;
          bar = messenger.showSnackBar(
            snackBar(
              onPage: true,
              meant: whileMeant,
              unmeant: () {
                if (!notice.goes) messenger.removeCurrentSnackBar();
                notice.goes = true;
              },
            ),
          );
          bar.closed.then((_) => _onPage.remove(notice)).ignore();
        };
      }
      if (over != null) {
        if (!busy) {
          // The page's own lies under the popup, and would still be there
          // once that closes. Those behind it come before this one; it comes
          // again after, if its action can still be of use.
          messenger?.clearSnackBars();
          final page = [
            for (final one in _onPage)
              // Not one whose own page is gone.
              if (!one.goes && identical(one.messenger, messenger))
                one
                  ..overlay = over
                  ..overSidebar = overSidebar,
          ];
          _onPage.clear();
          _queued
            ..clear()
            ..addAll(page.where((one) => !one.seen))
            ..add(notice)
            ..addAll(page.where((one) => one.seen && one.hasAction));
          _showQueued();
        } else {
          _queued.add(notice);
        }
        return ShownNotice._(close, notice);
      }
      notice.showOnPage!();
      return ShownNotice._(close, notice);
    }

    final overlay = contextOverlay ?? Navigator.maybeOf(context)?.overlay;
    if (overlay == null) return const ShownNotice._(_nothing);
    Widget banner(VoidCallback dismiss) => _WhileMeant(
      meant: whileMeant,
      unmeant: dismiss,
      follows: action != null,
      child: _IOSBanner(
        message: message,
        type: type,
        duration: duration,
        action: action,
        onActionPressed: onActionPressed,
        maxLines: maxLines,
        ownFirst: ownFirst,
        onDismiss: dismiss,
      ),
    );
    // One that may be missed takes the place of another such, and shows under
    // a sheet rather than after it.
    if (whileMeant == null &&
        (NativeSheetCover.instance.value || _activeNotice == null)) {
      return ShownNotice._(_insert(overlay, banner));
    }
    final notice = _QueuedNotice(
      // The page may be gone by the time it shows.
      Navigator.maybeOf(context, rootNavigator: true)?.overlay ?? overlay,
      banner,
      whileMeant,
    );
    _queued.add(notice);
    _forgetGonePages();
    if (_activeNotice == null) _showQueued();
    return ShownNotice._(notice.takeAway, notice);
  }

  /// Follows the sheets only while a notice of iOS's waits for one or may be
  /// covered: what nobody follows holds nothing back.
  static bool _watchesCover = false;
  static void _watchCover() {
    final watches =
        PlatformUiCapabilities.isIOS &&
        (_queued.isNotEmpty || _activeNotice?.whileMeant != null);
    if (watches == _watchesCover) return;
    _watchesCover = watches;
    final cover = NativeSheetCover.instance;
    watches
        ? cover.addListener(_coverChanged)
        : cover.removeListener(_coverChanged);
  }

  /// Drops what stood or waited on an overlay that is gone.
  static void _forgetGonePages() {
    if (_activeOverlay?.mounted == false) {
      _activeEntry = null;
      _activeBuild = null;
      _activeOverlay = null;
      _activeNotice = null;
    }
    _queued.removeWhere((notice) => notice.overlay?.mounted != true);
    _watchCover();
  }

  static void _coverChanged() {
    if (!NativeSheetCover.instance.value) {
      if (_activeNotice == null) _showQueued();
      return;
    }
    // One not to be missed that a sheet now covers shows again after it.
    if (_activeNotice case final notice? when notice.whileMeant != null) {
      _queued.insert(0, notice..dismiss = null);
      _removeActiveEntry();
    }
  }

  /// Puts a message on [overlay] in place of the one there, and gives what
  /// takes it away.
  static VoidCallback _insert(
    OverlayState overlay,
    Widget Function(VoidCallback dismiss) build,
  ) {
    _removeActiveEntry();
    // The active one is the only one there: removed once, before its first
    // frame too.
    void dismiss() {
      // The same one, also where it was moved since.
      if (!identical(_activeBuild, build)) return;
      _removeActiveEntry();
      _showQueued();
    }

    final entry = OverlayEntry(builder: (_) => build(dismiss));
    _activeEntry = entry;
    _activeBuild = build;
    _activeOverlay = overlay;
    overlay.insert(entry);
    return dismiss;
  }

  static void _showQueued() {
    if (!NativeSheetCover.instance.value) _showNext();
    _watchCover();
  }

  static void _showNext() {
    while (_queued.isNotEmpty) {
      final next = _queued.removeAt(0);
      if (next.whileMeant?.call() == false) continue;
      var overlay = next.overlay;
      if (next.overSidebar && overPushedPage?.call() == null) {
        // The sidebar is gone, or something lies over it: the page is no place
        // for a notice under a popup.
        final popup = overlay != null && overlay.mounted
            ? _overPopup(overlay.context)
            : null;
        if (popup == null) {
          next.showOnPage?.call();
          continue;
        }
        overlay = popup;
      }
      if (overlay == null || !overlay.mounted) continue;
      next
        ..since = clock.now()
        ..dismiss = _insert(overlay, next.build);
      _activeNotice = next;
      return;
    }
  }

  static void _removeActiveEntry() {
    final entry = _activeEntry;
    _activeEntry = null;
    _activeBuild = null;
    _activeNotice = null;
    entry?.remove();
    _watchCover();
  }

  /// Where a message shows above the sheet, dialog or menu that lies over the
  /// page, null when none does. Material draws it in the page's own scaffold,
  /// under all of them.
  static OverlayState? _overPopup(BuildContext context) {
    final root = Navigator.maybeOf(context, rootNavigator: true);
    for (final navigator in {Navigator.maybeOf(context), root}) {
      Route<dynamic>? top;
      navigator?.popUntil((route) {
        top = route;
        return true;
      });
      if (top is PopupRoute) return root?.overlay;
    }
    return null;
  }

  /// Takes away the message on screen and those waiting behind it. Not iOS's
  /// own toast.
  static void clear(BuildContext context) {
    ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    _onPage.clear();
    _queued.clear();
    _removeActiveEntry();
  }

  static void _nothing() {}

  /// Palette-driven status colors, or null outside a Conduit theme.
  static StatusColors? _statusColors(
    BuildContext context,
    AdaptiveSnackBarType type,
  ) {
    final palette = Theme.of(context)
        .extension<ConduitThemeExtension>()
        ?.statusPalette;
    if (palette == null) return null;
    return switch (type) {
      AdaptiveSnackBarType.info => palette.info,
      AdaptiveSnackBarType.success => palette.success,
      AdaptiveSnackBarType.warning => palette.warning,
      AdaptiveSnackBarType.error => palette.destructive,
    };
  }

  static CNToastDuration? _nativeDuration(Duration value) {
    if (value == const Duration(seconds: 2)) return CNToastDuration.short;
    if (value == const Duration(milliseconds: 3500)) {
      return CNToastDuration.medium;
    }
    if (value == const Duration(seconds: 5)) return CNToastDuration.long;
    return null;
  }
}

/// A message [AdaptiveSnackBar.show] was given.
class ShownNotice {
  const ShownNotice._(this._takeAway, [this._notice]);

  final VoidCallback _takeAway;
  final _QueuedNotice? _notice;

  /// Takes it away.
  void call() => _takeAway();

  /// Whether it is on screen or still to come. Known of Android's and of those
  /// not to be missed; false for any other.
  bool get isThere =>
      _notice != null &&
      (identical(AdaptiveSnackBar._activeNotice, _notice) ||
          AdaptiveSnackBar._queued.contains(_notice) ||
          AdaptiveSnackBar._onPage.contains(_notice));
}

/// A message that waits for its turn on [overlay].
class _QueuedNotice {
  _QueuedNotice(
    this.overlay,
    this.build,
    this.whileMeant, {
    this.time = Duration.zero,
    this.hasAction = false,
    this.stays = false,
  });

  /// None yet for one on the page, which its [messenger] keeps.
  OverlayState? overlay;
  ScaffoldMessengerState? messenger;
  final Widget Function(VoidCallback dismiss) build;
  final bool Function()? whileMeant;
  final bool hasAction;

  /// For how long it shows, since when it does on [overlay], and what the page it goes
  /// back to has left of that.
  final Duration time;
  DateTime? since;
  Duration? left;

  /// Until it is closed, or something is done.
  final bool stays;

  /// Whether it is on [overlay] only because a sidebar has pushed the page aside.
  bool overSidebar = false;
  VoidCallback? showOnPage;

  /// Whether it leaves the page: it is there until it is off it, and Material shows the
  /// next one by itself. Closed once more, that one would go.
  bool goes = false;

  /// Whether it was all there on the page once.
  bool seen = false;

  void takeAway() {
    if (!AdaptiveSnackBar._queued.remove(this)) return dismiss?.call();
    AdaptiveSnackBar._watchCover();
  }

  /// Takes it away, once shown.
  VoidCallback? dismiss;
}

/// Asks whether a message still means something as its turn comes. Material
/// builds one that waits behind others only then, before any of it is seen. With
/// [follows], it is asked again as anything on screen changes.
class _WhileMeant extends StatefulWidget {
  const _WhileMeant({
    this.meant,
    this.unmeant,
    required this.follows,
    required this.child,
  });

  final bool Function()? meant;
  final VoidCallback? unmeant;
  final bool follows;
  final Widget child;

  @override
  State<_WhileMeant> createState() => _WhileMeantState();
}

class _WhileMeantState extends State<_WhileMeant> {
  @override
  void initState() {
    super.initState();
    if (widget.meant == null) return;
    if (widget.follows || !widget.meant!()) _look();
  }

  /// Once the frame under way is drawn, and no frame for it.
  void _look() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    if (!widget.meant!()) return widget.unmeant?.call();
    if (widget.follows) _look();
  });

  @override
  Widget build(BuildContext context) => widget.child;
}

/// How high the notice at the bottom of each scaffold's page is, where the page makes
/// room for it.
final _roomTaken = Expando<_RoomTaken>();

_RoomTaken _roomTakenIn(ScaffoldState scaffold) =>
    _roomTaken[scaffold] ??= _RoomTaken();

final class _RoomTaken extends ValueNotifier<double> {
  _RoomTaken() : super(0);

  Object? _by;
  Timer? _kept;

  /// Whether a page is there to keep it: [RoomForNotice] says so.
  bool isFor = false;

  void take(Object by, double height) {
    _kept?.cancel();
    _by = by;
    value = height;
  }

  /// The room [by] took goes, [after] a while. The next notice can be there before the
  /// last one is gone.
  void leave(Object by, {Duration after = Duration.zero}) {
    if (!isFor || !identical(_by, by)) return;
    if (after <= Duration.zero) {
      value = 0;
    } else {
      _kept = Timer(after, () => value = 0);
    }
  }

  void pageLeft() {
    isFor = false;
    _kept?.cancel();
    _by = null;
    value = 0;
  }
}

/// The body of a scaffold, ending above a notice with a button, or one that stays until
/// something is done: it would keep the page's lowest controls, a chat's
/// message box say, from somebody who can't see why they don't answer.
class RoomForNotice extends StatefulWidget {
  const RoomForNotice({super.key, required this.child});

  final Widget child;

  @override
  State<RoomForNotice> createState() => _RoomForNoticeState();
}

class _RoomForNoticeState extends State<RoomForNotice> {
  late final _RoomTaken _room = _roomTakenIn(Scaffold.of(context));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _room.isFor = true;
  }

  @override
  void dispose() {
    _room.pageLeft();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: _room,
    builder: (_, room, child) => AnimatedPadding(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: room),
      child: child,
    ),
    child: widget.child,
  );
}

/// Keeps the notices of [scaffold] above the keyboard where its page
/// [makesRoomItself]: the scaffold leaves them behind it then.
class NoticesAboveKeyboard extends StatelessWidget {
  const NoticesAboveKeyboard({
    super.key,
    required this.makesRoomItself,
    required this.scaffold,
  });

  final bool makesRoomItself;
  final Widget scaffold;

  @override
  Widget build(BuildContext context) {
    final raised = makesRoomItself
        ? max(
            0.0,
            MediaQuery.viewInsetsOf(context).bottom -
                MediaQuery.viewPaddingOf(context).bottom,
          )
        : 0.0;
    return SnackBarTheme(
      data: Theme.of(context).snackBarTheme.copyWith(
        insetPadding: _noticeInsets(context) + EdgeInsets.only(bottom: raised),
      ),
      child: scaffold,
    );
  }
}

/// A bar's margin where it isn't raised; without one in the theme, Material's.
EdgeInsets _noticeInsets(BuildContext context) =>
    Theme.of(context).snackBarTheme.insetPadding ??
    const EdgeInsets.fromLTRB(15, 5, 15, 10);

/// For how long a notice lies over the page that may go again at once, and how long
/// the page then keeps the room it made at the least: it moves for none that is there
/// for a moment only.
const _aMoment = Duration(seconds: 1);

/// Has the page keep room for the Material bar that [child] is in, once that has been
/// there for [after]; never without it.
class _TakesRoom extends StatefulWidget {
  const _TakesRoom({required this.after, required this.child});

  final Duration? after;
  final Widget child;

  @override
  State<_TakesRoom> createState() => _TakesRoomState();
}

class _TakesRoomState extends State<_TakesRoom> {
  _RoomTaken? _room;
  Timer? _wait;
  DateTime? _since;

  @override
  void initState() {
    super.initState();
    if (widget.after case final after? when after > Duration.zero) {
      _wait = Timer(after, () {
        _wait = null;
        _measure();
        _since = clock.now();
      });
    }
  }

  void _measure() {
    if (!mounted || _wait != null) return;
    final scaffold = Scaffold.maybeOf(context);
    // All of the bar with its margin, and at its full height while it comes in.
    final bar = context
        .findAncestorStateOfType<State<Dismissible>>()
        ?.context
        .size;
    if (scaffold == null || bar == null) return;
    final margin = SnackBarTheme.of(context).insetPadding;
    // The page keeps clear of the keyboard itself.
    final raised = margin == null
        ? 0.0
        : margin.bottom - _noticeInsets(context).bottom;
    _room = _roomTakenIn(scaffold)..take(this, max(0, bar.height - raised));
  }

  @override
  void dispose() {
    _wait?.cancel();
    final room = _room;
    if (room != null) {
      final since = _since;
      final left = since == null
          ? Duration.zero
          : _aMoment - clock.now().difference(since);
      left > Duration.zero
          ? room.leave(this, after: left)
          : WidgetsBinding.instance.addPostFrameCallback(
              (_) => room.leave(this),
            );
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.after != null
      ? MeasureSize(onChange: (_) => _measure(), child: widget.child)
      : widget.child;
}

/// [message], cut where [maxLines] end, which count after its first line with
/// [ownFirst]. An ellipsis of the text's own would
/// leave a screen reader the whole of it.
class _NoticeText extends StatelessWidget {
  const _NoticeText(
    this.message, {
    this.style,
    this.maxLines,
    this.ownFirst = false,
  });

  final String message;
  final TextStyle? style;
  final int? maxLines;
  final bool ownFirst;

  @override
  Widget build(BuildContext context) => maxLines == null
      ? Text(message, style: style)
      : ownFirst
      ? MergeSemantics(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(message.substring(0, message.indexOf('\n')), style: style),
              _NoticeText(
                message.substring(message.indexOf('\n') + 1),
                style: style,
                maxLines: maxLines,
              ),
            ],
          ),
        )
      : LayoutBuilder(
          builder: (context, constraints) => Text(
            _shown(context, constraints.maxWidth),
            style: style,
            maxLines: maxLines,
            overflow: TextOverflow.ellipsis,
          ),
        );

  String _shown(BuildContext context, double width) {
    var measured = DefaultTextStyle.of(context).style.merge(style);
    if (MediaQuery.boldTextOf(context)) {
      measured = measured.copyWith(fontWeight: FontWeight.bold);
    }
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      maxLines: maxLines,
    );
    bool fits(String text) {
      painter
        ..text = TextSpan(text: text, style: measured)
        ..layout(maxWidth: width);
      return !painter.didExceedMaxLines;
    }

    try {
      if (fits(message)) return message;
      final characters = message.characters;
      String cut(int count) => '${characters.take(count).string.trimRight()}…';
      var (fitting, tooMany) = (0, characters.length);
      while (tooMany - fitting > 1) {
        final count = (fitting + tooMany) ~/ 2;
        fits(cut(count)) ? fitting = count : tooMany = count;
      }
      return cut(fitting);
    } finally {
      painter.dispose();
    }
  }
}

/// Material's own [bar], shown without a scaffold.
class _SnackBarOverPopup extends StatefulWidget {
  const _SnackBarOverPopup({required this.bar, required this.onDismiss});

  final SnackBar bar;
  final VoidCallback onDismiss;

  @override
  State<_SnackBarOverPopup> createState() => _SnackBarOverPopupState();
}

class _SnackBarOverPopupState extends State<_SnackBarOverPopup>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation =
      SnackBar.createAnimationController(vsync: this);
  late final SnackBar _bar = widget.bar.withAnimation(_animation);
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _animation.forward();
    if (!widget.bar.persist) {
      _timer = Timer(widget.bar.duration, () async {
        await _animation.reverse();
        if (mounted) widget.onDismiss();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        top: false,
        child: _NoticeMessenger(onDismiss: widget.onDismiss, child: _bar),
      ),
    ),
  );
}

/// What Material's bar closes itself with, swiped away or by a screen reader:
/// not the page's, which doesn't have it.
class _NoticeMessenger extends ScaffoldMessenger {
  const _NoticeMessenger({required this.onDismiss, required super.child});

  final VoidCallback onDismiss;

  @override
  ScaffoldMessengerState createState() => _NoticeMessengerState();
}

class _NoticeMessengerState extends ScaffoldMessengerState {
  @override
  void removeCurrentSnackBar({
    SnackBarClosedReason reason = SnackBarClosedReason.remove,
  }) => (widget as _NoticeMessenger).onDismiss();

  /// Its close button asks for this one.
  @override
  void hideCurrentSnackBar({
    SnackBarClosedReason reason = SnackBarClosedReason.hide,
  }) => (widget as _NoticeMessenger).onDismiss();
}

class _IOSBanner extends StatefulWidget {
  const _IOSBanner({
    required this.message,
    required this.type,
    required this.duration,
    required this.onDismiss,
    this.action,
    this.onActionPressed,
    this.maxLines,
    this.ownFirst = false,
  });

  final String message;
  final AdaptiveSnackBarType type;
  final Duration duration;
  final String? action;
  final VoidCallback? onActionPressed;
  final int? maxLines;
  final bool ownFirst;
  final VoidCallback onDismiss;

  @override
  State<_IOSBanner> createState() => _IOSBannerState();
}

class _IOSBannerState extends State<_IOSBanner> {
  static const double _iconSize = 20;
  static const double _gap = 10;
  static const double _minimumAction = 36;

  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.duration, widget.onDismiss);
  }

  @override
  void dispose() {
    _timer?.cancel();
    // With the whole page, say: it is unmounted only after this.
    scheduleMicrotask(AdaptiveSnackBar._forgetGonePages);
    super.dispose();
  }

  /// Whether the action goes under the message in a row of [width]: beside it,
  /// the two don't fit on one line, and it would take more than a third of the
  /// row, as on the native chat page (`ChatNoticeCapsule`).
  bool _actionGoesUnder(BuildContext context, double width, TextStyle style) {
    final weight = MediaQuery.boldTextOf(context) ? FontWeight.bold : null;
    double widthOf(String text, TextStyle style) => TextPainter.computeWidth(
      text: TextSpan(
        text: text,
        style: style.copyWith(fontWeight: weight),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    );

    final action = max(
      _minimumAction,
      _gap +
          widthOf(
            widget.action!,
            CupertinoTheme.of(context).textTheme.actionTextStyle,
          ),
    );
    final message =
        _iconSize +
        _gap +
        widthOf(
          widget.message,
          DefaultTextStyle.of(context).style.merge(style),
        );
    return message + action > width && action > width / 3;
  }

  @override
  Widget build(BuildContext context) {
    final conduitTheme = Theme.of(context).extension<ConduitThemeExtension>();
    final style = TextStyle(
      color:
          conduitTheme?.textPrimary ??
          CupertinoColors.label.resolveFrom(context),
    );
    final bannerColor =
        conduitTheme?.surfaceContainerHighest ??
        CupertinoColors.secondarySystemBackground.resolveFrom(context);
    final statusColor = AdaptiveSnackBar._statusColors(
      context,
      widget.type,
    )?.base;
    // Palette status colors are tuned as fills; the icon sits on the banner,
    // so keep its hue but reach the 3:1 non-text contrast minimum.
    final tint = statusColor != null
        ? withMinContrast(statusColor, bannerColor, 3)
        : switch (widget.type) {
            AdaptiveSnackBarType.info => CupertinoColors.systemBlue,
            AdaptiveSnackBarType.success => CupertinoColors.systemGreen,
            AdaptiveSnackBarType.warning => CupertinoColors.systemOrange,
            AdaptiveSnackBarType.error => CupertinoColors.systemRed,
          };
    final icon = switch (widget.type) {
      AdaptiveSnackBarType.info => CupertinoIcons.info_circle_fill,
      AdaptiveSnackBarType.success => CupertinoIcons.check_mark_circled_solid,
      AdaptiveSnackBarType.warning =>
        CupertinoIcons.exclamationmark_triangle_fill,
      AdaptiveSnackBarType.error => CupertinoIcons.xmark_circle_fill,
    };
    return Positioned(
      top: 8,
      left: 12,
      right: 12,
      child: SafeArea(
        bottom: false,
        child: Semantics(
          liveRegion: true,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: PlatformUiCapabilities.usesNativeIOS26
                  ? null
                  : bannerColor,
              borderRadius: BorderRadius.circular(14),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x26000000),
                  blurRadius: 18,
                  offset: Offset(0, 6),
                ),
              ],
            ),
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                if (PlatformUiCapabilities.usesNativeIOS26)
                  Positioned.fill(
                    child: AdaptiveGlassBackdrop(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  child: LayoutBuilder(
                    builder: (context, row) {
                      final words = Row(
                        children: [
                          Icon(icon, color: tint, size: _iconSize),
                          const SizedBox(width: _gap),
                          Expanded(
                            child: _NoticeText(
                              widget.message,
                              style: style,
                              maxLines: widget.maxLines,
                              ownFirst: widget.ownFirst,
                            ),
                          ),
                        ],
                      );
                      final action = widget.action;
                      if (action == null) return words;
                      final button = CupertinoButton(
                        padding: const EdgeInsets.only(left: _gap),
                        minimumSize: const Size.square(_minimumAction),
                        onPressed: () {
                          widget.onActionPressed?.call();
                          widget.onDismiss();
                        },
                        child: Text(action, textAlign: TextAlign.end),
                      );
                      if (_actionGoesUnder(context, row.maxWidth, style)) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [words, button],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(child: words),
                          button,
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

enum AlertActionStyle {
  defaultAction,
  cancel,
  destructive,
  primary,
  secondary,
  success,
  warning,
  info,
  disabled,
}

class AlertAction {
  const AlertAction({
    required this.title,
    required this.onPressed,
    this.style = AlertActionStyle.defaultAction,
    this.enabled = true,
  });

  final String title;
  final VoidCallback onPressed;
  final AlertActionStyle style;
  final bool enabled;
}

class AdaptiveAlertDialogInput {
  const AdaptiveAlertDialogInput({
    required this.placeholder,
    this.initialValue,
    this.keyboardType,
    this.obscureText = false,
    this.autocorrect = true,
    this.maxLines = 1,
    this.maxLength,
  });

  final String placeholder;
  final String? initialValue;
  final TextInputType? keyboardType;
  final bool obscureText;
  final bool autocorrect;
  final int maxLines;
  final int? maxLength;
}

class AdaptiveAlertDialog {
  AdaptiveAlertDialog._();

  /// With [goesWithPage] it closes with the page it is over. As a route of the
  /// app's it does so anyway: iOS 26's own alert would stay until it is
  /// answered.
  static Future<void> show({
    required BuildContext context,
    required String title,
    String? message,
    required List<AlertAction> actions,
    bool goesWithPage = false,
  }) async {
    // CNAlert opens in the app theme's brightness (read through
    // LegacyDesignCompatibility), so a forced light or dark theme stays native.
    if (PlatformUiCapabilities.usesNativeIOS26 &&
        actions.any(_isEnabled) &&
        actions.where((a) => a.style == AlertActionStyle.cancel).length <= 1 &&
        actions.where((a) => a.style == AlertActionStyle.primary).length <= 1) {
      final presentedActions = List<AlertAction>.of(actions);
      var open = true;
      if (goesWithPage) {
        ModalRoute.of(context)?.completed.then((_) {
          if (open) _closeNativeAlert();
        }).ignore();
      }
      final result = await CNAlert.show<int>(
        context: context,
        title: title,
        message: message,
        actions: [
          for (var index = 0; index < presentedActions.length; index++)
            CNAlertAction(
              label: presentedActions[index].title,
              value: index,
              isCancel:
                  presentedActions[index].style == AlertActionStyle.cancel,
              isDefault:
                  presentedActions[index].style == AlertActionStyle.primary,
              isDestructive:
                  presentedActions[index].style == AlertActionStyle.destructive,
              enabled: _isEnabled(presentedActions[index]),
            ),
        ],
      );
      open = false;
      if (!context.mounted) return;
      final index = result?.value;
      if (index != null && _isEnabled(presentedActions[index])) {
        presentedActions[index].onPressed();
      }
      return;
    }
    if (PlatformUiCapabilities.isIOS) {
      await showCupertinoDialog<void>(
        context: context,
        anchorPoint: popupAnchorOf(context),
        builder: (dialogContext) => CupertinoAlertDialog(
          title: Text(title),
          content: message == null ? null : Text(message),
          actions: [
            for (final action in actions)
              CupertinoDialogAction(
                onPressed:
                    !action.enabled || action.style == AlertActionStyle.disabled
                    ? null
                    : () {
                        Navigator.of(dialogContext).pop();
                        action.onPressed();
                      },
                isDefaultAction: action.style == AlertActionStyle.primary,
                isDestructiveAction:
                    action.style == AlertActionStyle.destructive,
                child: Text(action.title),
              ),
          ],
        ),
      );
      return;
    }
    await showDialog<void>(
      context: context,
      anchorPoint: popupAnchorOf(context),
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: message == null ? null : Text(message),
        actions: [
          for (final action in actions)
            TextButton(
              style: action.style == AlertActionStyle.destructive
                  ? TextButton.styleFrom(
                      foregroundColor: Theme.of(dialogContext)
                          .colorScheme
                          .error,
                    )
                  : null,
              onPressed:
                  !action.enabled || action.style == AlertActionStyle.disabled
                  ? null
                  : () {
                      Navigator.of(dialogContext).pop();
                      action.onPressed();
                    },
              child: Text(action.title),
            ),
        ],
      ),
    );
  }

  /// CNAlert has no call for it. A new alert takes the one on screen down first,
  /// unanswered, and one without an action is refused before it shows.
  static void _closeNativeAlert() =>
      const MethodChannel('cn_alert')
          .invokeMethod<void>('show', const <String, Object?>{})
          .ignore();

  static bool _isEnabled(AlertAction action) =>
      action.enabled && action.style != AlertActionStyle.disabled;

  static Future<String?> inputShow({
    required BuildContext context,
    required String title,
    String? message,
    required List<AlertAction> actions,
    required AdaptiveAlertDialogInput input,
  }) async {
    final controller = TextEditingController(text: input.initialValue);
    HintLines linesIn(BuildContext dialog) => HintLines(
      dialog,
      hint: input.placeholder,
      maxLines: input.maxLines,
      obscureText: input.obscureText,
      keyboardType: input.keyboardType,
    );
    ModalRoute<dynamic>? dialogRoute;
    try {
      if (PlatformUiCapabilities.isIOS) {
        return await showCupertinoDialog<String?>(
          context: context,
          anchorPoint: popupAnchorOf(context),
          builder: (dialogContext) {
            dialogRoute = ModalRoute.of(dialogContext);
            final lines = linesIn(dialogContext);
            return CupertinoAlertDialog(
              title: Text(title),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (message != null) Text(message),
                  const SizedBox(height: 10),
                  CupertinoTextField(
                    magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                    controller: controller,
                    placeholder: placeholderClearOfCaret(
                      input.placeholder,
                      textScaler: MediaQuery.textScalerOf(dialogContext),
                    ),
                    keyboardType: lines.keyboardType,
                    obscureText: input.obscureText,
                    autocorrect: input.autocorrect,
                    enableSuggestions: input.autocorrect,
                    smartDashesType: input.autocorrect
                        ? null
                        : SmartDashesType.disabled,
                    smartQuotesType: input.autocorrect
                        ? null
                        : SmartQuotesType.disabled,
                    maxLength: input.maxLength,
                    textAlignVertical: lines.textAlignVertical,
                    maxLines: lines.maxLines,
                    minLines: lines.minLines,
                    inputFormatters: lines.inputFormatters,
                    autofocus: true,
                  ),
                ],
              ),
              actions: [
                for (final action in actions)
                  CupertinoDialogAction(
                    onPressed:
                        !action.enabled ||
                            action.style == AlertActionStyle.disabled
                        ? null
                        : () {
                            final isCancel =
                                action.style == AlertActionStyle.cancel;
                            Navigator.of(dialogContext)
                                .pop(isCancel ? null : controller.text);
                            action.onPressed();
                          },
                    isDefaultAction: action.style == AlertActionStyle.primary,
                    isDestructiveAction:
                        action.style == AlertActionStyle.destructive,
                    child: Text(action.title),
                  ),
              ],
            );
          },
        );
      }
      return await showDialog<String?>(
        context: context,
        anchorPoint: popupAnchorOf(context),
        builder: (dialogContext) {
          dialogRoute = ModalRoute.of(dialogContext);
          final lines = linesIn(dialogContext);
          return AlertDialog(
            title: Text(title),
            content: TextField(
              magnifierConfiguration: nativeIosTextMagnifierConfiguration,
              controller: controller,
              keyboardType: lines.keyboardType,
              obscureText: input.obscureText,
              autocorrect: input.autocorrect,
              enableSuggestions: input.autocorrect,
              smartDashesType: input.autocorrect
                  ? null
                  : SmartDashesType.disabled,
              smartQuotesType: input.autocorrect
                  ? null
                  : SmartQuotesType.disabled,
              maxLength: input.maxLength,
              maxLines: lines.maxLines,
              minLines: lines.minLines,
              inputFormatters: lines.inputFormatters,
              autofocus: true,
              decoration: InputDecoration(
                hintText: input.placeholder,
                maintainHintSize: !lines.wraps,
              ),
            ),
            actions: [
              for (final action in actions)
                TextButton(
                  style: action.style == AlertActionStyle.destructive
                      ? TextButton.styleFrom(
                          foregroundColor: Theme.of(dialogContext)
                              .colorScheme
                              .error,
                        )
                      : null,
                  onPressed:
                      !action.enabled ||
                          action.style == AlertActionStyle.disabled
                      ? null
                      : () {
                          Navigator.of(dialogContext).pop(
                            action.style == AlertActionStyle.cancel
                                ? null
                                : controller.text,
                          );
                          action.onPressed();
                        },
                  child: Text(action.title),
                ),
            ],
          );
        },
      );
    } finally {
      // Pop completes before the closing animation unmounts the text field.
      await dialogRoute?.completed;
      controller.dispose();
    }
  }
}
