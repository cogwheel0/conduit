import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Whether [error], as a sign-in window reports it for [request], means its
/// page could not be loaded, so that the window ends. Not for a part of the
/// page, nor for a load that gave way: another replaced it, or a rule or a
/// download stopped it.
bool webViewLoadFailed(WebResourceRequest request, WebResourceError error) {
  if (!(request.isForMainFrame ?? false)) return false;
  if (error.type == WebResourceErrorType.CANCELLED ||
      error.type ==
          WebResourceErrorType.FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE) {
    return false;
  }
  // iOS: WebKit's own errors all come as UNKNOWN, their code in the text only.
  // 102 is an interrupted load, which has a type only on Linux.
  return !error.description.startsWith('domain=WebKitErrorDomain, code=102,');
}
