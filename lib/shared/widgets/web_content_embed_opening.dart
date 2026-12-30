part of 'web_content_embed.dart';

/// What is known of a page that opened itself, so that one that comes back on
/// screen takes its room at once. By its place, its text's length, and a hash of
/// that, its arguments and the rule it is under: the text itself can be
/// megabytes, and this outlasts its chat.
final LinkedHashMap<(String, int, int), _KnownPage> _knownPages =
    LinkedHashMap<(String, int, int), _KnownPage>();
const int _knownPagesKept = 256;

class _KnownPage {
  double height = _embedFallbackHeight;

  /// Whether it asked for something from outside while it started: it isn't
  /// whole without it.
  bool needsMore = false;
}

@visibleForTesting
void debugForgetSelfOpeningPages() => _knownPages.clear();

/// HTML drawn without anybody having opened it, near the screen, as a page that
/// loads nothing ([WebContentFrame.drawn]).
///
/// One that wants something from outside as it starts is shown as [asked], a
/// card with a button that opens it with everything. One that wants it later
/// stays, with that button under it.
class _SelfOpeningPage extends StatefulWidget {
  const _SelfOpeningPage({
    required this.source,
    required this.serverRule,
    required this.argsText,
    required this.asked,
    this.placeId,
    this.onResize,
    this.debugTreatAsSupported,
  });

  final String source;
  final String? serverRule;
  final String argsText;
  final Widget Function({required bool open}) asked;
  final String? placeId;
  final void Function(BuildContext context, double by)? onResize;
  final bool? debugTreatAsSupported;

  @override
  State<_SelfOpeningPage> createState() => _SelfOpeningPageState();
}

class _SelfOpeningPageState extends State<_SelfOpeningPage> {
  /// Whether the web view can hold such a page. Null until that is known.
  bool? _holds = webViewHoldsPagesNow;
  late _KnownPage _known = _knownPage();
  bool _opened = false;
  bool _failed = false;
  bool _wantsMore = false;

  /// How dark the app was as the page was made. The page is told of a change.
  bool? _dark;

  @override
  void initState() {
    super.initState();
    if (_holds == null) unawaited(_askWebView());
  }

  Future<void> _askWebView() async {
    final holds = await webViewHoldsPages();
    if (mounted) setState(() => _holds = holds);
  }

  @override
  void didUpdateWidget(covariant _SelfOpeningPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source == widget.source &&
        oldWidget.placeId == widget.placeId &&
        oldWidget.argsText == widget.argsText &&
        oldWidget.serverRule == widget.serverRule) {
      return;
    }
    _known = _knownPage();
    _failed = false;
    _wantsMore = false;
    // What somebody opened was that page, with those arguments.
    if (oldWidget.source != widget.source ||
        oldWidget.argsText != widget.argsText) {
      _opened = false;
    }
  }

  _KnownPage _knownPage() {
    final place = widget.placeId;
    if (place == null) return _KnownPage();
    final key = (
      place,
      widget.source.length,
      Object.hash(widget.source, widget.argsText, widget.serverRule),
    );
    final known = _knownPages.remove(key) ?? _KnownPage();
    _knownPages[key] = known;
    while (_knownPages.length > _knownPagesKept) {
      _knownPages.remove(_knownPages.keys.first);
    }
    return known;
  }

  void _stopped(bool atStart) => setState(() {
    if (atStart) {
      _known.needsMore = true;
    } else {
      _wantsMore = true;
    }
  });

  void _open() {
    const PageOpenedNotification().dispatch(context);
    setState(() => _opened = true);
  }

  @override
  Widget build(BuildContext context) {
    if (_opened) return widget.asked(open: true);
    if (_holds == false || _known.needsMore || _failed) {
      return widget.asked(open: false);
    }
    final l10n = AppLocalizations.of(context);
    final page = DeferredEmbeddedPreview(
      placeholderHeight: _known.height,
      loadActionLabel: l10n?.openPreview ?? 'Open preview',
      icon: Icons.visibility_outlined,
      // The question about its message covers the chat, as a page would.
      stays: () => PageMessageAsker.maybeOf(context)?.isAsking ?? false,
      builder: _page,
    );
    // The page keeps its place in the tree, or it would start over.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        page,
        if (_wantsMore) ...[
          const SizedBox(height: Spacing.xs),
          Text(
            l10n?.embedWantsInternet ?? '',
            style: AppTypography.bodySmallStyle.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
          ),
          _OpenPreviewButton(onPressed: _open),
        ],
      ],
    );
  }

  Widget _page(BuildContext context) {
    final rule = widget.serverRule;
    if (rule == null) return widget.asked(open: true);
    if (_holds == null) return _EmbedLoadingCard(height: _known.height);
    final asks = PageMessageAsker.maybeOf(context) != null;
    return WebContentFrame.drawn(
      document: wrapSandboxedHtmlDocument(
        widget.source,
        argsText: widget.argsText,
        serverRule: rule,
        onAppGround: true,
        dark: _dark ??= Theme.of(context).brightness == Brightness.dark,
        network: WebEmbedNetwork.blocked,
        tellsStoppedLoads: true,
        asksToSend: asks ? PageMessageAsker.script : null,
      ),
      asks: asks,
      showChrome: true,
      initialHeight: _known.height,
      onHeight: (context, height, by) {
        _known.height = height;
        widget.onResize?.call(context, by);
      },
      onStopped: _stopped,
      onFailure: () => setState(() => _failed = true),
      debugTreatAsSupported: widget.debugTreatAsSupported,
    );
  }
}
