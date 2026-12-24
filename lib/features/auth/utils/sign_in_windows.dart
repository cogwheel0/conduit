import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter/widgets.dart';

/// One window of a sign-in page: from its start until it is stopped, started
/// over or left. What belongs to it is kept in the state built for it
/// ([SignInWindows], [SignInWindowState]), and goes with it.
final class SignInWindow {
  SignInWindow._(this._page, this.stopped);

  final _SignInWindowsState _page;

  /// Why the window before this one ended: said, with a way to start over,
  /// and nothing is opened. Null for a window that opens.
  final String? stopped;

  bool _over = false;
  bool get over => _over;

  /// Whether another window took its place: the page was not left.
  bool get replaced => !identical(_page._window, this);

  /// Ends the window, and starts the sign-in from the beginning.
  void startOver() => _page._replace(this, null);
}

/// A sign-in page's windows, one after the other, each built afresh.
class SignInWindows extends StatefulWidget {
  const SignInWindows({super.key, required this.builder});

  final Widget Function(SignInWindow window) builder;

  @override
  State<SignInWindows> createState() => _SignInWindowsState();
}

class _SignInWindowsState extends State<SignInWindows> {
  late SignInWindow _window = SignInWindow._(this, null);

  void _replace(SignInWindow ended, String? why) {
    if (ended._over || !mounted) return;
    ended._over = true;
    setState(() => _window = SignInWindow._(this, why));
  }

  @override
  void dispose() {
    _window._over = true;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    // Left as it is popped, not once it animated away.
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) _window._over = true;
    },
    child: KeyedSubtree(
      key: ObjectKey(_window),
      child: widget.builder(_window),
    ),
  );
}

/// The state of one [SignInWindow]: not [mounted] any more as soon as that is
/// over, before the next frame takes its widgets away. So the check every
/// step makes once it has waited also keeps one of a stopped window from
/// touching the next.
mixin SignInWindowState<T extends StatefulWidget> on State<T> {
  SignInWindow get window;

  @override
  bool get mounted => super.mounted && !window.over;

  /// Ends the window, and the page says [why]. Nothing, once it is over.
  void stop(String Function(AppLocalizations l10n) why) {
    if (mounted) window._page._replace(window, why(AppLocalizations.of(context)!));
  }
}
