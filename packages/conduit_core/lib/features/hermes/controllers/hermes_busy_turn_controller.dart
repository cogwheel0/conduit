import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';

enum HermesBusyTurnAction {
  steer,
  sendNext,

  /// Changes the running turn's course to the text, keeping its work so
  /// far (`session.redirect`); sent as the next message once no turn runs.
  redirect,
}

final hermesBusyTurnControllerProvider = Provider<HermesBusyTurnController>(
  HermesBusyTurnController.new,
);

final class HermesBusyTurnController {
  HermesBusyTurnController(this._ref);

  final Ref _ref;

  /// Interrupts an authoritative Desktop turn that has no local stream.
  Future<bool> stopRecoveredTurn() async {
    final conversation = _ref.read(activeConversationProvider);
    final storedId = conversation?.metadata['hermesSessionId']?.toString();
    final service = _ref.read(hermesApiServiceProvider);
    final configController = _ref.read(hermesConfigProvider.notifier);
    final admission = configController.captureSessionActionAdmission();
    if (service is! HermesDesktopApiService ||
        !isNativeHermesConversation(conversation) ||
        storedId == null ||
        admission == null ||
        service.turnStateFor(storedId) != HermesDesktopTurnState.running) {
      return false;
    }
    try {
      if (!configController.sessionActionAdmissionIsCurrent(admission) ||
          !identical(_ref.read(hermesApiServiceProvider), service) ||
          _ref.read(activeConversationProvider)?.id != conversation?.id) {
        return false;
      }
      await service.interrupt(storedId);
      return true;
    } catch (_) {
      DebugLogger.warning(
        'recovered-turn-stop-failed',
        scope: 'hermes/desktop/composer',
      );
      return false;
    }
  }

  /// Submits a busy-turn action and returns true only while its original chat,
  /// connection, and session still own the acknowledgement.
  ///
  /// Throws [HermesSteerUncertain], while they still own it, when Hermes did
  /// not say whether the turn saw the steer: the caller keeps the text and
  /// says so.
  ///
  /// [onTaken] runs once Hermes has it, whoever owns the acknowledgement.
  Future<bool> submit({
    required HermesBusyTurnAction action,
    required String text,
    required bool localStreaming,
    void Function()? onTaken,
  }) async {
    final trimmed = text.trim();
    final sessionId = _ref.read(hermesActiveSessionProvider);
    final service = _ref.read(hermesApiServiceProvider);
    final configController = _ref.read(hermesConfigProvider.notifier);
    final admission = configController.captureSessionActionAdmission();
    final conversation = _ref.read(activeConversationProvider);
    final conversationSessionId = conversation?.metadata['hermesSessionId']
        ?.toString();
    final selectedModel = _ref.read(selectedModelProvider);
    if (trimmed.isEmpty ||
        admission == null ||
        sessionId == null ||
        service is! HermesDesktopApiService ||
        (!localStreaming &&
            (conversationSessionId == null ||
                service.turnStateFor(conversationSessionId) !=
                    HermesDesktopTurnState.running)) ||
        // None is chosen yet in a chat of Hermes's own that has just been opened.
        selectedModel != null && !isHermesModel(selectedModel) ||
        !isNativeHermesConversation(conversation) ||
        conversationSessionId == null ||
        !service.sessionIdsReferToSameBinding(
          sessionId,
          conversationSessionId,
        )) {
      return false;
    }
    bool stillOwned() =>
        configController.sessionActionAdmissionIsCurrent(admission) &&
        identical(_ref.read(hermesApiServiceProvider), service) &&
        _ref.read(hermesActiveSessionProvider) == sessionId &&
        _ref.read(activeConversationProvider)?.id == conversation?.id;
    try {
      switch (action) {
        case HermesBusyTurnAction.steer:
          await service.steer(sessionId, trimmed);
        case HermesBusyTurnAction.sendNext:
          await service.queue(sessionId, trimmed);
        case HermesBusyTurnAction.redirect:
          await service.redirect(sessionId, trimmed);
      }
    } on HermesSteerUncertain {
      if (stillOwned()) rethrow;
      return false;
    } catch (_) {
      DebugLogger.warning(
        '${action.name}-failed',
        scope: 'hermes/desktop/composer',
      );
      return false;
    }
    onTaken?.call();
    return stillOwned();
  }
}
