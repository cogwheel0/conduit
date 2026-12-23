import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Whether [error], as a sign-in window reports it for [request], means its
/// page could not be loaded, so that the window ends. Not for a part of the
/// page, nor for a load that gave way: another replaced it, or a rule or a
/// download stopped it.
bool webViewLoadFailed(WebResourceRequest request, WebResourceError error) =>
    (request.isForMainFrame ?? false) &&
    error.type != WebResourceErrorType.CANCELLED &&
    !_interrupted(error);

/// Whether a rule or a download stopped the page's load: no other follows it,
/// as one does a cancelled load, so nothing is loading any more.
bool webViewLoadInterrupted(
  WebResourceRequest request,
  WebResourceError error,
) => (request.isForMainFrame ?? false) && _interrupted(error);

// iOS: WebKit's own errors all come as UNKNOWN, their code in the text only.
// 102 is an interrupted load, which has a type only on Linux.
bool _interrupted(WebResourceError error) =>
    error.type ==
        WebResourceErrorType.FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE ||
    error.description.startsWith('domain=WebKitErrorDomain, code=102,');
