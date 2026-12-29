import 'dart:convert';

import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/features/web_embed/page_scripts.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// `embeds.htmlFile`: [file] as the page the phones draw it as, with what a
/// web view holds it by, or only what there is to say of that page
/// ([HtmlFileQuery.withPage]). Made by [workers], as it may be long, and under
/// [serverRule] (`webEmbedServerRuleProvider`), which is asked for a page alone.
Future<HtmlFileDocument> htmlFileDocument(
  HtmlFileQuery file,
  WorkerManager workers, {
  required Future<String> Function() serverRule,
}) async {
  if (!isHtmlFile(name: file.name, contentType: file.contentType)) {
    return const HtmlFileDocument();
  }
  if (file.text.length > kHtmlFilePageMaxLength) {
    return const HtmlFileDocument(tooLong: true);
  }
  if (!file.withPage) {
    return HtmlFileDocument(
      missesParts: await workers.schedule(
        htmlFileLoadsOtherFiles,
        file.text,
        debugLabel: 'html_file_parts',
      ),
    );
  }
  final rule = await serverRule();
  final page = await workers.schedule(
    htmlFilePage,
    (html: file.text, serverRule: rule),
    debugLabel: 'html_file_page',
  );
  return HtmlFileDocument(
    html: page.document,
    baseUrl: kWebEmbedBaseUrl,
    frameScripts: [
      webEmbedBlockedNetworkScript,
      pageScriptNoncesScript,
      webEmbedBlockedLinksScript,
    ].join('\n'),
    contentRules: jsonEncode(webViewHostRules(hosts: const [])),
    missesParts: page.loadsOtherFiles,
  );
}
