import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Around what stands in the place of a page while the rule of the server's admin
/// isn't known. As long as it is there, the rule is asked for
/// ([webEmbedServerRuleWaitProvider]).
class WaitsForServerRule extends StatefulWidget {
  const WaitsForServerRule({super.key, required this.child});

  final Widget child;

  @override
  State<WaitsForServerRule> createState() => _WaitsForServerRuleState();
}

class _WaitsForServerRuleState extends State<WaitsForServerRule> {
  late final void Function() _release;

  @override
  void initState() {
    super.initState();
    _release = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(webEmbedServerRuleWaitProvider).begin();
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
