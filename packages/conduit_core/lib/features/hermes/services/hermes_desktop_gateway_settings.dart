part of 'hermes_desktop_api_service.dart';

/// The gateway's own settings (`/api/config`): read and changed one at a
/// time, by the rules in `hermes_gateway_settings.dart`.
extension HermesDesktopGatewaySettings on HermesDesktopApiService {
  /// The settings as the gateway holds them now. Throws when they could not
  /// be read.
  Future<List<HermesGatewaySetting>> gatewaySettings() async {
    final config = await _gatewayConfig();
    final asWritten = await _gatewayConfig(asWritten: true);
    final timeZones = await _gatewayTimeZones();
    return readHermesGatewaySettings(
      config,
      asWritten: asWritten,
      timeZones: timeZones,
    );
  }

  /// Sets [key] to [value], if it still holds [seen] (what was shown when
  /// it was changed). Nothing is retried: the outcome comes from a read
  /// made after the change, and it never throws.
  ///
  /// [stillCurrent] is asked right before the change is sent (for a
  /// dashboard sign-in, by its session, just before the request leaves):
  /// false withdraws it, unsent. The change is sent at most once: a 401 or
  /// 403 is its answer, never a reason to send it again.
  Future<HermesGatewaySettingChange> changeGatewaySetting(
    String key,
    HermesGatewaySettingValue value, {
    required HermesGatewaySettingValue seen,
    bool Function()? stillCurrent,
  }) async {
    final HermesGatewaySetting before;
    try {
      before = await _gatewaySetting(key);
    } catch (error) {
      DebugLogger.warning(
        'hermes gateway setting read before a change failed',
        scope: 'hermes/settings',
        data: {'key': key, 'error': error.runtimeType.toString()},
      );
      return const HermesGatewaySettingChange(
        HermesGatewaySettingOutcome.refused,
        reason: HermesGatewaySettingReason.failed,
      );
    }
    if (before.value != seen) {
      return HermesGatewaySettingChange(
        HermesGatewaySettingOutcome.refused,
        reason: HermesGatewaySettingReason.changedElsewhere,
        setting: before,
      );
    }
    final problem = hermesGatewaySettingProblem(before, value);
    if (problem != null) {
      return HermesGatewaySettingChange(
        HermesGatewaySettingOutcome.refused,
        reason: hermesGatewaySettingProblemReason(problem),
        setting: before,
      );
    }
    if (stillCurrent?.call() == false) {
      return HermesGatewaySettingChange(
        HermesGatewaySettingOutcome.refused,
        reason: HermesGatewaySettingReason.failed,
        setting: before,
      );
    }
    final send = await _sendGatewaySetting(key, value, stillCurrent);
    if (send == null) {
      return HermesGatewaySettingChange(
        HermesGatewaySettingOutcome.refused,
        reason: HermesGatewaySettingReason.failed,
        setting: before,
      );
    }
    // Also where the answer was lost: the change can have been made.
    if (key == HermesGatewaySettingKeys.showReasoning) {
      unawaited(_readWhetherThinkingShows());
    }
    HermesGatewaySetting? after;
    try {
      after = await _gatewaySetting(key);
    } catch (error) {
      DebugLogger.warning(
        'hermes gateway setting read after a change failed',
        scope: 'hermes/settings',
        data: {'key': key, 'error': error.runtimeType.toString()},
      );
    }
    return hermesGatewaySettingOutcome(
      send: send,
      asked: value,
      before: before.value,
      after: after,
    );
  }

  /// How the change's one request ended; null when [stillCurrent]
  /// withdrew it unsent.
  Future<HermesGatewaySettingSend?> _sendGatewaySetting(
    String key,
    HermesGatewaySettingValue value,
    bool Function()? stillCurrent,
  ) => _sendGatewayConfig(
    hermesGatewaySettingPatch(key, value),
    key: key,
    stillCurrent: stillCurrent,
  );

  /// Sends [patch] (only the keys it holds) to PUT `/api/config`, once:
  /// how the request ended, or null when [stillCurrent] withdrew it
  /// unsent. Only [key] and a status reach the log.
  Future<HermesGatewaySettingSend?> _sendGatewayConfig(
    Map<String, Object?> patch, {
    required String key,
    bool Function()? stillCurrent,
  }) async {
    try {
      await _requestJson(
        'PUT',
        '/api/config',
        body: {'config': patch},
        resend: false,
        dashboardBeforeSend: stillCurrent,
        beforeNativeSend: stillCurrent,
      );
      return HermesGatewaySettingSend.answered;
    } on HermesGatewaySignInRequired {
      // Refused before it was looked at.
      return HermesGatewaySettingSend.refused;
    } on HermesDashboardRequestWithdrawn {
      return null;
    } on HermesDashboardSignInExpired {
      return HermesGatewaySettingSend.refused;
    } catch (error) {
      final status = switch (error) {
        DioException(:final response) => response?.statusCode,
        HermesDesktopHttpException(:final status) => status,
        _ => null,
      };
      DebugLogger.warning(
        'hermes gateway setting change failed',
        scope: 'hermes/settings',
        data: {'key': key, 'status': status},
      );
      return status != null && status >= 400 && status < 500
          ? HermesGatewaySettingSend.refused
          : HermesGatewaySettingSend.unknown;
    }
  }

  Future<HermesGatewaySetting> _gatewaySetting(String key) async {
    // Only the read the setting is taken from: the other is never a
    // stand-in for it.
    final config = await _gatewayConfig(
      asWritten: hermesGatewaySettingsReadAsWritten.contains(key),
    );
    final timeZones = key == HermesGatewaySettingKeys.timezone
        ? await _gatewayTimeZones()
        : const <String>[];
    return readHermesGatewaySettings(
      config,
      asWritten: config,
      timeZones: timeZones,
    ).firstWhere((setting) => setting.key == key);
  }

  /// The gateway's config merged with its defaults, with each `${NAME}`
  /// reference expanded; or, [asWritten], as written, references kept as
  /// text. It holds secrets: it never leaves this file except through
  /// [readHermesGatewaySettings].
  Future<Map<String, Object?>> _gatewayConfig({bool asWritten = false}) async {
    final reply = await _requestJson(
      'GET',
      '/api/config',
      query: asWritten ? const {'include_defaults': false} : null,
    );
    if (reply is! Map) {
      throw const FormatException('Hermes answered its settings without a map.');
    }
    return reply.cast<String, Object?>();
  }

  Future<List<String>> _gatewayTimeZones() async {
    final reply = await _requestJson('GET', '/api/config/schema');
    final options = switch (reply) {
      {'fields': {'timezone': {'options': final List<Object?> options}}} =>
        options.whereType<String>().toList(),
      _ => const <String>[],
    };
    return options;
  }
}
