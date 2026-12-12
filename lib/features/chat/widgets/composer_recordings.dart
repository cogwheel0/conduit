import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart'
    show ComposerRecordingFailure, ComposerRecordingFailureNote;
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';
import 'package:share_plus/share_plus.dart';

import '../../../core/services/ios_native_dropdown_bridge.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../providers/composer_draft_provider.dart';
import '../services/native_stt_service.dart';

final composerRecordingsProvider = StreamProvider.autoDispose
    .family<List<ComposerRecording>, ComposerDraftContext>((ref, owner) {
      if (owner.temporary || owner.store == null) return Stream.value(const []);
      return owner.store!.recordings.watch(owner.scope, owner.chatId);
    });

/// What went wrong with [owner]'s recordings, from the core: what every UI
/// shows beside them.
final composerRecordingFailuresProvider = StreamProvider.autoDispose
    .family<Map<String, ComposerRecordingFailureNote>, ComposerDraftContext>((
      ref,
      owner,
    ) {
      if (owner.temporary || owner.store == null) return Stream.value(const {});
      return owner.store!.recordings.watchFailures(owner.scope, owner.chatId);
    });

final recordingShareProvider =
    Provider<Future<ShareResult> Function(ShareParams)>(
      (_) => SharePlus.instance.share,
    );

enum _RecordingError { export, transcription, discard, capture }

/// Recoverable audio is part of the unsent draft, never chat history. Keying
/// this widget by its owner also retires pending transcription UI when
/// the user changes chats or accounts.
class ComposerRecordings extends ConsumerStatefulWidget {
  const ComposerRecordings({
    super.key,
    required this.owner,
    required this.onInsert,
    this.activeId,
    this.transcribing = false,
    this.onTranscribingChanged,
  });

  final ComposerDraftContext owner;
  final String? activeId;
  final bool transcribing;
  final void Function(ComposerDraftContext, bool)? onTranscribingChanged;
  final void Function(String) onInsert;

  @override
  ConsumerState<ComposerRecordings> createState() => _ComposerRecordingsState();
}

class _ComposerRecordingsState extends ConsumerState<ComposerRecordings> {
  final _nativeStt = NativeSttService();
  int _transcriptionGeneration = 0;
  String? _busy;

  /// The row's own Export or Discard error, which the core does not know,
  /// and the newest core failure's `noted` when it happened: a failure
  /// noted after it is newer and shows instead.
  ({_RecordingError kind, String id, int after})? _local;
  bool _confirmingDiscard = false;

  bool get _ownsInput =>
      mounted && ref.read(composerDraftContextProvider) == widget.owner;

  Map<String, ComposerRecordingFailureNote> get _failures =>
      ref.read(composerRecordingFailuresProvider(widget.owner)).value ??
      const {};

  static MapEntry<String, ComposerRecordingFailureNote>? _newest(
    Map<String, ComposerRecordingFailureNote> failures,
  ) {
    MapEntry<String, ComposerRecordingFailureNote>? newest;
    for (final entry in failures.entries) {
      if (newest == null || entry.value.noted > newest.value.noted) {
        newest = entry;
      }
    }
    return newest;
  }

  /// What the Error menu shows, worked out from the core's failures for the
  /// draft's recordings each time: the newer of the row's own error and the
  /// newest failure noted. Nothing while a transcription runs.
  ({_RecordingError kind, String id})? _shown(
    Map<String, ComposerRecordingFailureNote> failures,
  ) {
    if (_busy != null) return null;
    final newest = _newest(failures);
    final local = _local;
    if (local != null &&
        (newest == null || newest.value.noted <= local.after)) {
      return (kind: local.kind, id: local.id);
    }
    if (newest == null) return null;
    return (
      id: newest.key,
      kind: switch (newest.value.kind) {
        ComposerRecordingFailure.capture => _RecordingError.capture,
        ComposerRecordingFailure.transcription => _RecordingError.transcription,
      },
    );
  }

  void _setLocal(_RecordingError kind, String id) => setState(
    () => _local = (
      kind: kind,
      id: id,
      after: _newest(_failures)?.value.noted ?? 0,
    ),
  );

  @override
  void dispose() {
    ++_transcriptionGeneration;
    if (_busy != null) {
      final owner = widget.owner;
      final notify = widget.onTranscribingChanged;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => notify?.call(owner, false),
      );
    }
    unawaited(_nativeStt.cancelRecordingTranscription());
    super.dispose();
  }

  Future<void> _export(String id) async {
    if (_busy != null || !_ownsInput) return;
    final origin = context.findRenderObject() as RenderBox?;
    final shareOrigin = origin == null
        ? null
        : origin.localToGlobal(Offset.zero) & origin.size;
    try {
      final wav = await widget.owner.store!.recordings.readWav(id);
      if (!_ownsInput) return;
      await ref.read(recordingShareProvider)(
        ShareParams(
          files: [XFile.fromData(wav, mimeType: 'audio/wav')],
          fileNameOverrides: ['recording.wav'],
          sharePositionOrigin: shareOrigin,
        ),
      );
    } catch (_) {
      if (_ownsInput) _setLocal(_RecordingError.export, id);
    }
  }

  Future<bool> _confirmDiscard() async {
    final l10n = AppLocalizations.of(context)!;
    if (PlatformUiCapabilities.usesNativeIOS26) {
      try {
        return await IosNativeDropdownBridge.instance.showFromContext(
              context: context,
              title: l10n.recordingDiscard,
              message: l10n.recordingDiscardConfirmation,
              cancelLabel: l10n.cancel,
              options: [
                IosNativeDropdownOption(
                  id: 'discard',
                  label: l10n.recordingDiscard,
                  destructive: true,
                ),
              ],
              rethrowErrors: true,
            ) ==
            'discard';
      } catch (_) {
        if (!mounted) return false;
      }
    }
    return ThemedDialogs.confirm(
      context,
      title: l10n.recordingDiscard,
      message: l10n.recordingDiscardConfirmation,
      confirmText: l10n.recordingDiscard,
      isDestructive: true,
      // Android keeps the dialog up until it is answered.
      barrierDismissible: false,
    );
  }

  Future<void> _transcribe(String id, {required bool onDevice}) async {
    if (_busy != null || !_ownsInput) return;
    final generation = ++_transcriptionGeneration;
    final speech = ref.read(serverSpeechProviderProvider);
    final language = SettingsService.normalizeSttLanguageCode(
      ref.read(appSettingsProvider).sttLanguageCode,
    );
    setState(() {
      _busy = id;
      _local = null;
    });
    widget.onTranscribingChanged?.call(widget.owner, true);
    // What went wrong stays until a transcription succeeds: a retry that
    // never ran keeps it.
    final store = widget.owner.store!.recordings;
    try {
      final String text;
      if (onDevice) {
        final pcm = await store.readPcm(id);
        if (!_ownsInput || generation != _transcriptionGeneration) return;
        text = await _nativeStt.transcribeRecording(pcm, localeId: language);
      } else {
        if (speech?.canTranscribe != true) {
          throw StateError('STT unavailable');
        }
        final wav = await store.readWav(id);
        if (!_ownsInput || generation != _transcriptionGeneration) return;
        text = await speech!.transcribe(
          wav,
          fileName: 'recording.wav',
          mimeType: 'audio/wav',
          language: language,
        );
      }
      if (text.trim().isEmpty) throw StateError('Empty transcription');
      if (_ownsInput && generation == _transcriptionGeneration) {
        widget.onInsert(text.trim());
        store.clearFailure(id);
      }
    } catch (_) {
      if (_ownsInput && generation == _transcriptionGeneration) {
        store.noteFailure(id, ComposerRecordingFailure.transcription);
      }
    } finally {
      if (mounted && generation == _transcriptionGeneration) {
        setState(() => _busy = null);
        widget.onTranscribingChanged?.call(widget.owner, false);
      }
    }
  }

  Future<void> _discard(String id) async {
    if (_busy != null || _confirmingDiscard || !_ownsInput) return;
    _confirmingDiscard = true;
    try {
      final confirmed = await _confirmDiscard();
      if (!confirmed || !_ownsInput || _busy != null) return;
      await widget.owner.store!.recordings.discard(id);
      if (mounted) setState(() => _local = null);
    } catch (_) {
      if (mounted) _setLocal(_RecordingError.discard, id);
    } finally {
      _confirmingDiscard = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(composerRecordingsProvider(widget.owner), (_, next) {
      final items = next.asData?.value;
      if (items == null) return;
      final ids = items.map((item) => item.id).toSet();
      // Sending or discarding a draft also retires its pending audio work.
      if (_busy != null && !ids.contains(_busy)) {
        ++_transcriptionGeneration;
        _busy = null;
        widget.onTranscribingChanged?.call(widget.owner, false);
        unawaited(_nativeStt.cancelRecordingTranscription());
      }
      if (_local case final local? when !ids.contains(local.id)) _local = null;
    });
    final shown = _shown(
      ref.watch(composerRecordingFailuresProvider(widget.owner)).value ??
          const {},
    );
    final recordings = ref.watch(composerRecordingsProvider(widget.owner));
    final l10n = AppLocalizations.of(context)!;
    return recordings.when(
      loading: () => const SizedBox.shrink(),
      error: (_, _) => Padding(
        padding: const EdgeInsets.all(12),
        child: AdaptiveButton(
          label: l10n.recordingLoadFailed,
          style: AdaptiveButtonStyle.plain,
          onPressed: () =>
              ref.invalidate(composerRecordingsProvider(widget.owner)),
        ),
      ),
      data: (items) {
        if (items.isEmpty) return const SizedBox.shrink();
        return ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 200),
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final item in items)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${item.id == widget.activeId
                                ? widget.transcribing
                                      ? l10n.transcribingAudio
                                      : l10n.recordingAudio
                                : l10n.savedRecording} · ${_duration(item.byteCount)}',
                          ),
                        ),
                        if (item.id != widget.activeId &&
                            item.byteCount > 0) ...[
                          if (_busy == item.id)
                            const Padding(
                              padding: EdgeInsets.all(12),
                              child: AdaptiveProgressIndicator(),
                            )
                          else
                            AdaptivePopupMenuButton.icon<String>(
                              icon: Icons.more_horiz,
                              enabled: _busy == null && widget.activeId == null,
                              items: [
                                AdaptivePopupMenuItem(
                                  value: 'server',
                                  label: l10n.transcribeOnServer,
                                ),
                                AdaptivePopupMenuItem(
                                  value: 'device',
                                  label: l10n.transcribeOnDevice,
                                ),
                                AdaptivePopupMenuItem(
                                  value: 'export',
                                  label: l10n.exportRecording,
                                ),
                                AdaptivePopupMenuItem(
                                  value: 'discard',
                                  label: l10n.recordingDiscard,
                                  isDestructive: true,
                                ),
                              ],
                              onSelected: (_, entry) => switch (entry.value) {
                                'server' => unawaited(
                                  _transcribe(item.id, onDevice: false),
                                ),
                                'device' => unawaited(
                                  _transcribe(item.id, onDevice: true),
                                ),
                                'export' => unawaited(_export(item.id)),
                                _ => unawaited(_discard(item.id)),
                              },
                            ),
                        ] else if (item.id != widget.activeId)
                          AdaptiveButton.icon(
                            icon: Icons.delete_outline,
                            semanticLabel: l10n.recordingDiscard,
                            style: AdaptiveButtonStyle.plain,
                            onPressed: () => unawaited(_discard(item.id)),
                          ),
                      ],
                    ),
                  if (shown != null)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: AdaptivePopupMenuButton.text<String>(
                        key: const ValueKey('recording-error'),
                        label: l10n.error,
                        tint: context.conduitTheme.error,
                        buttonStyle: PopupButtonStyle.glass,
                        shrinkWrap: true,
                        items: [
                          AdaptivePopupMenuItem<String>(
                            label: switch (shown.kind) {
                              _RecordingError.export =>
                                l10n.recordingExportFailed,
                              _RecordingError.transcription =>
                                l10n.recordingTranscriptionFailed,
                              _RecordingError.discard =>
                                l10n.recordingDiscardFailed,
                              _RecordingError.capture =>
                                l10n.recordingCaptureInterrupted,
                            },
                            enabled: false,
                          ),
                          if (shown.kind == _RecordingError.export)
                            AdaptivePopupMenuItem<String>(
                              value: 'export',
                              label: l10n.exportRecording,
                            )
                          else if (shown.kind == _RecordingError.discard)
                            AdaptivePopupMenuItem<String>(
                              value: 'discard',
                              label: l10n.recordingDiscard,
                              isDestructive: true,
                            )
                          else ...[
                            AdaptivePopupMenuItem<String>(
                              value: 'server',
                              label: l10n.transcribeOnServer,
                            ),
                            AdaptivePopupMenuItem<String>(
                              value: 'device',
                              label: l10n.transcribeOnDevice,
                            ),
                          ],
                        ],
                        onSelected: (_, entry) =>
                            unawaited(switch (entry.value) {
                              'export' => _export(shown.id),
                              'discard' => _discard(shown.id),
                              _ => _transcribe(
                                shown.id,
                                onDevice: entry.value == 'device',
                              ),
                            }),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  String _duration(int bytes) {
    final seconds = bytes ~/ 32000;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }
}
