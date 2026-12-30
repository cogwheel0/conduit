import 'dart:async';

import 'package:conduit_core/features/web_embed/page_message.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import 'deferred_embedded_preview.dart'
    show scheduleEmbeddedPreviewEligibilityRecheck;
import 'themed_dialogs.dart';

/// Lets the HTML page of a tool in [child] ask to send a message
/// ([PageMessages]). A page without one around it has no way to.
class PageMessageAsker extends StatefulWidget {
  const PageMessageAsker({
    super.key,
    required this.page,
    required this.sender,
    required this.child,
  });

  /// Names the page, the same one when it starts again: where it stands and what
  /// it holds, as another version of an answer can have another in its place.
  final Object page;

  /// How a message is sent now, with nothing from the message box, or null
  /// where none may be.
  final Future<bool> Function(String text)? Function() sender;

  final Widget child;

  static PageMessageAskerState? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_AskerScope>()?.asker;

  static const _handler = 'conduitEmbedAsk';

  /// What the page around the tool's hands its text to
  /// ([webEmbedPage]'s `asksToSend`).
  static const script =
      "(text) => window.flutter_inappwebview.callHandler('$_handler', text)";

  /// Hears [controller]'s page, shown at [context], while it is [current].
  /// Only its main frame is heard: that is the app's own page, and the tool's
  /// is in a frame of it.
  static void listen(
    InAppWebViewController controller,
    BuildContext Function() context,
    bool Function() current,
  ) => controller.addJavaScriptHandler(
    handlerName: _handler,
    callback: (JavaScriptHandlerFunctionData data) {
      if (!data.isMainFrame || !current()) return;
      if (data.args case [final String text]) {
        unawaited(maybeOf(context())?._ask(text, current));
      }
    },
  );

  @override
  State<PageMessageAsker> createState() => PageMessageAskerState();
}

class PageMessageAskerState extends State<PageMessageAsker> {
  final _gone = Completer<void>();

  /// Whether the person is being asked about the page's message now.
  bool get isAsking => _asking;
  bool _asking = false;

  @override
  void dispose() {
    _gone.complete();
    super.dispose();
  }

  Future<void> _ask(String text, bool Function() current) async {
    final container = ProviderScope.containerOf(context, listen: false);
    await container
        .read(pageMessagesProvider)
        .request(
          page: widget.page,
          text: text,
          chat: () => mounted && current()
              ? container.read(activeConversationProvider)?.id
              : null,
          sender: () => mounted ? widget.sender() : null,
          pageGone: _gone.future,
          confirm: _confirm,
        );
  }

  Future<bool?> _confirm(String text) async {
    final l10n = AppLocalizations.of(context)!;
    _asking = true;
    try {
      return await ThemedDialogs.ask(
        context,
        title: l10n.answerSendMessageTitle,
        message: text,
        confirmText: l10n.send,
        goesWithPage: true,
      );
    } finally {
      _asking = false;
      scheduleEmbeddedPreviewEligibilityRecheck();
    }
  }

  @override
  Widget build(BuildContext context) =>
      _AskerScope(asker: this, child: widget.child);
}

class _AskerScope extends InheritedWidget {
  const _AskerScope({required this.asker, required super.child});

  final PageMessageAskerState asker;

  @override
  bool updateShouldNotify(_AskerScope oldWidget) => false;
}
