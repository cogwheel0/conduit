import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/database/account_storage_isolation.dart'
    show conversationUsesOpenWebUiStorage;
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/riverpod.dart';

/// Whether a dictation that has ended sends its message (Auto-Send): it was
/// dictated into the message box, which held [base] before, it was not
/// [cancelled], and [text], what the box holds now, has new words.
///
/// `dictation_auto_send.json` has the cases; the Mac runs them against its
/// own copy.
bool sendsDictation({
  required String? base,
  required String text,
  required bool cancelled,
  required bool autoSend,
}) =>
    autoSend &&
    !cancelled &&
    base != null &&
    text.trim().isNotEmpty &&
    text.trim() != base.trim();

/// What words are spoken for: the draft with its account and chat, the
/// conversation on screen (two empty ones have the same draft), and the
/// model that would answer, by its service too: two may use one id.
typedef DictationTarget = ({
  ComposerDraftContext draft,
  Object conversation,
  String? modelId,
  ModelService? service,
});

DictationTarget dictationTarget(ComposerDraftRead read) {
  final model = read(selectedModelProvider);
  return (
    draft: read(composerDraftContextProvider),
    conversation: read(chatPicksSessionProvider.notifier).conversation,
    modelId: model?.id,
    service: model == null ? null : ModelService.of(model),
  );
}

/// The Open WebUI account's Interface settings, null while it is not signed in.
final _accountInterfaceSettingsProvider = FutureProvider<InterfaceSettings?>((
  ref,
) async {
  final api = ref.watch(apiServiceProvider);
  if (api == null || !ref.watch(isAuthenticatedProvider2)) return null;
  final settings = await ref.watch(rawUserSettingsProvider.future);
  final server = await api.getServerInterfaceDefaults();
  return InterfaceSettings.fromUserSettings(
    settings,
    serverDefaults: server.ui,
  );
});

/// Whether the open chat, or a new one with the model chosen for it, is an
/// Open WebUI account's, signed in yet or not. The open chat's own model says
/// so: the selected one is still the last chat's while this one's loads. With
/// neither it is the Chats tab's account that counts, if there is one or may
/// be.
bool _isAccountChat(FeatureAvailabilityReader read) {
  final chat = read(activeConversationProvider);
  final model = read(selectedModelProvider);
  if (chat != null) {
    final service = ModelService.saved(chat.model?.trim() ?? '', chat);
    if (service.isOpenWebUi) return conversationUsesOpenWebUiStorage(chat);
    // The account may have a connection of its own: its model says so.
    return model != null &&
        ModelService.of(model) == service &&
        answeredByOpenWebUi(read, model);
  }
  if (model != null) return answeredByOpenWebUi(read, model);
  if (read(primaryAccountKindProvider) != PrimaryAccountKind.openWebUi) {
    return false;
  }
  final server = read(activeServerProvider);
  return server.isLoading || server.hasError || server.value != null;
}

/// Auto-Send for dictation in the open chat. An Open WebUI account's chats go
/// by its own setting, which the web client and the Mac use too, and every
/// other chat by this device's. Off while the account's isn't known: nothing
/// goes out unasked.
final dictationAutoSendProvider = NotifierProvider<DictationAutoSend, bool>(
  DictationAutoSend.new,
);

class DictationAutoSend extends Notifier<bool> {
  @override
  bool build() {
    if (!_isAccountChat(ref.watch)) {
      return ref.watch(
        appSettingsProvider.select((settings) => settings.voiceAutoSendFinal),
      );
    }
    final account = ref.watch(_accountInterfaceSettingsProvider);
    return currentServerAnswer(account)?[InterfaceSwitch.speechAutoSend] ??
        false;
  }

  /// Switches it where it is read from, and completes once it is read back.
  Future<void> set(bool on) async {
    if (!_isAccountChat(ref.read)) {
      return ref.read(appSettingsProvider.notifier).setVoiceAutoSendFinal(on);
    }
    final api = ref.read(apiServiceProvider);
    if (api == null || !ref.read(isAuthenticatedProvider2)) {
      throw StateError('No account is signed in');
    }
    await api.updateUserInterfaceSettings(
      InterfaceSettingsChange(switches: {InterfaceSwitch.speechAutoSend: on}),
    );
    ref.invalidate(rawUserSettingsProvider);
    await ref.read(_accountInterfaceSettingsProvider.future);
  }
}
