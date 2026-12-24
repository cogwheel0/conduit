import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/webrtc_realtime_media.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The adapter against the plugin's own channel, so that what is checked is
/// the order in which the plugin hears of things.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('FlutterWebRTC.Method');
  const events = [
    MethodChannel('FlutterWebRTC/peerConnectionEventpeer'),
    MethodChannel('FlutterWebRTC/dataChannelEventpeerchannel'),
  ];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<String> calls;
  late int opened;
  late Completer<void>? opening;
  late Completer<void>? connecting;
  late Completer<void>? replacing;
  late Completer<void>? adding;
  late Completer<void>? gathering;
  late Set<String> live;
  late List<String> disposed;

  Map<String, Object?> track(String id) => {
    'id': id,
    'label': id,
    'kind': 'audio',
    'enabled': true,
  };
  final parameters = {
    'transactionId': '',
    'rtcp': {'cname': '', 'reducedSize': false},
    'headerExtensions': <Object?>[],
    'encodings': <Object?>[],
    'codecs': <Object?>[],
  };

  Future<Object?> plugin(MethodCall call) async {
    final given = call.arguments;
    final arguments = given is Map ? given : const {};
    switch (call.method) {
      case 'getUserMedia':
        final id = 'mic-${++opened}';
        await opening?.future;
        live.add(id);
        return {
          'streamId': 'stream-$id',
          'audioTracks': [track(id)],
          'videoTracks': <Object?>[],
        };
      case 'trackDispose':
        live.remove(arguments['trackId']);
        disposed.add(arguments['trackId'] as String);
      case 'createPeerConnection':
        await connecting?.future;
        return {'peerConnectionId': 'peer'};
      case 'addTrack':
        calls.add('offer ${arguments['trackId']}, open: '
            '${live.contains(arguments['trackId'])}');
        await adding?.future;
        return {
          'senderId': 'sender',
          'track': track(arguments['trackId'] as String),
          'rtpParameters': parameters,
          'ownsTrack': true,
        };
      case 'createDataChannel':
        return {'id': 1, 'flutterId': 'channel'};
      case 'createOffer' || 'getLocalDescription':
        return {'sdp': 'v=0', 'type': 'offer'};
      case 'setLocalDescription':
        await gathering?.future;
        await messenger.handlePlatformMessage(
          'FlutterWebRTC/peerConnectionEventpeer',
          const StandardMethodCodec().encodeSuccessEnvelope({
            'event': 'iceGatheringState',
            'state': 'complete',
          }),
          (_) {},
        );
      case 'getReceivers':
        return {
          'receivers': [
            {
              'receiverId': 'receiver',
              'track': track('voice'),
              'rtpParameters': parameters,
            },
          ],
        };
      case 'rtpSenderReplaceTrack':
        calls.add('send "${arguments['trackId']}"');
        await replacing?.future;
      case 'mediaStreamTrackSetEnable':
        calls.add('${arguments['trackId']} on: ${arguments['enabled']}');
      case 'dataChannelSend':
        calls.add('tell');
    }
    return null;
  }

  setUp(() {
    calls = [];
    opened = 0;
    opening = null;
    connecting = null;
    replacing = null;
    adding = null;
    gathering = null;
    live = {};
    disposed = [];
    messenger.setMockMethodCallHandler(methods, plugin);
    for (final channel in events) {
      messenger.setMockMethodCallHandler(channel, (_) async => null);
    }
  });
  tearDown(() {
    for (final channel in [methods, ...events]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('a release takes the microphone from the call before what is sent '
      'next, and a new one is put in its place', () async {
    final media = WebRtcRealtimeMedia();
    addTearDown(media.close);
    await media.openMicrophone();
    await media.createOffer();
    await media.acceptAnswer('v=0');
    await messenger.handlePlatformMessage(
      'FlutterWebRTC/dataChannelEventpeerchannel',
      const StandardMethodCodec().encodeSuccessEnvelope({
        'event': 'dataChannelStateChanged',
        'id': 1,
        'state': 'open',
      }),
      (_) {},
    );
    await pumpEventQueue();
    check(calls).deepEquals(['offer mic-1, open: true']);
    calls.clear();

    final released = media.releaseMicrophone();
    media.send('{}');
    await released;
    await pumpEventQueue();
    check(calls).deepEquals([
      'mic-1 on: false',
      'send ""',
      'tell',
      'voice on: false',
    ]);
    check(live).isEmpty();

    calls.clear();
    await media.openMicrophone();
    await pumpEventQueue();
    check(calls).deepEquals(['send "mic-2"', 'voice on: true']);
    check(live).deepEquals({'mic-2'});
  });

  test('a release silences the voice though the microphone is not let go, and '
      'fails', () async {
    final media = WebRtcRealtimeMedia();
    addTearDown(media.close);
    await media.openMicrophone();
    await media.createOffer();
    await pumpEventQueue();
    calls.clear();
    final gate = replacing = Completer<void>();
    final released = check(media.releaseMicrophone()).throws<Object>();
    await pumpEventQueue();
    check(calls).deepEquals(['mic-1 on: false', 'send ""', 'voice on: false']);
    gate.completeError(PlatformException(code: 'gone'));
    await released;
    check(live).isEmpty();
  });

  test('a microphone given back before the offer needs one is the one it uses',
      () async {
    final media = WebRtcRealtimeMedia();
    addTearDown(media.close);
    await media.releaseMicrophone();
    final gate = connecting = Completer<void>();
    final offering = media.createOffer();
    await media.openMicrophone();
    gate.complete();
    await offering;
    await pumpEventQueue();
    check(opened).equals(1);
    check(calls).deepEquals(['offer mic-1, open: true']);
    check(live).deepEquals({'mic-1'});
  });

  test('a microphone released while it opens is not kept', () async {
    final media = WebRtcRealtimeMedia();
    addTearDown(media.close);
    final gate = opening = Completer<void>();
    final starting = media.openMicrophone();
    await pumpEventQueue();
    await media.releaseMicrophone();
    gate.complete();
    await starting;
    check(opened).equals(1);
    check(live).isEmpty();
  });

  test('released while a new microphone opens, the call gets neither it nor '
      'the voice', () async {
    final media = WebRtcRealtimeMedia();
    addTearDown(media.close);
    await media.openMicrophone();
    await media.createOffer();
    await media.releaseMicrophone();
    final gate = opening = Completer<void>();
    final starting = media.openMicrophone();
    await pumpEventQueue();
    await media.releaseMicrophone();
    await pumpEventQueue();
    calls.clear();
    gate.complete();
    await starting;
    await pumpEventQueue();
    check(calls).isEmpty();
    check(live).isEmpty();
  });

  for (final again in [false, true]) {
    test('released while its first microphone opens, the offer takes that one'
        '${again ? ', and the call keeps it when given back' : ''}', () async {
      final media = WebRtcRealtimeMedia();
      addTearDown(media.close);
      final gate = opening = Completer<void>();
      final starting = media.openMicrophone();
      await pumpEventQueue();
      await media.releaseMicrophone();
      final offering = media.createOffer();
      await pumpEventQueue();
      final back = again ? media.openMicrophone() : null;
      await pumpEventQueue();
      check(opened).equals(1);
      gate.complete();
      await Future.wait([starting, offering, ?back]);
      await pumpEventQueue();
      check(opened).equals(1);
      check(live).deepEquals({if (again) 'mic-1'});
      check(disposed).deepEquals([if (!again) 'mic-1']);
      check(calls.first).equals('offer mic-1, open: true');
    });
  }

  test('a released microphone that comes before the offer needs one is the '
      'one it takes', () async {
    final media = WebRtcRealtimeMedia();
    addTearDown(media.close);
    final gate = opening = Completer<void>();
    final connected = connecting = Completer<void>();
    final starting = media.openMicrophone();
    await pumpEventQueue();
    await media.releaseMicrophone();
    final offering = media.createOffer();
    await pumpEventQueue();
    gate.complete();
    await starting;
    connected.complete();
    await offering;
    await pumpEventQueue();
    check(opened).equals(1);
    check(disposed).deepEquals(['mic-1']);
  });

  test('closed while a microphone and the offer wait for the same one, it is '
      'let go once', () async {
    final media = WebRtcRealtimeMedia();
    final gate = opening = Completer<void>();
    final starting = media.openMicrophone();
    final offering = check(media.createOffer()).throws<StateError>();
    await pumpEventQueue();
    await media.close();
    gate.complete();
    await starting;
    await offering;
    check(opened).equals(1);
    check(disposed).deepEquals(['mic-1']);
  });

  test('the offer of a held call lets go of the microphone it needed',
      () async {
    final media = WebRtcRealtimeMedia();
    addTearDown(media.close);
    await media.releaseMicrophone();
    await media.createOffer();
    await pumpEventQueue();
    check(opened).equals(1);
    check(calls).deepEquals(['offer mic-1, open: true', 'send ""']);
    check(live).isEmpty();
  });

  for (final given in [false, true]) {
    test('released while the offer is made, the microphone opened for it goes '
        'with it${given ? ', and one given back meanwhile stays' : ''}',
        () async {
      final media = WebRtcRealtimeMedia();
      addTearDown(media.close);
      await media.openMicrophone();
      final gate = connecting = Completer<void>();
      final offering = media.createOffer();
      await media.releaseMicrophone();
      if (given) await media.openMicrophone();
      gate.complete();
      await offering;
      await pumpEventQueue();
      check(opened).equals(given ? 2 : 1);
      check(calls).deepEquals([
        'mic-1 on: false',
        'offer mic-1, open: true',
        'send "${given ? 'mic-2' : ''}"',
      ]);
      check(live).deepEquals({if (given) 'mic-2'});
    });
  }

  for (final when in ['given back and released again', 'released']) {
    final again = when != 'released';
    test('$when ${again ? 'before' : 'as'} the offer takes its microphone, the '
        'call has none open while the offer is made', () async {
      final media = WebRtcRealtimeMedia();
      addTearDown(media.close);
      again ? await media.releaseMicrophone() : await media.openMicrophone();
      final gate = Completer<void>();
      again ? connecting = gate : adding = gate;
      final gathered = gathering = Completer<void>();
      final offering = media.createOffer();
      await pumpEventQueue();
      if (again) await media.openMicrophone();
      await media.releaseMicrophone();
      gate.complete();
      await pumpEventQueue();
      check(opened).equals(1);
      check(live).isEmpty();
      check(calls.last).equals('send ""');
      gathered.complete();
      await offering;
      check(disposed).deepEquals(['mic-1']);
    });
  }

  test('closed while the offer is made, it lets go of the microphone once',
      () async {
    final media = WebRtcRealtimeMedia();
    await media.openMicrophone();
    final gate = connecting = Completer<void>();
    final offering = check(media.createOffer()).throws<StateError>();
    await media.close();
    gate.complete();
    await offering;
    check(live).isEmpty();
    check(disposed).deepEquals(['mic-1']);
  });
}
