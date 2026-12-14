import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/voice/voice_routing.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/voice_routing.json').readAsStringSync(),
  ) as _Row;
  Iterable<_Row> rows(String key) => (fixture[key] as List).cast<_Row>();

  test('phone plugin capabilities and system call region', () {
    for (final row in rows('hosts')) {
      final host = PhoneVoiceHost.forSystem(row['system'] as String);
      check(host.supportsSpeech).equals(row['speech']);
      check(host.automaticLanguage).equals(row['automatic']);
      check(host.holdCaptureBetweenTurns).equals(row['hold']);
      check(host.callKitRegionAllowed(row['country'] as String?))
          .equals(row['regionAllowed']);
    }
  });

  test('dictation preference, fallback and final native results', () {
    for (final row in rows('dictation')) {
      check(
        dictationRoute(
          preference: SttPreference.values.byName(row['preference'] as String),
          serverAvailable: row['server'] as bool,
          deviceAvailable: row['device'] as bool,
        ).name,
      ).equals(row['route']);
    }
    for (final row in rows('settle')) {
      check(
        shouldSettleNativeDictation(
          isFinal: row['final'] as bool,
          nativeAccumulateResults: row['accumulate'] as bool,
          usingServerStt: row['server'] as bool,
        ),
      ).equals(row['settle']);
    }
  });

  test('call phases, available actions and admission in an open chat', () {
    for (final row in rows('calls')) {
      final call = ChatVoiceModeSnapshot(
        phase: ChatVoiceModePhase.values.byName(row['phase'] as String),
      );
      check(call.callState.name).equals(row['state']);
      check(call.showsCall).equals(row['shown']);
      check(call.isActive).equals(row['active']);
      check(call.canPause).equals(row['pause'] == true);
      check(call.canResume).equals(row['resume'] == true);
      check(call.canStopSpeaking).equals(row['interrupt'] == true);
      check(call.launchSucceeded(ChatVoiceModeStartResult.started))
          .equals(row['active']);
      check(call.launchSucceeded(ChatVoiceModeStartResult.failed)).isFalse();
    }
    for (final row in rows('launch')) {
      check(
        voiceCallConversationAllowed(
          startNewConversation: row['new'] as bool,
          libreChatConversation: row['libreChat'] as bool,
        ),
      ).equals(row['allowed']);
    }
  });

  test('per-message playback, seek controls, timed and live progress', () {
    for (final row in rows('playback')) {
      final state = TextToSpeechState(
        status: TtsPlaybackStatus.values.byName(row['status'] as String),
        activeMessageId: row['message'] as String?,
        canSeek: row['seekable'] != false,
        duration: Duration(milliseconds: row['duration'] as int? ?? 0),
        elapsed: Duration(milliseconds: row['elapsed'] as int? ?? 0),
        sentences: (fixture['sentences'] as List).cast<String>(),
        activeSentenceIndex: fixture['index'] as int,
        wordEndInSentence: fixture['wordEndUtf16'] as int,
      );
      check(state.toggleFor('m').name).equals(row['toggle']);
      check(state.primaryAction?.name).equals(row['action']);
      check(state.offersSkip).equals(row['skip'] == true);
      check(state.offersScrubbing).equals(row['scrub'] == true);
      check(state.highlightsSentence).equals(row['highlight'] == true);
      if (row.containsKey('progress')) {
        check(state.progress).equals((row['progress'] as num).toDouble());
      }
    }
  });
}
