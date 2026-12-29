import 'dart:async';

import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Stands in the place of a page while the rule of the server's admin isn't
/// known: [asking] while the server is asked for it, and [unanswered] once that
/// came to nothing. As long as it is there, the rule is asked for
/// ([webEmbedServerRuleWaitProvider]).
class WaitsForServerRule extends StatefulWidget {
  const WaitsForServerRule({
    super.key,
    required this.asking,
    required this.unanswered,
  });

  final Widget asking;
  final Widget unanswered;

  @override
  State<WaitsForServerRule> createState() => _WaitsForServerRuleState();
}

class _WaitsForServerRuleState extends State<WaitsForServerRule> {
  late final WebEmbedServerRuleWait _wait;
  late final void Function() _release;
  late final StreamSubscription<void> _changes;

  @override
  void initState() {
    super.initState();
    _wait = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(webEmbedServerRuleWaitProvider);
    _changes = _wait.changes.listen((_) => setState(() {}));
    _release = _wait.begin();
  }

  @override
  void dispose() {
    unawaited(_changes.cancel());
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _wait.unanswered ? widget.unanswered : widget.asking;
}
