/// What the sync engine is doing, for the UI.
library;

enum SyncPhase { idle, running }

enum SyncStage { chats, notes, finalizing }

/// Engine status surfaced to the UI.
class SyncStatus {
  const SyncStatus({
    this.phase = SyncPhase.idle,
    this.stage,
    this.completedItems = 0,
    this.totalItems,
    this.lastSuccessUpdatedAtWatermark,
    this.lastError,
  });

  final SyncPhase phase;
  final SyncStage? stage;
  final int completedItems;
  final int? totalItems;

  double? get progress {
    final total = totalItems;
    if (phase != SyncPhase.running || total == null || total <= 0) return null;
    return (completedItems / total).clamp(0.0, 1.0);
  }

  /// Server epoch seconds of the last successful cycle's watermark.
  final int? lastSuccessUpdatedAtWatermark;
  final String? lastError;
}
