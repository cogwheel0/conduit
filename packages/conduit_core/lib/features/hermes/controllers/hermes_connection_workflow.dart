import 'package:meta/meta.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/models/connection_attempt.dart';

import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';

enum HermesConnectionOperation { idle, testing, saving, finishing }

extension HermesConnectionOperationState on HermesConnectionOperation {
  bool get isBusy =>
      this == HermesConnectionOperation.testing ||
      this == HermesConnectionOperation.saving ||
      this == HermesConnectionOperation.finishing;
}

enum HermesConnectionOutcome {
  ignored,
  validationFailed,
  unreachable,
  persistenceFailed,
  activationFailed,
  success,
}

@immutable
final class HermesConnectionResult {
  const HermesConnectionResult(this.outcome, [this.error]);

  final HermesConnectionOutcome outcome;
  final Object? error;
}

@immutable
final class HermesConnectionMessages {
  const HermesConnectionMessages({
    required this.connecting,
    required this.connected,
    required this.saved,
    required this.unreachable,
    required this.tailscaleAlwaysNotConnected,
    required this.tailscaleAlwaysNotInBuild,
    required this.tailscaleAlwaysNoRoute,
    required this.tailscaleNotAllowed,
    required this.savedServersUnread,
    required this.persistenceFailed,
    required this.activationFailed,
  });

  final String connecting;
  final String connected;
  final String saved;
  final String unreachable;

  /// What a probe refused for a server set to Always use Tailscale says,
  /// while Tailscale isn't connected, when the build lacks it and when it
  /// has no route to the address.
  final String tailscaleAlwaysNotConnected;
  final String tailscaleAlwaysNotInBuild;
  final String tailscaleAlwaysNoRoute;
  final String tailscaleNotAllowed;

  /// The same for one refused because the saved servers could not be read.
  final String savedServersUnread;
  final String persistenceFailed;
  final String activationFailed;

  /// What a probe that failed with [error] says.
  String probeFailed(Object? error) =>
      whenAlwaysRefused(
        error,
        notConnected: tailscaleAlwaysNotConnected,
        notInBuild: tailscaleAlwaysNotInBuild,
        noRoute: tailscaleAlwaysNoRoute,
        notAllowed: tailscaleNotAllowed,
        listUnread: savedServersUnread,
      ) ??
      unreachable;
}

@immutable
final class _HermesConnectionState {
  const _HermesConnectionState({
    this.operation = HermesConnectionOperation.idle,
    this.attempt = const ConnectionAttemptState.idle(),
    this.validationIssue,
    this.apiKeyDirty = false,
    this.sessionKeyDirty = false,
    this.desktopCredentialsDirty = false,
    this.accessHeadersDirty = false,
    this.nameDirty = false,
    this.showMemoryKey = false,
  });

  static const Object _unchanged = Object();

  final HermesConnectionOperation operation;
  final ConnectionAttemptState attempt;
  final HermesConnectionValidationIssue? validationIssue;
  final bool apiKeyDirty;
  final bool sessionKeyDirty;
  final bool desktopCredentialsDirty;
  final bool accessHeadersDirty;
  final bool nameDirty;
  final bool showMemoryKey;

  _HermesConnectionState copyWith({
    HermesConnectionOperation? operation,
    ConnectionAttemptState? attempt,
    Object? validationIssue = _unchanged,
    bool? apiKeyDirty,
    bool? sessionKeyDirty,
    bool? desktopCredentialsDirty,
    bool? accessHeadersDirty,
    bool? nameDirty,
    bool? showMemoryKey,
  }) => _HermesConnectionState(
    operation: operation ?? this.operation,
    attempt: attempt ?? this.attempt,
    validationIssue: identical(validationIssue, _unchanged)
        ? this.validationIssue
        : validationIssue as HermesConnectionValidationIssue?,
    apiKeyDirty: apiKeyDirty ?? this.apiKeyDirty,
    sessionKeyDirty: sessionKeyDirty ?? this.sessionKeyDirty,
    desktopCredentialsDirty:
        desktopCredentialsDirty ?? this.desktopCredentialsDirty,
    accessHeadersDirty: accessHeadersDirty ?? this.accessHeadersDirty,
    nameDirty: nameDirty ?? this.nameDirty,
    showMemoryKey: showMemoryKey ?? this.showMemoryKey,
  );
}

/// Host fields stay editable while a probe or save runs. Only the operation
/// that still owns the draft may publish a result or clear those fields.
abstract class HermesConnectionWorkflow {
  HermesConnectionWorkflow({
    required HermesConnectionGateway gateway,
    String? connectionId,
  }) : _gateway = gateway,
       _connectionId = connectionId;

  final HermesConnectionGateway _gateway;
  String? _connectionId;
  HermesConnectionForm get form;
  void useSuggestedName(String suggestion);
  void resetPersistedFields(HermesConfig config);
  void notifyListeners();

  _HermesConnectionState _state = const _HermesConnectionState();
  bool _isDisposed = false;
  int _operationEpoch = 0;

  HermesConnectionOperation get operation => _state.operation;
  ConnectionAttemptState get attempt => _state.attempt;
  HermesConnectionValidationIssue? get validationIssue =>
      _state.validationIssue;
  bool get apiKeyDirty => _state.apiKeyDirty;
  bool get sessionKeyDirty => _state.sessionKeyDirty;
  bool get desktopCredentialsDirty => _state.desktopCredentialsDirty;
  bool get accessHeadersDirty => _state.accessHeadersDirty;
  bool get nameDirty => _state.nameDirty;
  bool get showMemoryKey => _state.showMemoryKey;

  /// The saved connection this draft edits; null until a new one is saved.
  String? get connectionId => _connectionId;
  void reportFailure(String message) {
    _publish(
      _state.copyWith(
        operation: HermesConnectionOperation.idle,
        attempt: ConnectionAttemptState.failed(message),
      ),
    );
  }

  bool draftIsUsable(HermesConfig saved) => _validate(saved) == null;

  bool needsPlainHttpConsent(HermesConfig saved) =>
      !buildDraft(saved).config.mayUsePlainHttp;

  HermesConnectionDraft buildDraft(HermesConfig saved) =>
      buildHermesConnectionDraft(saved, form);

  void setShowMemoryKey(bool value) {
    if (showMemoryKey == value) return;
    _publish(_state.copyWith(showMemoryKey: value));
  }

  Future<bool> testConnection({
    required HermesConfig saved,
    required HermesConnectionMessages messages,
  }) async {
    if (operation.isBusy) return false;
    final draft = _validatedDraft(saved);
    if (draft == null) return false;
    final operationEpoch = _beginOperation(
      HermesConnectionOperation.testing,
      attempt: ConnectionAttemptState.connecting(messages.connecting),
    );
    if (operationEpoch == null) return false;

    bool reachable;
    Object? failure;
    try {
      reachable = await refusingAlways(() => _gateway.probe(draft.config));
    } catch (error) {
      reachable = false;
      failure = error;
    }
    if (reachable) await _suggestName(operationEpoch, draft.config);
    _publishIfOwned(
      operationEpoch,
      _state.copyWith(
        operation: HermesConnectionOperation.idle,
        attempt: reachable
            ? ConnectionAttemptState.connected(messages.connected)
            : ConnectionAttemptState.failed(messages.probeFailed(failure)),
      ),
    );
    return reachable;
  }

  /// After a successful probe, fills the name with the server's suggestion
  /// unless the user has typed one. The suggestion is part of the next save.
  Future<void> _suggestName(int operationEpoch, HermesConfig probed) async {
    if (!_ownsOperation(operationEpoch) || !_acceptsNameSuggestion) return;
    String? suggestion;
    try {
      suggestion = await _gateway.suggestDisplayName(probed);
    } catch (_) {
      suggestion = null;
    }
    if (suggestion == null ||
        !_ownsOperation(operationEpoch) ||
        !_acceptsNameSuggestion) {
      return;
    }
    useSuggestedName(suggestion);
    _publish(_state.copyWith(nameDirty: true));
  }

  bool get _acceptsNameSuggestion =>
      form.name.trim().isEmpty ||
      form.nameSource != HermesConnectionNameSource.user;

  Future<bool> save(
    HermesConfig saved, {
    required HermesConnectionMessages messages,
  }) async {
    if (operation.isBusy) return false;
    final draft = _validatedDraft(saved);
    if (draft == null) return false;
    final operationEpoch = _beginOperation(HermesConnectionOperation.saving);
    if (operationEpoch == null) return false;

    try {
      final savedId = await _gateway.persist(draft);
      _connectionId ??= savedId;
      if (!_ownsOperation(operationEpoch)) return true;
      _acceptPersistedDraft(
        operationEpoch,
        persistedConfig: draft.config,
        attempt: ConnectionAttemptState.connected(messages.saved),
      );
      return true;
    } catch (_) {
      _publishIfOwned(
        operationEpoch,
        _state.copyWith(
          operation: HermesConnectionOperation.idle,
          attempt: ConnectionAttemptState.failed(messages.persistenceFailed),
        ),
      );
      return false;
    }
  }

  Future<HermesConnectionResult> finishOnboarding({
    required HermesConfig saved,
    required HermesConnectionMessages messages,
  }) async {
    if (operation.isBusy) {
      return const HermesConnectionResult(HermesConnectionOutcome.ignored);
    }
    final draft = _validatedDraft(saved);
    if (draft == null) {
      return const HermesConnectionResult(
        HermesConnectionOutcome.validationFailed,
      );
    }

    final operationEpoch = _beginOperation(
      HermesConnectionOperation.finishing,
      attempt: ConnectionAttemptState.connecting(messages.connecting),
    );
    if (operationEpoch == null) {
      return const HermesConnectionResult(HermesConnectionOutcome.ignored);
    }

    try {
      final reachable = await refusingAlways(
        () => _gateway.probe(draft.config),
      );
      if (!_ownsOperation(operationEpoch)) {
        return const HermesConnectionResult(HermesConnectionOutcome.ignored);
      }
      if (!reachable) {
        _publish(
          _state.copyWith(
            operation: HermesConnectionOperation.idle,
            attempt: ConnectionAttemptState.failed(messages.unreachable),
          ),
        );
        return const HermesConnectionResult(
          HermesConnectionOutcome.unreachable,
        );
      }
    } catch (error) {
      if (!_ownsOperation(operationEpoch)) {
        return const HermesConnectionResult(HermesConnectionOutcome.ignored);
      }
      _publish(
        _state.copyWith(
          operation: HermesConnectionOperation.idle,
          attempt: ConnectionAttemptState.failed(messages.probeFailed(error)),
        ),
      );
      return HermesConnectionResult(HermesConnectionOutcome.unreachable, error);
    }

    _publish(
      _state.copyWith(
        attempt: ConnectionAttemptState.connected(messages.connected),
      ),
    );

    // Onboarding has no name field: name the first connection after what the
    // server reports, when it reports anything.
    await _suggestName(operationEpoch, draft.config);
    if (!_ownsOperation(operationEpoch)) {
      return const HermesConnectionResult(HermesConnectionOutcome.ignored);
    }
    final committed = nameDirty ? buildDraft(saved) : draft;

    try {
      await _gateway.commitOnboarding(
        committed,
        isCurrent: () => _ownsOperation(operationEpoch),
      );
      if (!_ownsOperation(operationEpoch)) {
        return const HermesConnectionResult(HermesConnectionOutcome.ignored);
      }
    } on HermesConnectionCommitCancelled {
      return const HermesConnectionResult(HermesConnectionOutcome.ignored);
    } on HermesConnectionCommitException catch (failure) {
      final rollbackFailed =
          failure.stage == HermesConnectionCommitStage.rollback;
      if (rollbackFailed) _logCommitFailure(failure);
      if (!_ownsOperation(operationEpoch)) {
        return rollbackFailed
            ? HermesConnectionResult(
                HermesConnectionOutcome.activationFailed,
                failure.rollbackError ?? failure.error,
              )
            : const HermesConnectionResult(HermesConnectionOutcome.ignored);
      }
      if (failure.stage == HermesConnectionCommitStage.persistence) {
        _publish(
          _state.copyWith(
            operation: HermesConnectionOperation.idle,
            attempt: ConnectionAttemptState.failed(messages.persistenceFailed),
          ),
        );
        return HermesConnectionResult(
          HermesConnectionOutcome.persistenceFailed,
          failure.error,
        );
      }
      if (!rollbackFailed) _logCommitFailure(failure);
      _publish(
        _state.copyWith(
          operation: HermesConnectionOperation.idle,
          attempt: ConnectionAttemptState.failed(messages.activationFailed),
        ),
      );
      return HermesConnectionResult(
        HermesConnectionOutcome.activationFailed,
        failure.rollbackError ?? failure.error,
      );
    }

    _acceptPersistedDraft(operationEpoch, persistedConfig: committed.config);
    return const HermesConnectionResult(HermesConnectionOutcome.success);
  }

  void _logCommitFailure(HermesConnectionCommitException failure) {
    DebugLogger.error(
      'onboarding-failed',
      scope: 'hermes/onboarding',
      data: {
        'stage': failure.stage.name,
        'errorType': failure.error.runtimeType.toString(),
        if (failure.rollbackError != null)
          'rollbackErrorType': failure.rollbackError.runtimeType.toString(),
      },
    );
  }

  HermesConnectionDraft? _validatedDraft(HermesConfig saved) {
    final issue = _validate(saved);
    if (issue != null) {
      _publish(_state.copyWith(validationIssue: issue));
      return null;
    }
    _state = _state.copyWith(validationIssue: null);
    return buildDraft(saved);
  }

  HermesConnectionValidationIssue? _validate(HermesConfig saved) =>
      validateHermesConnectionForm(saved, form);

  int? _beginOperation(
    HermesConnectionOperation operation, {
    ConnectionAttemptState? attempt,
  }) {
    if (_state.operation.isBusy || _isDisposed) return null;
    final epoch = ++_operationEpoch;
    _publish(
      _state.copyWith(
        operation: operation,
        attempt: attempt ?? const ConnectionAttemptState.idle(),
        validationIssue: null,
      ),
    );
    return epoch;
  }

  bool _ownsOperation(int epoch) => !_isDisposed && epoch == _operationEpoch;

  bool _publishIfOwned(int epoch, _HermesConnectionState next) {
    if (!_ownsOperation(epoch)) return false;
    _publish(next);
    return true;
  }

  void cancelPendingOnboarding() {
    if (operation != HermesConnectionOperation.finishing) return;
    _operationEpoch++;
    _publish(
      _state.copyWith(
        operation: HermesConnectionOperation.idle,
        attempt: const ConnectionAttemptState.idle(),
      ),
    );
  }

  void _acceptPersistedDraft(
    int operationEpoch, {
    required HermesConfig persistedConfig,
    ConnectionAttemptState? attempt,
  }) {
    if (!_ownsOperation(operationEpoch)) return;
    resetPersistedFields(persistedConfig);
    _publish(
      _state.copyWith(
        operation: HermesConnectionOperation.idle,
        attempt: attempt,
        validationIssue: null,
        apiKeyDirty: false,
        sessionKeyDirty: false,
        desktopCredentialsDirty: false,
        accessHeadersDirty: false,
        nameDirty: false,
      ),
    );
  }

  void markDraftChanged({
    bool? apiKeyDirty,
    bool? sessionKeyDirty,
    bool? desktopCredentialsDirty,
    bool? accessHeadersDirty,
    bool? nameDirty,
  }) {
    if (_state.operation.isBusy) _operationEpoch++;
    _publish(
      _state.copyWith(
        validationIssue: null,
        operation: HermesConnectionOperation.idle,
        attempt: const ConnectionAttemptState.idle(),
        apiKeyDirty: apiKeyDirty,
        sessionKeyDirty: sessionKeyDirty,
        desktopCredentialsDirty: desktopCredentialsDirty,
        accessHeadersDirty: accessHeadersDirty,
        nameDirty: nameDirty,
      ),
    );
  }

  void _publish(_HermesConnectionState next) {
    if (_isDisposed) return;
    _state = next;
    notifyListeners();
  }

  void close() {
    _isDisposed = true;
    _operationEpoch++;
  }
}
