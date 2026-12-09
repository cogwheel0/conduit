import 'package:flutter/widgets.dart';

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

  /// The More menu's items as the top bar last listed them, and the chat
  /// they were listed for.
  List<ConduitNativeToolbarMenuItem> _more = const [];
  String? _moreChatId;
  int _moreRevision = 0;

  bool get _owns => identical(_page.handOffs, _handOffs);

  /// Whether Flutter's page draws a plain page under the native one.
  bool get covered => _owns && _page.covering.value;

  /// Whether Flutter's chat page is on screen in the phone layout.
  void pageVisible(bool visible) {
    if (_owns) _page.pageVisible(visible);
  }

  /// The top bar's More menu, as it lists it for the chat [chatId].
  void moreListed(List<ConduitNativeToolbarMenuItem> items, String? chatId) {
    final same =
        chatId == _moreChatId &&
        items.length == _more.length &&
        [for (var i = 0; i < items.length; i++) _sameItem(items[i], _more[i])]
            .every((same) => same);
    _more = items;
    _moreChatId = chatId;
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
}

/// Flutter's chat page under the native one: a plain page of [color] while
/// [covered], with everything kept but not drawn, not focusable, unheard by
/// VoiceOver and with its tickers off. The tree is the same either way, so
/// nothing in it is rebuilt from scratch when the native page comes or goes.
class NativeChatPageCover extends StatelessWidget {
  const NativeChatPageCover({
    super.key,
    required this.covered,
    required this.color,
    required this.child,
  });

  final bool covered;
  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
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
