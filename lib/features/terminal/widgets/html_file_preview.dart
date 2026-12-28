import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/web_content_embed.dart';
import '../../hermes/services/hermes_dashboard_webview_policy.dart';

/// An HTML file drawn as a page, with its [source] a tap away.
///
/// The page is there only while it is shown: Source, or another file in its
/// place, takes the web view away and what runs in it, and Page starts it
/// anew.
class HtmlFilePreview extends ConsumerStatefulWidget {
  const HtmlFilePreview({
    super.key,
    required this.html,
    required this.source,
    @visibleForTesting this.debugTreatAsSupported,
  });

  final String html;

  /// The file as text, as any other text file is shown.
  final Widget source;
  final bool? debugTreatAsSupported;

  @override
  ConsumerState<HtmlFilePreview> createState() => _HtmlFilePreviewState();
}

class _HtmlFilePreviewState extends ConsumerState<HtmlFilePreview> {
  /// The page, and the rule of the server's admin it was made under.
  HtmlFilePage? _page;
  String? _rule;
  bool _showsSource = false;
  bool _failed = false;
  bool _webViewTooOld = false;

  bool get _tooLong => widget.html.length > kHtmlFilePageMaxLength;

  @override
  void initState() {
    super.initState();
    ref.listenManual(webEmbedServerRuleProvider, (_, rule) {
      setState(() {
        _rule = rule;
        _page = null;
        _failed = false;
      });
      if (rule != null) _makePage();
    }, fireImmediately: true);
    if (_rule == null) {
      askForWebEmbedServerRule(ProviderScope.containerOf(context, listen: false));
    }
  }

  @override
  void didUpdateWidget(HtmlFilePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.html == widget.html) return;
    _page = null;
    _failed = false;
    _makePage();
  }

  Future<void> _makePage() async {
    final rule = _rule;
    if (_tooLong || rule == null) return;
    final html = widget.html;
    bool current() =>
        mounted && identical(html, widget.html) && rule == _rule;
    try {
      // What keeps the page in runs before its own scripts, or the page does
      // not run at all.
      if (!await HermesDashboardWebViewPolicy.documentStartScriptsSupported()) {
        if (mounted) setState(() => _webViewTooOld = true);
        return;
      }
      if (!current()) return;
      final page = await ref
          .read(workerManagerProvider)
          .schedule(htmlFilePage, (
            html: html,
            serverRule: rule,
          ), debugLabel: 'html_file_page');
      if (current()) {
        setState(() => _page = page);
      }
    } catch (error, stackTrace) {
      DebugLogger.error(
        'page-not-made',
        scope: 'terminal/html-preview',
        error: error,
        stackTrace: stackTrace,
      );
      if (current()) {
        setState(() => _failed = true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final page = _page;
    final sourceOnly =
        _tooLong || _webViewTooOld || _failed || _rule == null;
    Widget note(String words) => Padding(
      padding: const EdgeInsets.only(bottom: Spacing.sm),
      child: Text(
        words,
        style: AppTypography.bodySmallStyle.copyWith(
          color: theme.textSecondary,
        ),
      ),
    );
    return SizedBox(
      width: 520,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_tooLong)
            note(l10n.htmlFileTooLong)
          else if (_webViewTooOld)
            note(l10n.htmlFileWebViewTooOld)
          else if (_rule == null)
            note(l10n.weCouldntReachServer)
          else if (!_failed) ...[
            AdaptiveSegmentedControl(
              labels: [l10n.htmlFilePage, l10n.htmlFileSource],
              selectedIndex: _showsSource ? 1 : 0,
              onValueChanged: (index) =>
                  setState(() => _showsSource = index == 1),
            ),
            const SizedBox(height: Spacing.sm),
            if (!_showsSource && (page?.loadsOtherFiles ?? false))
              note(l10n.htmlFileMissingParts),
          ],
          if (sourceOnly || _showsSource)
            widget.source
          else
            SizedBox(
              height: 360,
              child: page == null
                  ? const Center(child: AdaptiveProgressIndicator())
                  : ClipRRect(
                      borderRadius: BorderRadius.circular(
                        AppBorderRadius.standard,
                      ),
                      // The paper a browser puts behind a page that names no
                      // colour of its own.
                      child: ColoredBox(
                        color: const Color(0xFFFFFFFF),
                        child: WebContentFrame.offline(
                          document: page.document,
                          debugTreatAsSupported: widget.debugTreatAsSupported,
                        ),
                      ),
                    ),
            ),
        ],
      ),
    );
  }
}
