import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, settledServerAnswer;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/web_content_embed.dart';
import '../../../shared/widgets/web_embed_rule_wait.dart';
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

  /// The server the file is of: another one's rule is none for it.
  String? _server;

  /// Whether another server is in use now, or none: there is no rule to wait
  /// for, and the file is its source alone.
  bool _elsewhere = false;

  /// Whether the server in use is being read, as on the way to another.
  bool _switching = false;
  bool _showsSource = false;
  bool _failed = false;
  bool _webViewTooOld = false;

  /// The try to make the page that counts: the same rule and text can come back
  /// while an earlier one is out.
  int _attempt = 0;

  bool get _tooLong => widget.html.length > kHtmlFilePageMaxLength;

  @override
  void initState() {
    super.initState();
    ref
      ..listenManual(activeServerProvider, (_, _) => _look())
      ..listenManual(webEmbedServerRuleProvider, (_, _) => _look());
    _look();
  }

  /// Takes the rule of the file's own server as it is now.
  void _look() {
    final answer = ref.read(activeServerProvider);
    final server = settledServerAnswer(answer)?.id;
    _server ??= server;
    final rule = server == _server
        ? ref.read(webEmbedServerRuleProvider)
        : null;
    final elsewhere =
        server != _server && !answer.isLoading && !answer.hasError;
    if (elsewhere != _elsewhere || answer.isLoading != _switching) {
      setState(() {
        _elsewhere = elsewhere;
        _switching = answer.isLoading;
      });
    }
    if (rule == _rule) return;
    setState(() {
      _rule = rule;
      _page = null;
      _failed = false;
    });
    _makePage();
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
    final attempt = ++_attempt;
    final rule = _rule;
    if (_tooLong || rule == null) return;
    final html = widget.html;
    bool current() => mounted && attempt == _attempt;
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
  Widget build(BuildContext context) =>
      _rule != null || _switching || _elsewhere || _tooLong || _webViewTooOld
      ? _view(waits: _switching)
      : WaitsForServerRule(
          asking: _view(waits: true),
          unanswered: _view(waits: false),
        );

  /// Without a rule, the file is its source alone, unless one still [waits]
  /// for it.
  Widget _view({required bool waits}) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final page = _page;
    final withoutRule = _rule == null && !waits;
    final sourceOnly =
        _tooLong || _webViewTooOld || _failed || withoutRule;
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
          else if (withoutRule) ...[
            if (!_elsewhere) note(l10n.weCouldntReachServer),
          ] else if (!_failed) ...[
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
