import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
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
/// model that would answer.
typedef DictationTarget = ({
  ComposerDraftContext draft,
  Object conversation,
  String? modelId,
});

DictationTarget dictationTarget(ComposerDraftRead read) => (
  draft: read(composerDraftContextProvider),
  conversation: read(chatPicksSessionProvider),
  modelId: read(selectedModelProvider)?.id,
);

/// The Interface settings of the Open WebUI account in charge, null when
/// there is none.
final _accountInterfaceSettingsProvider = FutureProvider<InterfaceSettings?>((
  ref,
) async {
  final api = ref.watch(apiServiceProvider);
  if (api == null ||
      !ref.watch(isAuthenticatedProvider2) ||
      ref.watch(primaryAccountKindProvider) != PrimaryAccountKind.openWebUi) {
    return null;
  }
  final settings = await ref.watch(rawUserSettingsProvider.future);
  final server = await api.getServerInterfaceDefaults();
  return InterfaceSettings.fromUserSettings(
    settings,
    serverDefaults: server.ui,
  );
});

/// Auto-Send for dictation: the account's own setting, which the web client
/// and the Mac use too, or this device's where no Open WebUI account is in
/// charge. Off while the account's isn't known: nothing goes out unasked.
final dictationAutoSendProvider = NotifierProvider<DictationAutoSend, bool>(
  DictationAutoSend.new,
);

class DictationAutoSend extends Notifier<bool> {
  @override
  bool build() {
    final here = ref.watch(
      appSettingsProvider.select((settings) => settings.voiceAutoSendFinal),
    );
    final account = ref.watch(_accountInterfaceSettingsProvider);
    if (!account.hasValue || account.isReloading || account.hasError) {
      return false;
    }
    return account.value?[InterfaceSwitch.speechAutoSend] ?? here;
  }

  /// Switches it where it is read from, and completes once it is read back.
  Future<void> set(bool on) async {
    final account = await ref.read(_accountInterfaceSettingsProvider.future);
    if (account == null) {
      return ref.read(appSettingsProvider.notifier).setVoiceAutoSendFinal(on);
    }
    final api = ref.read(apiServiceProvider);
    if (api == null) throw StateError('No API service available');
    await api.updateUserInterfaceSettings(
      InterfaceSettingsChange(switches: {InterfaceSwitch.speechAutoSend: on}),
    );
    ref.invalidate(rawUserSettingsProvider);
    await ref.read(_accountInterfaceSettingsProvider.future);
  }
}
