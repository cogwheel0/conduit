part of 'hermes_desktop_api_service.dart';

/// The gateway's own settings (`/api/config`): read and changed one at a
/// time, by the rules in `hermes_gateway_settings.dart`.
extension HermesDesktopGatewaySettings on HermesDesktopApiService {
  /// The settings as the gateway holds them now. Throws when they could not
  /// be read.
  Future<List<HermesGatewaySetting>> gatewaySettings() async {
    final config = await _gatewayConfig();
    final timeZones = await _gatewayTimeZones();
    return readHermesGatewaySettings(config, timeZones: timeZones);
  }

  /// Sets [key] to [value], if it still holds [seen] (what was shown when
  /// it was changed). Nothing is retried: the outcome comes from a read
  /// made after the change, and it never throws.
  Future<HermesGatewaySettingChange> changeGatewaySetting(
    String key,
    HermesGatewaySettingValue value, {
    required HermesGatewaySettingValue seen,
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
    final send = await _sendGatewaySetting(key, value);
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

  Future<HermesGatewaySettingSend> _sendGatewaySetting(
    String key,
    HermesGatewaySettingValue value,
  ) async {
    try {
      await _requestJson(
        'PUT',
        '/api/config',
        body: {'config': hermesGatewaySettingPatch(key, value)},
      );
      return HermesGatewaySettingSend.answered;
    } on HermesGatewaySignInRequired {
      // Refused before it was looked at.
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
    final config = await _gatewayConfig();
    final timeZones = key == HermesGatewaySettingKeys.timezone
        ? await _gatewayTimeZones()
        : const <String>[];
    return readHermesGatewaySettings(
      config,
      timeZones: timeZones,
    ).firstWhere((setting) => setting.key == key);
  }

  /// The gateway's config merged with its defaults. It holds secrets: it
  /// never leaves this file except through [readHermesGatewaySettings].
  Future<Map<String, Object?>> _gatewayConfig() async {
    final reply = await _requestJson('GET', '/api/config');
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
