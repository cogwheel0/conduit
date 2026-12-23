import 'dart:async';

import 'package:conduit_core/features/hermes/providers/hermes_list_reads.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;

import '../../../shared/widgets/on_screen_scope.dart';

/// Tells [list] that somebody looks at it, while [child] is on screen
/// ([HermesListReads.looking]).
class HermesListLook extends ConsumerStatefulWidget {
  const HermesListLook({super.key, required this.list, required this.child});

  /// The list's notifier.
  final ProviderListenable<HermesListReads<Object?>> list;

  final Widget child;

  @override
  ConsumerState<HermesListLook> createState() => _HermesListLookState();
}

class _HermesListLookState extends ConsumerState<HermesListLook> {
  late final HermesListReads _list = ref.read(widget.list);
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
