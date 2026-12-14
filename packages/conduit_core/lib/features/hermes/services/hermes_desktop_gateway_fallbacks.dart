part of 'hermes_desktop_api_service.dart';

/// The gateway's fallback models (`fallback_providers`), read and changed
/// by the rules in `hermes_gateway_fallbacks.dart`, always through the
/// config as written.
extension HermesDesktopGatewayFallbacks on HermesDesktopApiService {
  /// The fallback models as written. Throws when they could not be read;
  /// the merged read is never a stand-in.
  Future<HermesGatewayFallbacks> gatewayFallbacks() async =>
      readHermesGatewayFallbacks(await _gatewayConfig(asWritten: true));

  /// Writes the list [rows] make of the one shown ([seen]), if the gateway
  /// still holds that list. Each kept row takes the entry read fresh at its
  /// place, exactly as written. It is sent once: the outcome comes from a
  /// read made after it, and it never throws.
  ///
  /// [stillCurrent] is asked right before the request leaves: false
  /// withdraws it, unsent.
  Future<HermesGatewayFallbacksChange> changeGatewayFallbacks(
    List<HermesFallbackRow> rows, {
    required List<HermesModelChoice> seen,
    bool Function()? stillCurrent,
  }) async {
    final problem = hermesFallbackRowsProblem(rows, seen);
    if (problem != null) {
      return HermesGatewayFallbacksChange(
        HermesGatewaySettingOutcome.refused,
        reason: problem,
      );
    }
    final Map<String, Object?> fresh;
    try {
      fresh = await _gatewayConfig(asWritten: true);
    } catch (error) {
      _logFallbacksFailure(
        'hermes fallback models read before a change failed',
        error,
      );
      return const HermesGatewayFallbacksChange(
        HermesGatewaySettingOutcome.refused,
        reason: HermesGatewaySettingReason.failed,
      );
    }
    final before = readHermesGatewayFallbacks(fresh);
    HermesGatewayFallbacksChange refused(HermesGatewaySettingReason reason) =>
        HermesGatewayFallbacksChange(
          HermesGatewaySettingOutcome.refused,
          reason: reason,
          current: before,
        );
    // Added or changed elsewhere since it was shown: nothing is merged.
    if (!hermesFallbacksStillShown(seen, before)) {
      return refused(HermesGatewaySettingReason.changedElsewhere);
    }
    if (stillCurrent?.call() == false) {
      return refused(HermesGatewaySettingReason.failed);
    }
    final written = hermesFallbacksToWrite(rows, fresh[kHermesFallbacksKey]);
    final send = await _sendGatewayConfig(
      {kHermesFallbacksKey: written},
      key: kHermesFallbacksKey,
      stillCurrent: stillCurrent,
    );
    if (send == null) return refused(HermesGatewaySettingReason.failed);
    ({Object? readBack, HermesGatewayFallbacks shown})? after;
    try {
      final raw = await _gatewayConfig(asWritten: true);
      after = (
        readBack: raw[kHermesFallbacksKey],
        shown: readHermesGatewayFallbacks(raw),
      );
    } catch (error) {
      _logFallbacksFailure(
        'hermes fallback models read after a change failed',
        error,
      );
    }
    // Judged on the entries in full, inside core: only their models leave.
    return hermesGatewayFallbacksOutcome(
      send: send,
      written: written,
      before: fresh[kHermesFallbacksKey],
      after: after,
    );
  }

  static void _logFallbacksFailure(String message, Object error) =>
      DebugLogger.warning(
        message,
        scope: 'hermes/settings',
        data: {
          'status': switch (error) {
            DioException(:final response) => response?.statusCode,
            HermesDesktopHttpException(:final status) => status,
            _ => null,
          },
          'error': error.runtimeType.toString(),
        },
      );
}
