import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';

/// Counts the pages that wait for the rule of the server's admin, and asks
/// nobody for it.
class RuleWaits implements WebEmbedServerRuleWait {
  var pages = 0;

  @override
  void Function() begin() {
    pages++;
    return () => pages--;
  }

  @override
  void askNow() {}
}
