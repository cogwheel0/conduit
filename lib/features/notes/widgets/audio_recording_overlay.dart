import 'dart:async';
import 'dart:io';
import 'dart:ui' show FontFeature, ImageFilter;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/voice/recorder_ownership.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../chat/services/voice_input_service.dart';
import '../../chat/widgets/voice_input_refusal_notice.dart';
import '../services/audio_recording_service.dart';

/// Full-screen overlay for audio recording in notes.
///
/// Shows recording visualization, duration, and controls to confirm or cancel.
/// The recorded audio is returned as a file for upload to the server.
class AudioRecordingOverlay extends ConsumerStatefulWidget {
  /// Called when the user cancels recording.
  final VoidCallback onCancel;

  /// Durably saves a confirmed recording. Returning false keeps the stopped
  /// file in this overlay and re-enables the button so the user can retry.
  final Future<bool> Function(File audioFile) onConfirm;

  const AudioRecordingOverlay({
    super.key,
    required this.onCancel,
    required this.onConfirm,
  });

  @override
  ConsumerState<AudioRecordingOverlay> createState() =>
      _AudioRecordingOverlayState();
}

class _AudioRecordingOverlayState extends ConsumerState<AudioRecordingOverlay>
    with SingleTickerProviderStateMixin {
  late final _recordingService = createNoteAudioRecordingService(
    ref.read(recorderOwnershipProvider),
  );
  late final _handoff = NoteRecordingHandoff(_recordingService);

  bool get _isRecording => _recordingService.isRecording;
  bool get _isProcessing => _handoff.staging;
  bool _hasError = false;
  bool _refused = false;
  bool _cancelling = false;
  Duration _duration = Duration.zero;
  double _amplitude = 0.0;

  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<double>? _amplitudeSub;

  late AnimationController _pulseController;
  late Animation<double> _pulseAnimation;

  @override
  void initState() {
    super.initState();

    // Pulse animation for the recording indicator
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1000),
    );
    _pulseAnimation = Tween<double>(begin: 1.0, end: 1.15).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );
    _pulseController.repeat(reverse: true);

    _startRecording();
  }

  Future<void> _startRecording() async {
    try {
      await _recordingService.startRecording();

      if (!mounted) return;
      setState(() {});
      ConduitHaptics.heavyImpact();

      // Set up stream listeners only if still mounted.
      // Each callback also checks mounted to handle rapid disposal.
      if (!mounted) return;

      _durationSub = _recordingService.durationStream.listen((duration) {
        if (mounted) setState(() => _duration = duration);
      });

      _amplitudeSub = _recordingService.amplitudeStream.listen((amp) {
        if (mounted) {
          // Normalize amplitude to 0-1 range
          // amp is in dBFS, typically -160 to 0
          // We normalize from -60 to 0 for a reasonable range
          final normalized = ((amp + 60) / 60).clamp(0.0, 1.0);
          setState(() => _amplitude = normalized);
        }
      });
    } catch (error) {
      if (!mounted || _cancelling) return;
      _refused = error is NoteMicrophoneRefusedException;
      setState(() => _hasError = true);
      final refusal = _refused
          ? await readVoiceInputRefusal(deviceRecognizer: false)
          : null;
      if (!mounted || _cancelling) return;
      final voice = ref.read(voiceInputServiceProvider);
      final l10n = AppLocalizations.of(context)!;
      final opensSettings =
          voiceInputRefusalNotice(l10n, refusal)?.opensSettings ?? false;
      AdaptiveSnackBar.show(
        context,
        message: _refused
            ? l10n.microphonePermissionDenied
            : l10n.recordingFailed,
        type: AdaptiveSnackBarType.error,
        // The first second goes by behind this overlay on Android.
        duration: Duration(seconds: opensSettings ? 5 : 4),
        action: opensSettings ? l10n.openSettings : null,
        onActionPressed: () => unawaited(voice.openSystemSettings()),
      );
      // Delay briefly to show the error message
      await Future.delayed(const Duration(seconds: 1));
      if (mounted && !_cancelling) widget.onCancel();
    }
  }

  Future<void> _confirmRecording() async {
    if (!mounted || _cancelling || !_handoff.canConfirm) return;
    ConduitHaptics.mediumImpact();
    try {
      final staged = _handoff.confirm(widget.onConfirm);
      setState(() {});
      await staged;
    } catch (_) {
      if (mounted) {
        AdaptiveSnackBar.show(
          context,
          message: AppLocalizations.of(context)!.recordingFailed,
          type: AdaptiveSnackBarType.error,
          duration: const Duration(seconds: 4),
        );
        if (!_handoff.canConfirm) widget.onCancel();
      }
    } finally {
      if (mounted) setState(() {});
    }
  }

  Future<void> _cancelRecording() async {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    ConduitHaptics.lightImpact();
    try {
      await _handoff.cancel();
    } catch (_) {
      // Native stop failed; let the user retry the cleanup.
      if (mounted) {
        setState(() => _cancelling = false);
        AdaptiveSnackBar.show(
          context,
          message: AppLocalizations.of(context)!.recordingFailed,
          type: AdaptiveSnackBarType.error,
        );
      }
      return;
    }
    if (mounted) widget.onCancel();
  }

  String _formatDuration(Duration duration) {
    final minutes = duration.inMinutes.toString().padLeft(2, '0');
    final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  void dispose() {
    _durationSub?.cancel();
    _amplitudeSub?.cancel();
    _pulseController.dispose();
    // Recording service dispose is async but Flutter's dispose() is sync.
    // The handoff logs a failed cleanup itself and never rejects.
    unawaited(_handoff.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;

    return ColoredBox(
      color: Colors.black.withValues(alpha: 0.92),
      child: SafeArea(
        child: Stack(
          children: [
            // Background blur effect
            Positioned.fill(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                child: const SizedBox(),
              ),
            ),
            // Content
            Column(
              children: [
                // Header with cancel button
                Padding(
                  padding: const EdgeInsets.all(Spacing.md),
                  child: Row(
                    children: [
                      AdaptiveButton.child(
                        onPressed: _isProcessing ? null : _cancelRecording,
                        style: AdaptiveButtonStyle.plain,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Platform.isIOS
                                  ? CupertinoIcons.xmark
                                  : Icons.close_rounded,
                              color: Colors.white70,
                              size: IconSize.md,
                            ),
                            const SizedBox(width: Spacing.xs),
                            Text(
                              l10n.cancel,
                              style: AppTypography.bodyMediumStyle.copyWith(
                                color: Colors.white70,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                // Recording visualization
                Expanded(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Animated recording indicator
                        AnimatedBuilder(
                          animation: _pulseAnimation,
                          builder: (context, child) {
                            final scale = _isRecording
                                ? _pulseAnimation.value + (_amplitude * 0.3)
                                : 1.0;
                            return Transform.scale(scale: scale, child: child);
                          },
                          child: Container(
                            width: 140,
                            height: 140,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: RadialGradient(
                                colors: [
                                  Colors.red.withValues(alpha: 0.4),
                                  Colors.red.withValues(alpha: 0.1),
                                  Colors.transparent,
                                ],
                                stops: const [0.3, 0.7, 1.0],
                              ),
                            ),
                            child: Center(
                              child: Container(
                                width: 100,
                                height: 100,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: Colors.red.withValues(alpha: 0.2),
                                  border: Border.all(
                                    color: Colors.red,
                                    width: 3,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.red.withValues(alpha: 0.4),
                                      blurRadius: 20,
                                      spreadRadius: 5,
                                    ),
                                  ],
                                ),
                                child: Icon(
                                  Platform.isIOS
                                      ? CupertinoIcons.mic_fill
                                      : Icons.mic_rounded,
                                  size: 48,
                                  color: Colors.red,
                                ),
                              ),
                            ),
                          ),
                        ),

                        const SizedBox(height: Spacing.xxl),

                        // Duration display
                        Text(
                          _formatDuration(_duration),
                          style: theme.textTheme.displayMedium?.copyWith(
                            color: Colors.white,
                            fontWeight: FontWeight.w300,
                            letterSpacing: 4,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),

                        const SizedBox(height: Spacing.md),

                        // Status text
                        AnimatedSwitcher(
                          duration: const Duration(milliseconds: 200),
                          child: Text(
                            _hasError
                                ? (_refused
                                      ? l10n.microphonePermissionDenied
                                      : l10n.recordingFailed)
                                : (_isRecording
                                      ? l10n.recordingAudio
                                      : l10n.preparingRecording),
                            key: ValueKey(_isRecording),
                            style: theme.textTheme.bodyLarge?.copyWith(
                              color: Colors.white60,
                              letterSpacing: 1,
                            ),
                          ),
                        ),

                        const SizedBox(height: Spacing.sm),

                        // Hint text
                        if (_isRecording && !_hasError)
                          Text(
                            l10n.recordingHint,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: Colors.white38,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),

                // Confirm button
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.xl,
                    Spacing.md,
                    Spacing.xl,
                    Spacing.xxl,
                  ),
                  child: SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: AdaptiveButton.child(
                      onPressed:
                          !_handoff.canConfirm || _hasError || _cancelling
                          ? null
                          : _confirmRecording,
                      color: Colors.red,
                      style: AdaptiveButtonStyle.filled,
                      borderRadius: BorderRadius.circular(
                        AppBorderRadius.button,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _isProcessing
                              ? SizedBox(
                                  width: IconSize.md,
                                  height: IconSize.md,
                                  child: const AdaptiveProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : Icon(
                                  Platform.isIOS
                                      ? CupertinoIcons.stop_fill
                                      : Icons.stop_rounded,
                                  size: IconSize.lg,
                                  color: Colors.white,
                                ),
                          const SizedBox(width: Spacing.sm),
                          Text(
                            _isProcessing
                                ? l10n.processingRecording
                                : l10n.stopAndSaveRecording,
                            style: AppTypography.bodyLargeStyle.copyWith(
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
