import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'hive_boxes.dart';

part 'persistence_providers.g.dart';

/// Provides access to eagerly opened Hive boxes. Must be overridden in [main]
/// unless the host overrides [hiveBoxesOpenerProvider] for lazy opening.
@Riverpod(keepAlive: true)
HiveBoxes hiveBoxes(Ref ref) =>
    throw UnimplementedError('Hive boxes must be provided during bootstrap.');

/// Opens the legacy Hive boxes on demand.
///
/// Hosts whose one-time Hive migrations have already completed override this
/// with a lazy opener so returning cold starts avoid opening Hive before first
/// paint. Falls back to [hiveBoxesProvider] for hosts and tests that open Hive
/// eagerly.
final hiveBoxesOpenerProvider = Provider<Future<HiveBoxes> Function()>((ref) {
  final boxes = ref.watch(hiveBoxesProvider);
  return () => Future<HiveBoxes>.value(boxes);
});
