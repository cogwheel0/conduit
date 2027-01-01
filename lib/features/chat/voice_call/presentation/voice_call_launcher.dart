import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/providers/app_providers.dart';

import '../../../../shared/services/navigation_service.dart';
import '../../../navigation/providers/conversation_selection_provider.dart';
import '../../../navigation/providers/sidebar_providers.dart';
import '../../voice_mode/chat_voice_mode_controller.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show EarlierMessagesYes, requireEarlierMessagesSent;
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit/platform/way_to_chat.dart';

/// A voice call that did not start. [kind] says why, so a host can show it in
/// the user's language (see `voiceModeErrorText`); [message] is the log text.
class VoiceCallStartException implements Exception {
  const VoiceCallStartException({
    required this.kind,
    required this.message,
    this.refusal,
  });

  VoiceCallStartException.refused(VoiceCallRefusal this.refusal)
    : kind = ChatVoiceModeError.message,
      message = refusal.name;

  final ChatVoiceModeError? kind;

  /// When the call was refused before it started, why.
  final VoiceCallRefusal? refusal;
  final String message;

  /// Whether the call would have run unseen, under something that stays open.
  /// The app has said so ([clearWayToChat]).
  bool get chatCovered => refusal == VoiceCallRefusal.chatCovered;

  @override
  String toString() => message;
}

/// Unified launcher for all voice-call entry points.
class VoiceCallLauncher {
  VoiceCallLauncher(this._ref);

  final Ref _ref;

  /// [agreed] is the person's yes to what a call in the open chat takes along.
  /// [asked] is the request it comes with from outside the app: nothing starts
  /// once something else took its place. [byAssistant], the Android assistant,
  /// Siri or a Shortcut asked for it.
  Future<void> launch({
    required bool startNewConversation,
    EarlierMessagesYes? agreed,
    FrontRequest? asked,
    bool byAssistant = false,
  }) async {
    bool overtaken() => asked != null && gaveWay(_ref.read, asked);
    // Another account can come in charge during the waits below: the call is
    // the one's it was asked for under.
    final accounts = chatAccountsNow(_ref.read);
    _refuseOpenLibreChatChat(startNewConversation);
    final eligibility = await resolveVoiceCallEligibility(
      _ref,
      newChat: startNewConversation,
    );
    if (overtaken()) return;
    if (!eligibility.canStart) {
      throw VoiceCallStartException.refused(eligibility.refusal!);
    }
    // A call in the open chat sends all that was said in it.
    if (!startNewConversation) requireEarlierMessagesSent(_ref, agreed);

    final socketService = _ref.read(socketServiceProvider);
    if (socketService != null && !socketService.isConnected) {
      unawaited(socketService.connect());
    }

    if (!await clearWayToChat()) {
      throw VoiceCallStartException.refused(VoiceCallRefusal.chatCovered);
    }
    if (overtaken()) return;
    if (!NavigationService.isChatOnTop) {
      await NavigationService.navigateToChat();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (overtaken()) return;
    _ref.read(sidebarOverlayDismissRequestProvider.notifier).request();

    // A LibreChat chat may have opened during the waits above; the
    // controller reads the open chat as it starts.
    _refuseOpenLibreChatChat(startNewConversation);
    // Asked again before the microphone opens: starting takes its time.
    var covered = false;
    bool inSight() =>
        !overtaken() && !(covered = !NavigationService.closeOverChat());
    // What waits would come up over the call.
    final requests = _ref.read(frontRequestsProvider);
    if (asked == null) requests.ask();
    final result = await _ref
        .read(chatVoiceModeControllerProvider.notifier)
        .start(
          shouldStart: inSight,
          onAdmitted: () {
            if (!startNewConversation) return;
            // One still loading would open over the call's new chat.
            final moved = requests.moving();
            _ref.read(conversationSelectionProvider.notifier).cancel();
            moved();
          },
          startNewConversation: startNewConversation,
          admittedModel: eligibility.model!,
          accounts: accounts,
          agreed: agreed,
          holdToTalk: _ref.read(appSettingsProvider).voiceHoldToTalk,
          oneAnswer:
              byAssistant &&
              _ref.read(appSettingsProvider).assistantCallEndsAfterAnswer,
        );
    if (covered && result == ChatVoiceModeStartResult.cancelled) {
      sayWhatIsOpen();
      throw VoiceCallStartException.refused(VoiceCallRefusal.chatCovered);
    }
    // Ended while it started: by the user, or with its account.
    if (result == ChatVoiceModeStartResult.cancelled) return;
    final snapshot = _ref.read(chatVoiceModeControllerProvider);
    if (!snapshot.launchSucceeded(result)) {
      throw VoiceCallStartException(
        kind: snapshot.errorKind,
        message: snapshot.errorMessage ?? 'Unable to start a voice call.',
        refusal: snapshot.refusal,
      );
    }
  }

  void _refuseOpenLibreChatChat(bool startNewConversation) {
    if (!voiceCallConversationAllowed(
      startNewConversation: startNewConversation,
      libreChatConversation: isLibreChatConversation(
        _ref.read(activeConversationProvider),
      ),
    )) {
      throw VoiceCallStartException.refused(
        VoiceCallRefusal.backendUnsupported,
      );
    }
  }
}

final voiceCallLauncherProvider = Provider<VoiceCallLauncher>((ref) {
  return VoiceCallLauncher(ref);
});
