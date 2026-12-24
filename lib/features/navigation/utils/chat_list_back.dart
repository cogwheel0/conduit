import 'dart:async' show unawaited;
import 'dart:io' show Platform;

import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:flutter/services.dart' show SystemChannels, SystemNavigator;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/sidebar_layout_contract.dart';
import 'sidebar_page_back.dart';

/// Overrides the Android check in tests.
@visibleForTesting
bool? debugChatBackIsAndroidOverride;

/// Whether the system back button and gesture exist.
bool get chatBackIsAndroid =>
    debugChatBackIsAndroidOverride ?? Platform.isAndroid;

/// Runs Android back on a page under the chat list.
///
/// Back first clears input focus, then pops a pushed route. Otherwise
/// [openChatList] may show the list the page came from (#852). When it does
/// not, back leaves the app.
void handleChatBackNavigation({
  required bool hasInputFocus,
  required VoidCallback dismissInputFocus,
  required bool Function() canNavigateBack,
  required VoidCallback navigateBack,
  required bool Function() openChatList,
  required bool isAndroid,
  required VoidCallback exitApplication,
}) {
  if (hasInputFocus) {
    dismissInputFocus();
    return;
  }

  if (canNavigateBack()) {
    navigateBack();
    return;
  }

  if (!isAndroid || openChatList()) return;
  exitApplication();
}

/// Whether back should only clear input focus: the composer's, which also
/// holds while its attachment panel is open and covers native inputs outside
/// Flutter's focus tree, or any other focused input.
///
/// The scope left holding focus once an input clears is not an input:
/// counting it swallowed back once per enclosing scope, then for good.
bool backClearsInputFocus({required bool composerHasFocus}) {
  final focus = FocusManager.instance.primaryFocus;
  return composerHasFocus ||
      (focus != null && focus is! FocusScopeNode && focus.hasFocus);
}

/// Opens the chat list for back, and returns whether it did.
///
/// Back with the list already showing returns false, so it leaves the
/// app rather than closing the list onto the page that opens it again. A
/// docked tablet list counts as showing.
bool openChatListForBack(BuildContext context) {
  final drawer = SidebarDrawerControllerScope.maybeOf(context);
  if (drawer == null || drawer.isOpen) return false;
  drawer.open();
  return true;
}

/// Android back on a page the chat list leads to, such as a channel or a
/// folder: back opens the list, and back with the list showing leaves the
/// app (#852). With the sliding sidebar it goes back to the page before,
/// or to [fallback], as the page's back button does. Other platforms have no
/// back button, so the page is left as it is.
class ChatListBackScope extends ConsumerWidget {
  const ChatListBackScope({super.key, required this.child, this.fallback});

  final Widget child;

  /// Where sliding-sidebar back goes when no earlier page is known. Without
  /// one, back opens the chat list in either layout.
  final String? fallback;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!chatBackIsAndroid) return child;
    final fallback = this.fallback;
    final goesBack = fallback != null && sidebarPagesGoBack(ref);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        handleChatBackNavigation(
          // The composer's attachment panel closes on this same back.
          hasInputFocus: backClearsInputFocus(
            composerHasFocus: ref.read(composerHasFocusProvider),
          ),
          dismissInputFocus: () {
            // Typing just before would otherwise focus the composer again.
            ref.read(composerAutofocusEnabledProvider.notifier).set(false);
            FocusManager.instance.primaryFocus?.unfocus();
            SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
          },
          canNavigateBack: () => Navigator.of(context).canPop(),
          navigateBack: () => Navigator.of(context).pop(),
          openChatList: goesBack
              ? () {
                  unawaited(goBackFromSidebarPage(fallback: fallback));
                  return true;
                }
              : () => openChatListForBack(context),
          isAndroid: true,
          exitApplication: SystemNavigator.pop,
        );
      },
      child: child,
    );
  }
}

/// Lets Android hand back to the page in [child], the shell's nested
/// navigator, whenever that page handles it.
///
/// Android gives back to the app only when the root navigator says the app
/// handles it, and the root navigator asks only its own top route: the
/// shell, which never handles back itself. So back on a chat skipped the
/// chat list and closed the app (#852). This holds the shell route while the
/// nested navigator handles back. The router still sends back to that
/// navigator first, so the shell route itself never pops.
class NestedNavigatorBackScope extends StatefulWidget {
  const NestedNavigatorBackScope({super.key, required this.child});

  final Widget child;

  @override
  State<NestedNavigatorBackScope> createState() =>
      _NestedNavigatorBackScopeState();
}

class _NestedNavigatorBackScopeState extends State<NestedNavigatorBackScope> {
  bool _nestedHandlesBack = false;

  bool _onNestedNavigation(NavigationNotification notification) {
    if (notification.canHandlePop != _nestedHandlesBack) {
      setState(() => _nestedHandlesBack = notification.canHandlePop);
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (!chatBackIsAndroid) return widget.child;
    return PopScope(
      canPop: !_nestedHandlesBack,
      child: NotificationListener<NavigationNotification>(
        onNotification: _onNestedNavigation,
        child: widget.child,
      ),
    );
  }
}
