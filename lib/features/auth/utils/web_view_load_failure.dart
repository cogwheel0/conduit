import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Whether [error], as a sign-in window reports it for [request], means its
/// page could not be loaded, so that the window ends. Not for a part of the
/// page, nor for a load that gave way: another replaced it, or a rule or a
/// download stopped it, or it led to another app ([leadsToAnotherApp]).
bool webViewLoadFailed(WebResourceRequest request, WebResourceError error) =>
    (request.isForMainFrame ?? false) &&
    error.type != WebResourceErrorType.CANCELLED &&
    error.type != WebResourceErrorType.UNSUPPORTED_SCHEME &&
    !_interrupted(error);

/// Whether [url] is another app's, as a provider's page opens an authenticator or
/// a passkey helper. A sign-in window doesn't go there, and the page that asked
/// stays: it can still be waiting for the person.
bool leadsToAnotherApp(Uri? url) =>
    url != null &&
    url.hasScheme &&
    !const {
      'http',
      'https',
      'about',
      'blob',
      'data',
      'file',
      'javascript',
    }.contains(url.scheme);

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
