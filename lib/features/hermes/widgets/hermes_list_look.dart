import 'dart:async';

import 'package:conduit_core/features/hermes/providers/hermes_list_reads.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/on_screen_scope.dart';

/// Tells the scheduled jobs' list that somebody looks at it, while [child] is
/// on screen ([HermesListReads.looking]).
class HermesJobsLook extends ConsumerStatefulWidget {
  const HermesJobsLook({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<HermesJobsLook> createState() => _HermesJobsLookState();
}

class _HermesJobsLookState extends ConsumerState<HermesJobsLook> {
  late final HermesListReads _list = ref.read(hermesJobsProvider.notifier);
  bool _looks = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _look(OnScreenScope.of(context));
  }

  @override
  void dispose() {
    _look(false);
    super.dispose();
  }

  void _look(bool looks) {
    if (looks == _looks) return;
    _looks = looks;
    final list = _list;
    // Providers can't change while the tree builds.
    scheduleMicrotask(() => list.looking(this, looks));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
