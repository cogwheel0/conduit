import 'dart:async';

import 'package:clock/clock.dart';
import 'package:riverpod/misc.dart' show Override, ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/models/model.dart';

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/settings_service.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/new_chat_model.dart'
    show draftsModel, waitingModel, waitingModelProvider;
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart'
    show StoredComposerModel;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatModelIsGone, chatTurnModel, folderModelToCome;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady, ChatBackendNotReadyException;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/voice/voice_session.dart';

enum VoiceCallEligibilityReason {
  eligible,
  modelRequired,
  backendInitializing,
  authenticationRequired,
  backendUnavailable,

  /// The model's backend has no voice calls (LibreChat's chats).
  backendUnsupported,

  /// The server has calls switched off for the account.
  notAllowed,
}

/// An open LibreChat chat may have retained a selection from another backend.
/// Starting a new chat does not use the open conversation.
bool voiceCallConversationAllowed({
  required bool startNewConversation,
  required bool libreChatConversation,
}) => startNewConversation || !libreChatConversation;

@immutable
class VoiceCallEligibility {
  const VoiceCallEligibility._({
    required this.reason,
    required this.model,
    this.refusal,
  });

  const VoiceCallEligibility.eligible(Model model)
    : this._(reason: VoiceCallEligibilityReason.eligible, model: model);

  const VoiceCallEligibility.blocked({
    required VoiceCallEligibilityReason reason,
    required VoiceCallRefusal refusal,
    Model? model,
  }) : this._(
         reason: reason,
         model: model,
         refusal: refusal,
       );

  final VoiceCallEligibilityReason reason;
  final Model? model;

  /// Why the call can't start, for each app to word in its own language.
  final VoiceCallRefusal? refusal;

  bool get canStart => reason == VoiceCallEligibilityReason.eligible;
}

final class VoiceCallEligibilityResolutionCancelled implements Exception {
  const VoiceCallEligibilityResolutionCancelled();
}

/// Resolves voice eligibility from the selected model's trusted transport.
///
/// OpenWebUI models still require an authenticated session. Hermes and
/// device-owned Direct models use app-owned transports and are admitted from
/// their concrete runtime provenance instead of OpenWebUI navigation state.
final voiceCallEligibilityProvider = Provider<VoiceCallEligibility>(
  _voiceCallEligibility,
);

/// The overrides that give a chat session scope its own admission: it reads
/// the scope's selected model, not the root's.
List<Override> chatSessionScopedVoiceCallEligibilityOverrides() => <Override>[
  voiceCallEligibilityProvider.overrideWith(_voiceCallEligibility),
];

VoiceCallEligibility _voiceCallEligibility(Ref ref) =>
    voiceCallEligibilityFor(ref.watch, ref.watch(selectedModelProvider));

/// [voiceCallEligibilityProvider] for a given [model]: a window has one of its
/// own, which need not be the app's selection.
VoiceCallEligibility voiceCallEligibilityFor(
  FeatureAvailabilityReader read,
  Model? model,
) {
  if (model == null) {
    return const VoiceCallEligibility.blocked(
      reason: VoiceCallEligibilityReason.modelRequired,
      refusal: VoiceCallRefusal.modelRequired,
    );
  }

  if (read(reviewerModeProvider)) {
    return VoiceCallEligibility.eligible(model);
  }

  if (isHermesModel(model)) {
    if (read(hermesSecretsLoadingProvider)) {
      return VoiceCallEligibility.blocked(
        reason: VoiceCallEligibilityReason.backendInitializing,
        model: model,
        refusal: VoiceCallRefusal.hermesLoading,
      );
    }
    if (read(hermesConfigProvider).isUsable) {
      return VoiceCallEligibility.eligible(model);
    }
    return VoiceCallEligibility.blocked(
      reason: VoiceCallEligibilityReason.backendUnavailable,
      model: model,
      refusal: VoiceCallRefusal.hermesUnavailable,
    );
  }

  if (isLocallyMintedDirectModel(model)) {
    // The registry mutates in place. Discovery is its reactive invalidation
    // signal when a profile is replaced, disabled, or removed.
    read(directModelDiscoveryProvider);
    final binding = read(directModelRegistryProvider).resolve(model);
    if (binding == null) {
      return VoiceCallEligibility.blocked(
        reason: VoiceCallEligibilityReason.backendUnavailable,
        model: model,
        refusal: VoiceCallRefusal.directUnavailable,
      );
    }
    if (binding.source == DirectModelSource.device) {
      return VoiceCallEligibility.eligible(model);
    }
  }

  // Calls run with Open WebUI, Hermes and Direct models; LibreChat's chats
  // offer none. Say that, rather than ask for an Open WebUI sign-in, which
  // a LibreChat chat does not use.
  if (isLibreChatModel(model)) {
    return VoiceCallEligibility.blocked(
      reason: VoiceCallEligibilityReason.backendUnsupported,
      model: model,
      refusal: VoiceCallRefusal.backendUnsupported,
    );
  }

  if (read(authNavigationStateProvider) ==
      AuthNavigationState.authenticated) {
    return voiceCallAllowedFor(read, model)
        ? VoiceCallEligibility.eligible(model)
        : VoiceCallEligibility.blocked(
            reason: VoiceCallEligibilityReason.notAllowed,
            model: model,
            refusal: VoiceCallRefusal.notAllowed,
          );
  }

  return VoiceCallEligibility.blocked(
    reason: VoiceCallEligibilityReason.authenticationRequired,
    model: model,
    refusal: VoiceCallRefusal.signInRequired,
  );
}

/// Resolves transient startup state before returning the current admission
/// decision. Native entry points can arrive before secure storage, auth, or
/// default-model selection has finished hydrating.
///
/// A call in a [newChat] takes the default where the open chat's own model is
/// gone ([_callModel]).
Future<VoiceCallEligibility> resolveVoiceCallEligibility(
  Ref ref, {
  bool newChat = false,
  Duration readinessTimeout = const Duration(seconds: 3),
  Future<void>? cancellationSignal,
  bool Function()? cancellationRequested,
}) async {
  final cancellation = _VoiceCallEligibilityCancellation(
    signal: cancellationSignal,
    requested: cancellationRequested,
  );
  // As a message from the new chat on show waits for what its draft says, then
  // for its folder's model.
  DateTime? limit;
  while (ref.read(activeConversationProvider) == null) {
    final draft = draftsModel(ref.read);
    if (draft.isAsked) await cancellation.wait(draft.answered);
    if (folderModelToCome(ref.read) case final coming?) {
      await cancellation.wait(coming());
    }
    // The draft's own can still have to be found: the one shown meanwhile is not
    // the call's, and nothing takes the place of one that is gone.
    final own = waitingModel(ref.read);
    if (own == null) break;
    // The model's own time, with nothing taken off for those waits.
    limit ??= clock.now().add(readinessTimeout);
    final asked = _signInStanding(ref);
    final refused = await cancellation.wait(
      _whyNotDraftsModel(ref, own, _remainingReadinessTime(limit)),
    );
    // Said of a model that the box waits for no more, or of another chat's.
    if (waitingModel(ref.read) != own) continue;
    if (refused == null) break;
    if (refused.refusal != VoiceCallRefusal.signInRequired ||
        _remainingReadinessTime(limit) == Duration.zero) {
      return refused;
    }
    if (_signInStanding(ref) != asked) continue;
    // As the app starts, the sign-in may still be read, or its client be made.
    if (asked.state != AuthNavigationState.loading &&
        asked.state != AuthNavigationState.authenticated) {
      return refused;
    }
    await _nextSignInChange(ref, limit, cancellation);
  }
  final deadline = clock.now().add(readinessTimeout);

  while (true) {
    cancellation.throwIfRequested();
    if (_voiceCallNeedsHermesHydration(ref)) {
      final changed = await _waitForHermesStateChange(
        ref,
        deadline,
        cancellation,
      );
      cancellation.throwIfRequested();
      if (!changed && _voiceCallNeedsHermesHydration(ref)) {
        return const VoiceCallEligibility.blocked(
          reason: VoiceCallEligibilityReason.backendInitializing,
          refusal: VoiceCallRefusal.hermesLoading,
        );
      }
      // Re-evaluate selection as well as hydration. The user may have changed
      // backends while native startup was waiting.
      continue;
    }

    final model = ref.read(selectedModelProvider);
    final preferredBackend = ref.read(newChatBackendProvider);
    if (model == null && preferredBackend == PreferredBackend.hermes) {
      if (!ref.read(hermesConfigProvider).isUsable) {
        return const VoiceCallEligibility.blocked(
          reason: VoiceCallEligibilityReason.backendUnavailable,
          refusal: VoiceCallRefusal.hermesUnavailable,
        );
      }
      if (_remainingReadinessTime(deadline) == Duration.zero) {
        return ref.read(voiceCallEligibilityProvider);
      }
      // Hermes selection is independent from optional OpenWebUI auth. Restore
      // it directly so a slow OWUI secure-storage read cannot block a valid
      // Hermes-only native launch.
      await cancellation.wait(
        defaultModelUnread(ref.read)
            ? ref
                  .read(hermesDesktopModelsProvider.future)
                  .timeout(_remainingReadinessTime(deadline))
                  .then<void>((_) {}, onError: (Object _) {})
            : Future<void>.delayed(Duration.zero),
      );
      cancellation.throwIfRequested();
      if (_remainingReadinessTime(deadline) == Duration.zero) {
        return ref.read(voiceCallEligibilityProvider);
      }
      if (ref.read(selectedModelProvider) == null &&
          ref.read(newChatBackendProvider) == PreferredBackend.hermes &&
          ref.read(hermesConfigProvider).isUsable) {
        ref.read(isManualModelSelectionProvider.notifier).set(false);
        ref
            .read(selectedModelProvider.notifier)
            .set(hermesModelForNewChat(ref.read));
      }
      if (ref.read(selectedModelProvider) == null &&
          ref.read(newChatBackendProvider) == PreferredBackend.hermes &&
          ref.read(hermesConfigProvider).isUsable) {
        return ref.read(voiceCallEligibilityProvider);
      }
      continue;
    }
    if (model == null && preferredBackend == PreferredBackend.direct) {
      final restored = await _restorePreferredDeviceDirectModel(
        ref,
        deadline,
        cancellation,
      );
      cancellation.throwIfRequested();
      if (restored) continue;
    }

    if (ref.read(authNavigationStateProvider) == AuthNavigationState.loading &&
        !_callResolvesWithoutOpenWebUiAuth(ref, _callModel(ref, newChat))) {
      final changed = await _waitForOpenWebUiStateChange(
        ref,
        newChat,
        deadline,
        cancellation,
      );
      cancellation.throwIfRequested();
      if (changed) continue;
      return _callEligibility(ref, newChat);
    }

    await _resolveDefaultModelIfNeeded(ref, newChat, deadline, cancellation);
    cancellation.throwIfRequested();
    await _resolvePermissionsIfNeeded(ref, newChat, deadline, cancellation);
    cancellation.throwIfRequested();
    final eligibility = _callEligibility(ref, newChat);
    if (eligibility.canStart ||
        ref.read(authNavigationStateProvider) != AuthNavigationState.loading ||
        _callResolvesWithoutOpenWebUiAuth(ref, _callModel(ref, newChat))) {
      return eligibility;
    }

    final changed = await _waitForOpenWebUiStateChange(
      ref,
      newChat,
      deadline,
      cancellation,
    );
    cancellation.throwIfRequested();
    if (!changed) return _callEligibility(ref, newChat);
  }
}

/// What a refusal for a signed-out server hangs on.
({AuthNavigationState state, bool authenticated, Object? client})
_signInStanding(Ref ref) => (
  state: ref.read(authNavigationStateProvider),
  authenticated: ref.read(isAuthenticatedProvider2),
  client: ref.read(apiServiceProvider),
);

/// Until another [_signInStanding], another model for the new chat's words, or
/// the [limit].
Future<void> _nextSignInChange(
  Ref ref,
  DateTime limit,
  _VoiceCallEligibilityCancellation cancellation,
) async {
  final changed = Completer<void>();
  final watching = [
    for (final provider in <ProviderListenable<Object?>>[
      authNavigationStateProvider,
      isAuthenticatedProvider2,
      apiServiceProvider,
      waitingModelProvider,
      activeConversationProvider,
    ])
      ref.container.listen(provider, (_, _) {
        if (!changed.isCompleted) changed.complete();
      }),
  ];
  try {
    await cancellation.wait(
      changed.future.timeout(_remainingReadinessTime(limit), onTimeout: () {}),
    );
  } finally {
    for (final subscription in watching) {
      subscription.close();
    }
  }
}

/// Why the model [own] of the new chat's draft can't be called [within] this
/// time. Null once it is the one selected, and only then: the call goes to the
/// one selected.
Future<VoiceCallEligibility?> _whyNotDraftsModel(
  Ref ref,
  StoredComposerModel own,
  Duration within,
) async {
  VoiceCallRefusal refusal;
  try {
    await Future.value(chatTurnModel(ref, null)).timeout(within);
    return null;
  } on ChatBackendNotReadyException catch (error) {
    refusal = switch (error.reason) {
      ChatBackendNotReady.openWebUiSignedOut => VoiceCallRefusal.signInRequired,
      ChatBackendNotReady.hermesNotConfigured ||
      ChatBackendNotReady.hermesTurnedOff ||
      ChatBackendNotReady.hermesAwaitsSignIn =>
        VoiceCallRefusal.hermesUnavailable,
      ChatBackendNotReady.libreChatSignedOut =>
        VoiceCallRefusal.backendUnsupported,
      ChatBackendNotReady.modelsUnread => VoiceCallRefusal.modelsUnread,
      _ when DirectModelId.decode(own.id) != null =>
        VoiceCallRefusal.directUnavailable,
      // Not in a list nobody could read is not gone.
      _ when openWebUiModelsUnread(ref.read) => VoiceCallRefusal.modelsUnread,
      _ => VoiceCallRefusal.modelRequired,
    };
  } on Object {
    // Not found in time, or another chat is there by now.
    refusal = VoiceCallRefusal.modelsUnread;
  }
  return VoiceCallEligibility.blocked(
    reason: refusal == VoiceCallRefusal.signInRequired
        ? VoiceCallEligibilityReason.authenticationRequired
        : VoiceCallEligibilityReason.backendUnavailable,
    refusal: refusal,
  );
}

/// The model the call runs on: the one selected or, in a [newChat], the
/// default where the open chat's own is gone, shown still or not.
Model? _callModel(Ref ref, bool newChat) {
  final selected = ref.read(selectedModelProvider);
  if (!newChat) return selected;
  final chat = ref.read(activeConversationProvider);
  return selected == null || chat != null && chatModelIsGone(ref.read, chat)
      ? defaultModelNow(ref.read)
      : selected;
}

VoiceCallEligibility _callEligibility(Ref ref, bool newChat) {
  final model = _callModel(ref, newChat);
  // Nobody can choose from a list that was not read.
  if (model == null &&
      (openWebUiModelsUnread(ref.read) ||
          accountModelsUnreadAndNoneOffered(ref.read))) {
    return const VoiceCallEligibility.blocked(
      reason: VoiceCallEligibilityReason.backendUnavailable,
      refusal: VoiceCallRefusal.modelsUnread,
    );
  }
  return identical(model, ref.read(selectedModelProvider))
      ? ref.read(voiceCallEligibilityProvider)
      : voiceCallEligibilityFor(ref.read, model);
}

/// Whether the current voice launch can become ready without OpenWebUI auth.
///
/// This is also used by cold-start quick actions so accountless transports can
/// proceed while an unrelated OpenWebUI session is still hydrating.
bool voiceCallCanResolveWithoutOpenWebUiAuth(Ref ref) =>
    _callResolvesWithoutOpenWebUiAuth(ref, ref.read(selectedModelProvider));

bool _callResolvesWithoutOpenWebUiAuth(Ref ref, Model? model) {
  if (ref.read(reviewerModeProvider)) return true;

  if (model == null) {
    final preferredBackend = ref.read(newChatBackendProvider);
    if (preferredBackend == PreferredBackend.hermes) return true;
    if (preferredBackend != PreferredBackend.direct) return false;

    final discovery = ref.read(directModelDiscoveryProvider);
    if (discovery.isLoading && !discovery.hasValue) return true;
    final registry = ref.read(directModelRegistryProvider);
    return discovery.value?.models.any((candidate) {
          if (candidate.isHidden) return false;
          return registry.resolve(candidate)?.source ==
              DirectModelSource.device;
        }) ??
        false;
  }
  return !voiceCallUsesOpenWebUiTransport(ref, model);
}

bool voiceCallUsesOpenWebUiTransport(Ref ref, Model model) {
  if (isHermesModel(model)) return false;
  if (!isLocallyMintedDirectModel(model)) return true;
  return ref.read(directModelRegistryProvider).resolve(model)?.source !=
      DirectModelSource.device;
}

bool _voiceCallNeedsHermesHydration(Ref ref) {
  if (!ref.read(hermesSecretsLoadingProvider)) return false;
  final model = ref.read(selectedModelProvider);
  return model != null
      ? isHermesModel(model)
      : ref.read(newChatBackendProvider) == PreferredBackend.hermes;
}

Duration _remainingReadinessTime(DateTime deadline) {
  final remaining = deadline.difference(clock.now());
  return remaining.isNegative ? Duration.zero : remaining;
}

Future<void> _resolveDefaultModelIfNeeded(
  Ref ref,
  bool newChat,
  DateTime deadline,
  _VoiceCallEligibilityCancellation cancellation,
) async {
  cancellation.throwIfRequested();
  if (_callModel(ref, newChat) != null) return;
  Future<void> resolved() => cancellation.wait(
    ref
        .read(defaultModelProvider.future)
        .timeout(_remainingReadinessTime(deadline), onTimeout: () => null),
  );
  if (_remainingReadinessTime(deadline) == Duration.zero) return;
  try {
    await resolved();
    if (_callModel(ref, newChat) == null &&
        await cancellation.wait(
          readAccountModelsAnew(
            ref.read,
            limit: _remainingReadinessTime(deadline),
          ),
        )) {
      await resolved();
    }
  } on VoiceCallEligibilityResolutionCancelled {
    rethrow;
  } catch (_) {
    // The eligibility result below provides the user-facing failure.
  }
}

/// A call started from outside the app can come before the account's
/// permissions: waited for, a call the server has switched off is refused with
/// that reason. Unread in time, they switch nothing off.
Future<void> _resolvePermissionsIfNeeded(
  Ref ref,
  bool newChat,
  DateTime deadline,
  _VoiceCallEligibilityCancellation cancellation,
) async {
  final model = _callModel(ref, newChat);
  if (model == null ||
      isLibreChatModel(model) ||
      !voiceCallUsesOpenWebUiTransport(ref, model) ||
      ref.read(authNavigationStateProvider) !=
          AuthNavigationState.authenticated ||
      accountPermissionsSaid(ref.read)) {
    return;
  }
  final remaining = _remainingReadinessTime(deadline);
  if (remaining == Duration.zero) return;
  try {
    await cancellation.wait(
      ref
          .read(userPermissionsProvider.future)
          .timeout(remaining, onTimeout: () => const {}),
    );
  } on VoiceCallEligibilityResolutionCancelled {
    rethrow;
  } catch (_) {
    // userPermissions has logged the failure.
  }
}

Future<bool> _restorePreferredDeviceDirectModel(
  Ref ref,
  DateTime deadline,
  _VoiceCallEligibilityCancellation cancellation,
) async {
  cancellation.throwIfRequested();
  final remaining = _remainingReadinessTime(deadline);
  if (remaining == Duration.zero) return false;

  DirectModelDiscoveryState discovery;
  try {
    discovery = await cancellation.wait(
      ref.read(directModelDiscoveryProvider.future).timeout(remaining),
    );
  } on VoiceCallEligibilityResolutionCancelled {
    rethrow;
  } catch (_) {
    return false;
  }

  cancellation.throwIfRequested();
  final registry = ref.read(directModelRegistryProvider);
  final candidates = discovery.models
      .where((candidate) {
        if (candidate.isHidden) return false;
        return registry.resolve(candidate)?.source == DirectModelSource.device;
      })
      .toList(growable: false);
  if (candidates.isEmpty || defaultModelUnread(ref.read)) return false;

  final configuredId = ref.read(appSettingsProvider).defaultModel;
  final selected = candidates.firstWhere(
    (candidate) => candidate.id == configuredId,
    orElse: () => candidates.first,
  );
  await cancellation.wait(Future<void>.delayed(Duration.zero));
  cancellation.throwIfRequested();
  if (ref.read(selectedModelProvider) != null ||
      ref.read(appSettingsProvider).defaultModel != configuredId ||
      defaultModelUnread(ref.read) ||
      ref.read(newChatBackendProvider) != PreferredBackend.direct ||
      ref.read(directModelRegistryProvider).resolve(selected)?.source !=
          DirectModelSource.device) {
    return false;
  }
  ref.read(isManualModelSelectionProvider.notifier).set(false);
  ref.read(selectedModelProvider.notifier).set(selected);
  return ref.read(selectedModelProvider)?.id == selected.id;
}

Future<bool> _waitForHermesStateChange(
  Ref ref,
  DateTime deadline,
  _VoiceCallEligibilityCancellation cancellation,
) async {
  cancellation.throwIfRequested();
  if (!_voiceCallNeedsHermesHydration(ref)) return true;

  final completer = Completer<bool>();
  void completeOnChange(Object? previous, Object? next) {
    if (!completer.isCompleted) completer.complete(true);
  }

  final subscriptions = <ProviderSubscription<Object?>>[
    ref.listen<bool>(hermesSecretsLoadingProvider, completeOnChange),
    ref.listen<Model?>(selectedModelProvider, completeOnChange),
    ref.listen<PreferredBackend>(newChatBackendProvider, completeOnChange),
  ];
  final timer = Timer(_remainingReadinessTime(deadline), () {
    if (!completer.isCompleted) completer.complete(false);
  });
  if (!_voiceCallNeedsHermesHydration(ref) && !completer.isCompleted) {
    completer.complete(true);
  }

  try {
    return await cancellation.wait(completer.future);
  } finally {
    timer.cancel();
    for (final subscription in subscriptions) {
      subscription.close();
    }
  }
}

Future<bool> _waitForOpenWebUiStateChange(
  Ref ref,
  bool newChat,
  DateTime deadline,
  _VoiceCallEligibilityCancellation cancellation,
) async {
  cancellation.throwIfRequested();
  bool ready() =>
      ref.read(authNavigationStateProvider) != AuthNavigationState.loading ||
      _callResolvesWithoutOpenWebUiAuth(ref, _callModel(ref, newChat));
  if (ready()) return true;

  final completer = Completer<bool>();
  void completeOnChange(Object? previous, Object? next) {
    if (!completer.isCompleted) completer.complete(true);
  }

  final subscriptions = <ProviderSubscription<Object?>>[
    ref.listen<AuthNavigationState>(
      authNavigationStateProvider,
      completeOnChange,
    ),
    ref.listen<Model?>(selectedModelProvider, completeOnChange),
    ref.listen<PreferredBackend>(newChatBackendProvider, completeOnChange),
  ];
  final timer = Timer(_remainingReadinessTime(deadline), () {
    if (!completer.isCompleted) completer.complete(false);
  });
  if (ready() && !completer.isCompleted) completer.complete(true);

  try {
    return await cancellation.wait(completer.future);
  } finally {
    timer.cancel();
    for (final subscription in subscriptions) {
      subscription.close();
    }
  }
}

final class _VoiceCallEligibilityCancellation {
  const _VoiceCallEligibilityCancellation({this.signal, this.requested});

  final Future<void>? signal;
  final bool Function()? requested;

  void throwIfRequested() {
    if (requested?.call() ?? false) {
      throw const VoiceCallEligibilityResolutionCancelled();
    }
  }

  Future<T> wait<T>(Future<T> operation) async {
    throwIfRequested();
    final cancellationSignal = signal;
    if (cancellationSignal == null) return operation;
    return Future.any<T>([
      operation,
      cancellationSignal.then<T>(
        (_) => throw const VoiceCallEligibilityResolutionCancelled(),
      ),
    ]);
  }
}
