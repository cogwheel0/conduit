import 'dart:convert';

import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';
import 'package:conduit_core/features/web_embed/html_tags.dart';

/// The page an MCP App runs as: the host's tags first, as in Open WebUI's
/// web client, then the app's own HTML.
///
/// The host's tags keep the hosts of the page's ordinary links from being
/// looked up ahead, carry the content security policy the server built from
/// the app's declared domains (and the one more it adds for frames), fit the
/// page to its view and hide scroll bars. On Android a page can still ask for
/// a look-up or a connection ahead by a link of its own: neither the first
/// tag nor the policy covers that. An app that opens with a doctype keeps it
/// first, so it is laid out in standards mode as written; one without stays
/// in quirks mode, as in the web client. [head] goes last of the host's tags,
/// before the app's own page.
String mcpAppPageDocument(OpenWebUiMcpAppResource resource, {String head = ''}) {
  String csp(String policy) => policy.trim().isEmpty
      ? ''
      : '<meta http-equiv="Content-Security-Policy" '
            'content="${const HtmlEscape(HtmlEscapeMode.attribute).convert(policy)}">';
  final doctype = leadingDoctype.firstMatch(resource.html);
  final page = doctype == null
      ? resource.html
      : resource.html.substring(doctype.end);
  return '${doctype?[0] ?? ''}'
      '<meta http-equiv="X-DNS-Prefetch-Control" content="off">'
      '${csp(resource.csp)}${csp(resource.additionalCsp)}'
      '<meta name="viewport" content="width=device-width, initial-scale=1">'
      '<style>*{scrollbar-width:none}::-webkit-scrollbar{display:none}</style>'
      '$head$page';
}
