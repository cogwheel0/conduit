import 'dart:async';

import 'package:conduit_core/features/chat/realtime_call/realtime_call_ports.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// A WebRTC call to a realtime voice through flutter_webrtc: the microphone
/// with the platform's echo cancellation, the voice played as the call's
/// remote audio, and a data channel for the voice's events.
final class WebRtcRealtimeMedia implements RealtimeWebRtcMediaPort {
  static const _iceGatheringTimeout = Duration(seconds: 10);

  RTCPeerConnection? _peer;
  MediaStream? _microphone;

  /// The one an offer under way takes. Released before it has, it is let go
  /// once it has, so that none has to be opened during a hold.
  MediaStream? _offerMicrophone;

  /// Whether an offer is still to take one.
  var _offerWaits = false;

  /// The request for a microphone that is out. Who needs one meanwhile waits
  /// for it too: a second would open beside it.
  Future<MediaStream>? _asking;

  /// Those let go, which more than one waiting for them may ask for.
  final _released = Set<MediaStream>.identity();
  RTCDataChannel? _channel;
  RTCRtpSender? _sender;
  var _closed = false;
  var _enabled = true;

  /// The request the call opens its microphone with, until it is through or
  /// released.
  Future<MediaStream>? _opening;
  final _messages = StreamController<String>.broadcast();
  final _states = StreamController<RealtimeMediaState>.broadcast();

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Stream<RealtimeMediaState> get states => _states.stream;

  /// flutter_webrtc measures no levels here.
  @override
  Stream<RealtimeMediaLevels> get levels => const Stream.empty();

  Future<MediaStream> _getMicrophone() => _asking ??= navigator.mediaDevices
      .getUserMedia({
        'audio': {
          'echoCancellation': true,
          'noiseSuppression': true,
          'autoGainControl': true,
        },
        'video': false,
      })
      .whenComplete(() => _asking = null);

  @override
  Future<String> createOffer({String dataChannel = 'oai-events'}) async {
    try {
      return await _createOffer(dataChannel);
    } finally {
      _offerWaits = false;
      await _dropOfferMicrophone();
    }
  }

  Future<String> _createOffer(String dataChannel) async {
    _offerMicrophone = _microphone;
    _offerWaits = true;
    final peer = await createPeerConnection({'sdpSemantics': 'unified-plan'});
    if (_closed) {
      await _release(peer: peer);
      throw StateError('The voice call ended.');
    }
    _peer = peer;
    peer.onConnectionState = (state) {
      final mapped = switch (state) {
        RTCPeerConnectionState.RTCPeerConnectionStateConnected =>
          RealtimeMediaState.connected,
        RTCPeerConnectionState.RTCPeerConnectionStateFailed =>
          RealtimeMediaState.failed,
        RTCPeerConnectionState.RTCPeerConnectionStateClosed =>
          RealtimeMediaState.closed,
        _ => RealtimeMediaState.connecting,
      };
      if (!_states.isClosed) _states.add(mapped);
    };
    // The voice is the call's remote audio, which plays on its own.
    var microphone = _offerMicrophone;
    if (microphone == null) {
      microphone = await _getMicrophone();
      if (_closed) {
        await _release(microphone: microphone);
        throw StateError('The voice call ended.');
      }
      _offerMicrophone = microphone;
    }
    _offerWaits = false;
    final track = microphone.getAudioTracks().first;
    _sender = await peer.addTrack(track, microphone);
    // From here on [openMicrophone] and [releaseMicrophone] see to it. A call
    // held by now has none, also while the rest of the offer is made.
    if (identical(microphone, _microphone)) {
      _offerMicrophone = null;
    } else {
      await _sendMicrophone();
      await _dropOfferMicrophone();
    }
    // Made before the offer, so the offer carries it.
    final channel = _channel = await peer.createDataChannel(
      dataChannel,
      RTCDataChannelInit(),
    );
    channel.onMessage = (message) {
      if (!message.isBinary && !_messages.isClosed) {
        _messages.add(message.text);
      }
    };

    // The offer is sent once, whole: every candidate must be in it.
    final gathered = Completer<void>();
    peer.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !gathered.isCompleted) {
        gathered.complete();
      }
    };
    final offer = await peer.createOffer({'offerToReceiveAudio': true});
    await peer.setLocalDescription(offer);
    await gathered.future.timeout(_iceGatheringTimeout, onTimeout: () {});
    final sdp = (await peer.getLocalDescription())?.sdp;
    if (sdp == null || sdp.isEmpty) {
      throw StateError('Could not prepare the voice call.');
    }
    return sdp;
  }

  @override
  Future<void> acceptAnswer(String sdp) async {
    final peer = _peer;
    if (peer == null) throw StateError('The voice call was not prepared.');
    await peer.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
    if (_microphone == null) await _playVoice();
  }

  @override
  void send(String message) {
    final channel = _channel;
    if (channel?.state == RTCDataChannelState.RTCDataChannelOpen) {
      unawaited(channel!.send(RTCDataChannelMessage(message)));
    }
  }

  @override
  void setMicrophoneEnabled(bool enabled) {
    _enabled = enabled;
    for (final track
        in _microphone?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
  }

  @override
  Future<void> openMicrophone() async {
    final opening = _opening = _getMicrophone();
    final microphone = await opening;
    // [close] and [releaseMicrophone] could not stop it.
    if (_closed || !identical(opening, _opening)) {
      if (_offerWaits && !_closed) _offerMicrophone ??= microphone;
      final taken =
          identical(microphone, _microphone) ||
          identical(microphone, _offerMicrophone);
      return taken ? null : _release(microphone: microphone);
    }
    _opening = null;
    _microphone = microphone;
    if (_offerWaits) _offerMicrophone ??= microphone;
    if (!_enabled) setMicrophoneEnabled(false);
    if (_sender == null) return;
    await _sendMicrophone();
    await _playVoice();
  }

  @override
  Future<void> releaseMicrophone() async {
    if (_closed) return;
    _opening = null;
    final microphone = _microphone;
    _microphone = null;
    for (final track
        in microphone?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = false;
    }
    // Neither waits for the other, nor for its success.
    await Future.wait([_playVoice(), _letGo(microphone)]);
  }

  Future<void> _letGo(MediaStream? microphone) async {
    try {
      // Without a track to send, WebRTC stops recording.
      await _sendMicrophone();
    } finally {
      if (!identical(microphone, _offerMicrophone)) {
        await _release(microphone: microphone);
      }
    }
  }

  Future<void> _sendMicrophone() async =>
      _sender?.replaceTrack(_microphone?.getAudioTracks().first);

  Future<void> _dropOfferMicrophone() async {
    final microphone = _offerMicrophone;
    _offerMicrophone = null;
    if (identical(microphone, _microphone)) return;
    await _release(microphone: microphone);
  }

  /// Plays the voice while the call has its microphone.
  Future<void> _playVoice() async {
    final peer = _peer;
    if (_closed || peer == null) return;
    for (final receiver in await peer.getReceivers()) {
      receiver.track?.enabled = _microphone != null;
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final channel = _channel;
    final peer = _peer;
    final microphone = _microphone;
    if (identical(microphone, _offerMicrophone)) _offerMicrophone = null;
    _channel = null;
    _peer = null;
    _microphone = null;
    try {
      await _release(channel: channel, peer: peer, microphone: microphone);
      await _dropOfferMicrophone();
    } finally {
      await _messages.close();
      await _states.close();
    }
  }

  Future<void> _release({
    RTCDataChannel? channel,
    RTCPeerConnection? peer,
    MediaStream? microphone,
  }) async {
    await channel?.close();
    await peer?.close();
    if (microphone == null || !_released.add(microphone)) return;
    for (final track in microphone.getTracks()) {
      await track.stop();
    }
    await microphone.dispose();
  }
}
