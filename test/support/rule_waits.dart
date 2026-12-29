import 'dart:async';

import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';

/// Counts the pages that wait for the rule of the server's admin, and asks
/// nobody for it.
class RuleWaits implements WebEmbedServerRuleWait {
  var pages = 0;

  final _changes = StreamController<void>.broadcast();
  bool _unanswered = true;

  @override
  bool get unanswered => _unanswered;
  set unanswered(bool unanswered) {
    _unanswered = unanswered;
    _changes.add(null);
  }

  @override
  Stream<void> get changes => _changes.stream;

  @override
  void Function() begin() {
    pages++;
    return () => pages--;
  }

  @override
  void askNow() {}
}
