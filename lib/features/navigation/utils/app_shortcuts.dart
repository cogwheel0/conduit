import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter/widgets.dart' show SingleActivator;

/// What the app's hardware keyboard shortcuts do. The keys are the Mac app's
/// defaults; Android's are its Windows and Linux ones.
enum AppShortcut {
  /// Starts something new for the sidebar's backend or tab.
  create(
    SingleActivator(LogicalKeyboardKey.keyN, meta: true, includeRepeats: false),
    SingleActivator(
      LogicalKeyboardKey.keyN,
      control: true,
      includeRepeats: false,
    ),
  ),
  search(
    SingleActivator(LogicalKeyboardKey.keyK, meta: true),
    SingleActivator(LogicalKeyboardKey.keyK, control: true),
  ),
  tab1(
    SingleActivator(LogicalKeyboardKey.digit1, meta: true),
    SingleActivator(LogicalKeyboardKey.digit1, control: true),
  ),
  tab2(
    SingleActivator(LogicalKeyboardKey.digit2, meta: true),
    SingleActivator(LogicalKeyboardKey.digit2, control: true),
  ),
  tab3(
    SingleActivator(LogicalKeyboardKey.digit3, meta: true),
    SingleActivator(LogicalKeyboardKey.digit3, control: true),
  ),
  tab4(
    SingleActivator(LogicalKeyboardKey.digit4, meta: true),
    SingleActivator(LogicalKeyboardKey.digit4, control: true),
  ),
  tab5(
    SingleActivator(LogicalKeyboardKey.digit5, meta: true),
    SingleActivator(LogicalKeyboardKey.digit5, control: true),
  ),
  settings(
    SingleActivator(LogicalKeyboardKey.comma, meta: true),
    SingleActivator(LogicalKeyboardKey.comma, control: true),
  ),
  messageBox(
    SingleActivator(LogicalKeyboardKey.escape, shift: true),
    SingleActivator(LogicalKeyboardKey.escape, shift: true),
  ),
  dictation(
    SingleActivator(
      LogicalKeyboardKey.keyL,
      meta: true,
      shift: true,
      includeRepeats: false,
    ),
    SingleActivator(
      LogicalKeyboardKey.keyL,
      control: true,
      shift: true,
      includeRepeats: false,
    ),
  ),
  voiceCall(
    SingleActivator(
      LogicalKeyboardKey.keyV,
      meta: true,
      alt: true,
      includeRepeats: false,
    ),
    // Control-Alt is AltGr on many layouts.
    SingleActivator(
      LogicalKeyboardKey.keyP,
      control: true,
      shift: true,
      includeRepeats: false,
    ),
  );

  const AppShortcut(this.apple, this.android);

  final SingleActivator apple;
  final SingleActivator android;

  /// The sidebar tabs, in their order.
  static const List<AppShortcut> tabs = [tab1, tab2, tab3, tab4, tab5];
}
