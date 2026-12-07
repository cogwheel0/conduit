part of 'hermes_desktop_api_service.dart';

/// The gateway's default model (`/api/model/*`), read and changed by the
/// rules in `hermes_gateway_model.dart`.
extension HermesDesktopGatewayModel on HermesDesktopApiService {
  /// The default model, the models the gateway offers, and the context
  /// length it detects. Throws when the default or the offers could not be
  /// read; the detected length is left out when it couldn't be.
  Future<HermesGatewayModel> gatewayModel() async {
    final main = _gatewayMainModel();
    final catalogue = _gatewayCatalogue();
    final detected = _gatewayDetectedContextLength();
    // Each awaited, so a failure of one is never left unhandled while the
    // other is awaited.
    final results = await Future.wait<Object?>([
      main,
      catalogue,
      detected,
    ], eagerError: false);
    final current = results[0] as HermesModelChoice?;
    // The two are read apart: a size detected for another model than the
    // default read (changed elsewhere in between) is not this one's.
    final sized = results[2] as ({HermesModelChoice model, int size})?;
    return HermesGatewayModel(
      current: current,
      options: List.unmodifiable(
        (results[1]! as _HermesGatewayCatalogue).options,
      ),
      detectedContextLength: sized?.model == current ? sized?.size : null,
    );
  }

  /// Makes [choice] the gateway's default model, if its default is still
  /// [seen] (what was shown when it was picked). It is sent once: when the
  /// gateway asks for a confirmation first, nothing is written and the
  /// outcome is [HermesGatewayModelOutcome.confirm]; sent again with
  /// [confirmed], a second hold is a refusal. The outcome comes from a
  /// read made after it, and it never throws.
  ///
  /// [stillCurrent] is asked right before the request leaves: false
  /// withdraws it, unsent.
  Future<HermesGatewayModelChange> changeGatewayModel(
    HermesModelChoice choice, {
    required HermesModelChoice? seen,
    bool confirmed = false,
    bool Function()? stillCurrent,
  }) async {
    const unread = HermesGatewayModelChange(
      HermesGatewayModelOutcome.refused,
      reason: HermesGatewayModelReason.failed,
    );
    // A provider with its own endpoint is picked with it, as Hermes
    // Desktop sends it; read now, so the pick goes where the gateway's
    // setup says today.
    final String? endpoint;
    try {
      endpoint = (await _gatewayCatalogue()).endpoints[choice.provider];
    } catch (error) {
      _logModelFailure(
        'hermes model offers read before a change failed',
        error,
      );
      return unread;
    }
    // Read right before the change is sent. The gateway takes no value to
    // compare against (POST `/api/model/set`), so this is no lock: a
    // default changed elsewhere between this read and the write is still
    // replaced.
    final HermesModelChoice? before;
    try {
      before = await _gatewayMainModel();
    } catch (error) {
      _logModelFailure(
        'hermes default model read before a change failed',
        error,
      );
      return unread;
    }
    HermesGatewayModelChange refused(HermesGatewayModelReason reason) =>
        HermesGatewayModelChange(
          HermesGatewayModelOutcome.refused,
          reason: reason,
          current: before,
        );
    if (before != seen) {
      return refused(HermesGatewayModelReason.changedElsewhere);
    }
    final Object? reply;
    try {
      reply = await _requestJson(
        'POST',
        '/api/model/set',
        body: {
          'scope': 'main',
          'provider': choice.provider,
          'model': choice.model,
          'base_url': ?endpoint,
          if (confirmed) 'confirm_expensive_model': true,
        },
        resend: false,
        readErrorDetail: true,
        dashboardBeforeSend: stillCurrent,
        beforeNativeSend: stillCurrent,
      );
    } on HermesGatewaySignInRequired {
      return refused(HermesGatewayModelReason.failed);
    } on HermesDashboardRequestWithdrawn {
      return refused(HermesGatewayModelReason.failed);
    } on HermesDashboardSignInExpired catch (error) {
      // A dashboard sign-in's 401 and 403 come here; only the gateway's
      // own lock refusal is a lock.
      return refused(
        error.status == 403 && _isLockRefusal(error.detail)
            ? HermesGatewayModelReason.locked
            : HermesGatewayModelReason.failed,
      );
    } catch (error) {
      final status = _modelRequestStatus(error);
      DebugLogger.warning(
        'hermes default model change failed',
        scope: 'hermes/settings',
        data: {'status': status},
      );
      switch (status) {
        // Each refused before anything was written; their words (a
        // revision, the pick's reason, a config path) are not kept.
        case 503:
          return refused(HermesGatewayModelReason.restartRequired);
        case 400:
          return refused(HermesGatewayModelReason.rejected);
        case 403 when _isLockRefusal(_modelRequestDetail(error)):
          return refused(HermesGatewayModelReason.locked);
        case final int status when status >= 400 && status < 500:
          return refused(HermesGatewayModelReason.failed);
      }
      return _afterModelChange(
        HermesGatewayModelSend.unknown,
        asked: choice,
        before: before,
      );
    }
    if (reply is Map && reply['confirm_required'] == true) {
      if (confirmed) return refused(HermesGatewayModelReason.rejected);
      return HermesGatewayModelChange(
        HermesGatewayModelOutcome.confirm,
        current: before,
        warning: cleanHermesGatewayText(reply['confirm_message']),
      );
    }
    if (reply is! Map || reply['ok'] != true) {
      return _afterModelChange(
        HermesGatewayModelSend.unknown,
        asked: choice,
        before: before,
      );
    }
    final saved = switch ((reply['provider'], reply['model'])) {
      (final String provider, final String model)
          when provider.trim().isNotEmpty && model.trim().isNotEmpty =>
        HermesModelChoice(provider: provider.trim(), model: model.trim()),
      _ => null,
    };
    return _afterModelChange(
      HermesGatewayModelSend.answered,
      asked: choice,
      before: before,
      saved: saved,
      staleTasks: _gatewayNames(
        reply['stale_aux'],
        (entry) => entry is Map ? entry['task'] : null,
      ),
      routedTools: _gatewayNames(reply['gateway_tools'], (entry) => entry),
      notice: cleanHermesGatewayText(reply['notice']),
    );
  }

  Future<HermesGatewayModelChange> _afterModelChange(
    HermesGatewayModelSend send, {
    required HermesModelChoice asked,
    required HermesModelChoice? before,
    HermesModelChoice? saved,
    List<String> staleTasks = const <String>[],
    List<String> routedTools = const <String>[],
    String? notice,
  }) async {
    HermesModelChoice? after;
    var read = false;
    try {
      after = await _gatewayMainModel();
      read = true;
    } catch (error) {
      _logModelFailure(
        'hermes default model read after a change failed',
        error,
      );
    }
    return hermesGatewayModelOutcome(
      send: send,
      asked: asked,
      before: before,
      read: read,
      saved: saved,
      after: after,
      staleTasks: staleTasks,
      routedTools: routedTools,
      notice: notice,
    );
  }

  /// The default model as the gateway's config holds it. Read from the
  /// auxiliary route, which fails loudly where `/api/model/info` answers
  /// an empty record.
  Future<HermesModelChoice?> _gatewayMainModel() async =>
      hermesGatewayMainModel(await _requestJson('GET', '/api/model/auxiliary'));

  Future<_HermesGatewayCatalogue> _gatewayCatalogue() async {
    await _ensureConnected();
    final parsed = parseHermesGatewayCatalogue(
      _object(
        await _rpc.request<Object?>(
          'model.options',
          params: const {'explicit_only': true},
        ),
      ),
    );
    return _HermesGatewayCatalogue(parsed.options, parsed.endpoints);
  }

  /// The context length the gateway detects for its default model, with
  /// the model it was detected for; null when it couldn't tell (its probe
  /// has a budget of its own).
  Future<({HermesModelChoice model, int size})?>
  _gatewayDetectedContextLength() async {
    try {
      final reply = await _requestJson('GET', '/api/model/info');
      if (reply is! Map) return null;
      final (detected, model, provider) = (
        reply['auto_context_length'],
        reply['model'],
        reply['provider'],
      );
      if (detected is! int || detected <= 0) return null;
      if (model is! String || provider is! String) return null;
      return (
        model: HermesModelChoice(
          provider: provider.trim(),
          model: model.trim(),
        ),
        size: detected,
      );
    } catch (error) {
      _logModelFailure('hermes model info read failed', error);
      return null;
    }
  }

  static List<String> _gatewayNames(
    Object? list,
    Object? Function(Object? entry) nameOf,
  ) => [
    if (list is List)
      for (final entry in list.take(64)) ?hermesGatewayName(nameOf(entry)),
  ];

  /// Whether a 403's [detail] is the gateway's refusal of a setting locked
  /// where its configuration is managed (`ConfigLockedError`: "`PATH` is
  /// locked by the `LEVEL` level"), not a sign-in's or a page's refusal.
  static bool _isLockRefusal(String? detail) =>
      detail != null && RegExp(r' is locked by the \S+ level').hasMatch(detail);

  static String? _modelRequestDetail(Object error) => switch (error) {
    HermesDesktopHttpException(:final detail) => detail,
    _ => null,
  };

  static int? _modelRequestStatus(Object error) => switch (error) {
    DioException(:final response) => response?.statusCode,
    HermesDesktopHttpException(:final status) => status,
    _ => null,
  };

  static void _logModelFailure(String message, Object error) =>
      DebugLogger.warning(
        message,
        scope: 'hermes/settings',
        data: {
          'status': _modelRequestStatus(error),
          'error': error.runtimeType.toString(),
        },
      );
}

/// The gateway's offers and its providers' endpoints (core's only).
final class _HermesGatewayCatalogue {
  const _HermesGatewayCatalogue(this.options, this.endpoints);

  final List<HermesGatewayModelOption> options;
  final Map<String, String> endpoints;
}
