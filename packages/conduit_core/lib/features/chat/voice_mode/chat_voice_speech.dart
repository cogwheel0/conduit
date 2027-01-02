/// The spoken reply of one Standard voice call.
library;

import 'dart:async';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatModelRead;
import 'package:conduit_core/features/chat/server_speech/own_speech.dart'
    show speechOfReply;
import 'package:conduit_core/features/chat/server_speech/server_speech.dart'
    show ServerSpeechProvider;

import 'chat_voice_microphone.dart' show MicrophoneFacts;
import 'voice_mode_ports.dart';

export 'package:conduit_core/features/chat/server_speech/own_speech.dart'
    show openChatSpeech, warmOpenChatSpeech;

/// What a reply of model [id] is spoken by; [known] is false until a model is
/// named.
typedef ReplySpeech = ({bool known, ServerSpeechProvider? speaker});

ReplySpeech replySpeech(ChatModelRead read, String? id) =>
    id == null || id.isEmpty
    ? (known: false, speaker: null)
    : (known: true, speaker: speechOfReply(read, id));

/// Holds what the reply says and gives it to the engine while the call may
/// speak ([MicrophoneFacts.maySpeak]), and nothing else in a call feeds,
/// pauses or resumes it. It asks again after every wait: a call paused
/// meanwhile stays quiet.
final class ChatVoiceSpeech {
  ChatVoiceSpeech(this._engine, this._facts, this._lost, [this._writer]);

  /// Who speaks for the model that writes the reply, which the message is sent
  /// to: another may have been chosen since it was asked for.
  final ReplySpeech Function()? _writer;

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
  var _aside = '';
  var _asideGiven = false;
  var _asideSaid = '';

  /// Whether the engine was told to pause, or would have been had it begun;
  /// and how often, or how often the reply changed, to tell after a wait.
  var _held = false;
  var _changes = 0;

  /// Whether the engine gave up what it had of the reply before it was heard,
  /// and is to begin anew before it is given anything.
  var _anew = false;

  /// Who the engine was told says the reply, and whether that has been held
  /// against the model that writes it; [_naming] while it is told anew.
  ServerSpeechProvider? _speaker;
  var _named = false;
  var _naming = false;
  var _reply = 0;

  /// Whether a reply is being spoken or waited for.
  bool get isOpen => _open;

  /// What was said beside the reply last, or the engine has to say.
  String get aside => _asideSaid;

  /// Whether the engine has begun to say it.
  bool get begun => _begun;

  /// The engine gets ready for a reply [speaker] is expected to say.
  Future<void> prepare(ServerSpeechProvider? speaker) {
    _speaker = speaker;
    return _engine.startStreamingTts(speaker: speaker);
  }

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
    ++_reply;
    _open = false;
    _named = false;
    _naming = false;
    _begun = false;
    _text = '';
    _given = '';
    _whole = false;
    _finished = false;
    _aside = '';
    _asideGiven = false;
    _asideSaid = '';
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

  /// Says [words] once, after what the reply has so far; empty when they need
  /// not be said any more.
  Future<void> sayAside(String words) async {
    if (!_open) return;
    _aside = words;
    _asideGiven = false;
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
      if (_begun || !_finished && _given.isEmpty && !_asideGiven) {
        return _engine.pause();
      }
      _anew = true;
      _asideGiven = false;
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

  /// Has the engine begin anew where another server says the reply than was
  /// expected, which alone takes a wait. False: something newer goes on with
  /// it, or nothing does.
  FutureOr<bool> _nameWriter() {
    if (_naming) return false;
    final writer = _named ? null : _writer?.call();
    if (writer == null || !writer.known) return true;
    _named = true;
    if (writer.speaker?.source == _speaker?.source) return true;
    return _beginAnewFor(writer.speaker);
  }

  Future<bool> _beginAnewFor(ServerSpeechProvider? speaker) async {
    final reply = _reply;
    _naming = true;
    try {
      await prepare(speaker);
    } catch (error, stackTrace) {
      if (reply == _reply) _lost(error, stackTrace);
      return false;
    }
    if (reply != _reply) return false;
    _naming = false;
    return _facts.maySpeak;
  }

  Future<void> _give() async {
    String waiting() => _asideGiven || _whole ? '' : _aside;
    if (_text.isEmpty && !_whole && waiting().isEmpty) return;
    final named = _nameWriter();
    if (named is bool ? !named : !await named) return;
    final aside = waiting();
    if (_whole) {
      if (_finished) return;
      _finished = true;
      _given = _text;
      await _engine.finishStreamingTts(finalText: _text);
    } else if (_text != _given) {
      _given = _text;
      await _engine.feedStreamingText(_text);
    }
    if (aside.isEmpty || _asideGiven || _aside != aside || _held) return;
    _asideGiven = true;
    _asideSaid = aside;
    await _engine.sayAside(aside);
  }
}
