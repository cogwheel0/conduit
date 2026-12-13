import 'dart:io';

import 'package:conduit_core/features/chat/composer/composer_recording_session.dart';

import '../providers/composer_draft_provider.dart';
import '../services/recording_activity_service.dart';
import '../voice_mode/voice_mode_host_ports.dart';

export 'package:conduit_core/features/chat/composer/composer_recording_session.dart';

Future<ComposerRecordingSession> beginComposerRecording(
  ComposerDraftContext owner, {
  required Future<void> Function(ComposerRecordingSession) stop,
  required void Function() onSaveFailure,
}) => ComposerRecordingSession.begin(
  owner,
  stop: stop,
  onSaveFailure: onSaveFailure,
  activity: RecordingActivityService.instance,
  activityNeedsAudio: Platform.isIOS,
  background: Platform.isAndroid ? ChatVoiceModeBackgroundCoordinator() : null,
);
