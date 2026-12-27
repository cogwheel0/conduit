/// The spoken reply of one Standard voice call.
library;

import 'chat_voice_microphone.dart' show MicrophoneFacts;
import 'voice_mode_ports.dart';

export 'package:conduit_core/features/chat/server_speech/own_speech.dart'
    show openChatSpeech, warmOpenChatSpeech;

/// Holds what the reply says and gives it to the engine while the call may
/// speak ([MicrophoneFacts.maySpeak]), and nothing else in a call feeds,
/// pauses or resumes it. It asks again after every wait: a call paused
/// meanwhile stays quiet.
final class ChatVoiceSpeech {
  ChatVoiceSpeech(this._engine, this._facts, this._lost);

  /// Told why a reply can't be begun anew: nothing more is heard of it.
  final void Function(Object error, StackTrace stackTrace) _lost;

  final VoiceModeSpeech _engine;
  final MicrophoneFacts _facts;

  var _open = false;
  var _begun = false;
  var _text = '';
  var _given = '';
  var _whole = false;
  var _finished = false;

  /// Whether the engine was told to pause, or would have been had it begun;
  /// and how often, or how often the reply changed, to tell after a wait.
  var _held = false;
  var _changes = 0;

  /// Whether the engine gave up what it had of the reply before it was heard,
  /// and is to begin anew before it is given anything.
  var _anew = false;

  /// Whether a reply is being spoken or waited for.
  bool get isOpen => _open;

  /// Whether the engine has begun to say it.
  bool get begun => _begun;

  /// A reply is on its way.
  void open() {
    drop();
    _open = true;
    // There is nothing yet for the engine to pause.
    _held = !_facts.maySpeak;
  }

  /// The reply is over, or another takes its place: nothing of it is said any
  /// more. Stopping the engine is the caller's.
  void drop() {
    ++_changes;
    _open = false;
    _begun = false;
    _text = '';
    _given = '';
    _whole = false;
    _finished = false;
    _held = false;
    _anew = false;
  }

  /// The call is over: the reply stops now. A pause would miss one the engine
  /// still prepares, which would then be heard.
  Future<void> end() => ended ??= _end();

  /// Completes once a stop by [end] is through: the engine answers another
  /// stop meanwhile at once.
  Future<void>? ended;

  Future<void> _end() async {
    if (!_open) return;
    drop();
    await _engine.stop();
  }

  /// The reply so far, and whether that is all of it.
  Future<void> say(String text, {bool whole = false}) async {
    if (!_open) return;
    _text = text;
    _whole = _whole || whole;
    // Held, it waits; coming back, it is taken along.
    if (!_held && !_anew && _facts.maySpeak) await _give();
  }

  /// The engine begins. One told to pause while it still prepared had nothing
  /// to pause then.
  Future<void> begins() async {
    // Told late, of what was stopped since.
    if (_anew) return;
    _begun = true;
    if (!_facts.maySpeak) {
      _held = true;
      await _engine.pause();
    }
  }

  /// The facts may have changed.
  Future<void> look() async {
    if (!_open) return;
    if (_facts.maySpeak) {
      if (_held) await _comeBack();
    } else if (!_held) {
      _held = true;
      ++_changes;
      // One still prepared has nothing to pause yet, and would be heard.
      if (_begun || !_finished && _given.isEmpty) return _engine.pause();
      _anew = true;
      _given = '';
      _finished = false;
      await _engine.stop();
    }
  }

  Future<void> _comeBack() async {
    _held = false;
    final changes = ++_changes;
    if (_anew) {
      try {
        await _engine.startStreamingTts(again: true);
      } catch (error, stackTrace) {
        if (changes == _changes) _lost(error, stackTrace);
        return;
      }
      // Held again, or another reply: whoever comes next begins it.
      if (changes != _changes || !_facts.maySpeak) return;
      _anew = false;
    }
    await _give();
    if (changes == _changes && _begun && _facts.maySpeak) {
      await _engine.resume();
    }
  }

  Future<void> _give() async {
    if (_whole) {
      if (_finished) return;
      _finished = true;
      _given = _text;
      await _engine.finishStreamingTts(finalText: _text);
    } else if (_text != _given) {
      _given = _text;
      await _engine.feedStreamingText(_text);
    }
  }
}
