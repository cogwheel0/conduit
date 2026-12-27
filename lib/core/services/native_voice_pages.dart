part of 'native_sheet_hydration_service.dart';

/// Auto-Send on the Voice page: a tap sets the switch that was shown, the
/// Open WebUI account's or the device's.
const nativeAccountAutoSendId = 'stt-auto-send-account';
const nativeDeviceAutoSendId = 'stt-auto-send-device';

NativeSheetItemConfig buildNativeAutoSendItem(
  AppLocalizations l10n,
  AutoSendSwitch shown,
) => NativeSheetItemConfig(
  id: shown.account ? nativeAccountAutoSendId : nativeDeviceAutoSendId,
  title: l10n.voiceAutoSend,
  sfSymbol: 'paperplane',
  kind: NativeSheetItemKind.toggle,
  value: shown.on ?? false,
  disabled: shown.on == null,
);

/// Auto-Playback Response on the Voice page, set as Auto-Send is.
const nativeAccountReadFinishedId = 'tts-read-finished-account';
const nativeDeviceReadFinishedId = 'tts-read-finished-device';

NativeSheetItemConfig buildNativeReadFinishedItem(
  AppLocalizations l10n,
  AccountOrDeviceSwitch shown,
) => NativeSheetItemConfig(
  id: shown.account ? nativeAccountReadFinishedId : nativeDeviceReadFinishedId,
  title: l10n.readFinishedAnswers,
  subtitle: l10n.readFinishedAnswersDescription,
  sfSymbol: 'play.circle',
  kind: NativeSheetItemKind.toggle,
  value: shown.on ?? false,
  disabled: shown.on == null,
);

/// Sets the switch of row [id], the account's or the device's as it was shown.
Future<void> setNativeVoiceSwitch(
  T Function<T>(ProviderListenable<T> provider) read,
  String id,
  bool on,
) => switch (id) {
  nativeAccountAutoSendId || nativeDeviceAutoSendId =>
    read(dictationAutoSendProvider.notifier)
        .set(on, account: id == nativeAccountAutoSendId),
  _ => read(readFinishedAnswersProvider.notifier)
      .set(on, account: id == nativeAccountReadFinishedId),
};

extension _NativeVoicePages on NativeSheetHydrationService {
  /// The Voice pages, with [detailId] as the one patched: iOS redraws only
  /// the page a patch is for, so the page on screen must be that one.
  ///
  /// The Voice provider page shows no speech voices, so it is patched alone
  /// and at once: waiting for the voices would let the patch land over text
  /// the user is typing. The Voice page redraws itself when it reappears.
  Future<void> _hydrateNativeVoiceDetail(
    AppLocalizations l10n, {
    required String detailId,
  }) async {
    final providerOnly = detailId == NativeSheetRoutes.voiceProvider;
    final ttsVoices = providerOnly
        ? const <Map<String, dynamic>>[]
        : await _loadNativeTtsVoices(_ref.read(appSettingsProvider));
    // Read after the wait: a row can have been changed during it.
    final appSettings = _ref.read(appSettingsProvider);
    final nativeAudio = buildNativeAudioSheetParts(
      l10n,
      appSettings,
      ttsVoices: ttsVoices,
      voiceProviderCandidates:
          (_ref.read(directConnectionProfilesProvider).value ?? const [])
              .where(canBeVoiceProvider)
              .toList(growable: false),
      serverOffersVoiceChoice:
          _ref.read(serverSpeechProviderProvider)?.offersVoiceChoice ?? false,
      autoSend: providerOnly
          ? null
          : buildNativeAutoSendItem(l10n, _followAutoSend()),
      readFinished: providerOnly
          ? null
          : buildNativeReadFinishedItem(
              l10n,
              _ref.read(readFinishedAnswersSwitchProvider),
            ),
      // The provider's page shows no engines.
      availability: providerOnly
          ? const NativeVoiceEngineAvailability()
          : readNativeVoiceEngineAvailability(_ref.read),
    );
    if (providerOnly) {
      return _applyNativeDetail(nativeAudio.voiceProviderDetail);
    }
    final pages = [
      NativeSheetDetailConfig(
        id: NativeSheetRoutes.voice,
        title: l10n.voice,
        discardPrompt: nativeDiscardPrompt(l10n),
        sections: nativeAudio.mainSections,
      ),
      nativeAudio.voicePickerDetail,
      nativeAudio.voiceProviderDetail,
    ];
    final patched = pages.firstWhere(
      (page) => page.id == detailId,
      orElse: () => pages.first,
    );
    await _applyNativeDetail(
      patched,
      detailSheets: [
        for (final page in pages)
          if (page.id != patched.id) page,
      ],
    );
  }

  Future<List<Map<String, dynamic>>> _loadNativeTtsVoices(
    AppSettings appSettings,
  ) async {
    try {
      final ttsService = _ref.read(textToSpeechServiceProvider);
      await ttsService.updateSettings(engine: appSettings.ttsEngine);
      return await ttsService.getAvailableVoices();
    } catch (error, stackTrace) {
      DebugLogger.warning(
        'native-tts-voices-load-failed',
        scope: 'native-sheet',
        data: {'error': error, 'stackTrace': stackTrace},
      );
      return const <Map<String, dynamic>>[];
    }
  }

  /// The Auto-Send switch to show on Voice, which is drawn again when it
  /// changes: the account's is read anew as the page opens, and which switch
  /// counts can turn out later.
  AutoSendSwitch _followAutoSend() {
    // Left while its voices loaded.
    if (!_voiceOnScreen) return _ref.read(dictationAutoSendSwitchProvider);
    if (_autoSend == null) {
      readAccountSwitchesAnew(_ref.invalidate);
      // Not this service's own listener, which pauses while nobody watches it.
      _autoSend = _ref.container.listen(
        dictationAutoSendSwitchProvider,
        (_, _) => unawaited(hydrateDetail(NativeSheetRoutes.voice)),
      );
      _readFinished = _ref.container.listen(
        readFinishedAnswersSwitchProvider,
        (_, _) => unawaited(hydrateDetail(NativeSheetRoutes.voice)),
      );
      _previewAllowed = _ref.container.listen(
        voiceSamplesAllowedProvider,
        (_, _) => unawaited(hydrateDetail(NativeSheetRoutes.voice)),
      );
    }
    return _autoSend!.read();
  }

  void _stopFollowingAutoSend() {
    _voiceOnScreen = false;
    _autoSend?.close();
    _autoSend = null;
    _readFinished?.close();
    _readFinished = null;
    _previewAllowed?.close();
    _previewAllowed = null;
  }
}
