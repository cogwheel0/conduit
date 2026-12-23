import 'dart:developer' as developer;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart';
import 'package:conduit_core/voice/voice_routing.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

import '../utils/current_localizations.dart';

part 'callkit_service.g.dart';

/// Thin wrapper around `flutter_callkit_incoming` for voice calls.
class CallKitService implements VoiceCallKitPort {
  CallKitService({Uuid? uuid})
    : _uuid = uuid ?? const Uuid(),
      _callKitAllowed = _computeCallKitAllowed();

  final Uuid _uuid;
  final bool _callKitAllowed;
  bool _loggedCallKitDisabled = false;
  static const int _defaultCallDurationMs = 2 * 60 * 60 * 1000; // 2 hours

  /// The Telecom call the plugin hosts an Android call in, as
  /// `TelecomCallBridge.kt` answers for it.
  static const MethodChannel _androidTelecomCallChannel = MethodChannel(
    'app.cogwheel.conduit/telecom_call',
  );

  /// Calls started here and not ended yet.
  final Set<String> _liveCallIds = <String>{};

  /// Runs the Android Telecom handoff on a test host, where the bridge channel
  /// is mocked. The real platform check still wins on a device.
  @visibleForTesting
  bool debugTreatAsAndroid = false;

  bool get _isAndroid => Platform.isAndroid || debugTreatAsAndroid;

  /// Returns whether CallKit can be used on this device/region.
  @override
  bool get isAvailable => _callKitAllowed;

  /// Requests the notification/full-screen intent permissions needed on Android.
  @override
  Future<void> requestPermissions() async {
    if (!_shouldUseCallKit('request permissions')) return;
    final l10n = currentAppLocalizations();

    await _safe(
      () => FlutterCallkitIncoming.requestNotificationPermission(<
        String,
        dynamic
      >{
        'title': l10n.notificationPermissionTitle,
        'rationaleMessagePermission': l10n.callNotificationPermissionRationale,
        'postNotificationMessageRequired': l10n.callNotificationPermissionPost,
      }),
    );
    // Full-screen intent permission not needed for outgoing-only calls.
  }

  /// Starts an outgoing call with the native UI and returns the call id.
  @override
  Future<String?> startOutgoingVoiceCall({
    required String calleeName,
    required String handle,
    String? avatar,
    int? durationMs,
  }) async {
    if (!_shouldUseCallKit('start call')) return null;

    final id = _uuid.v4();
    final params = _buildParams(
      id: id,
      callerName: calleeName,
      handle: handle,
      avatar: avatar,
      durationMs: durationMs ?? _defaultCallDurationMs,
    );
    try {
      await FlutterCallkitIncoming.startCall(params);
      _liveCallIds.add(id);
      return id;
    } catch (error, stackTrace) {
      developer.log(
        'CallKit startCall failed: $error',
        name: 'callkit',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  /// Marks the current call as connected: iOS shows an incrementing timer,
  /// and Android's Telecom call moves from dialing to active.
  ///
  /// On Android the plugin places the call in Telecom a moment after
  /// [startOutgoingVoiceCall] returns, and drops a connected signal that
  /// arrives before Telecom's connection does. The call then stays dialing:
  /// Telecom ends it two minutes in, and it blocks the user's own phone calls
  /// until then (issue #846). Standard calls mark themselves connected within
  /// that moment, so this waits for the connection before telling the plugin.
  @override
  Future<void> markCallConnected(String id) async {
    if (!_shouldUseCallKit('mark call connected')) return;

    if (_isAndroid) {
      await _awaitTelecomConnection(id);
      // Hung up while Telecom set the call up. Connecting it now would put
      // the plugin's ongoing-call notification back up after the call.
      if (!_liveCallIds.contains(id)) return;
    }
    try {
      await FlutterCallkitIncoming.setCallConnected(id);
    } catch (error, stackTrace) {
      developer.log(
        'CallKit setCallConnected failed: $error',
        name: 'callkit',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Waits until Telecom has created the plugin's connection for call [id],
  /// or the bridge gives up on it.
  Future<void> _awaitTelecomConnection(String id) async {
    try {
      await _androidTelecomCallChannel.invokeMethod<bool>(
        'awaitConnection',
        <String, Object?>{'callId': id},
      );
    } catch (error, stackTrace) {
      developer.log(
        'Telecom connection wait failed: $error',
        name: 'callkit',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Ends a specific call id.
  @override
  Future<void> endCall(String id) async {
    if (!_shouldUseCallKit('end call')) return;

    _liveCallIds.remove(id);
    await _safe(() => FlutterCallkitIncoming.endCall(id));
  }

  /// Clears all ongoing/missed calls.
  Future<void> endAllCalls() async {
    if (!_shouldUseCallKit('end all calls')) return;

    _liveCallIds.clear();
    await _safe(FlutterCallkitIncoming.endAllCalls);
  }

  /// Returns the platform VOIP token (iOS PushKit) when available.
  Future<String?> getVoipToken() async {
    if (!_shouldUseCallKit('fetch VoIP token')) return null;

    final token = await _safe<dynamic>(
      () => FlutterCallkitIncoming.getDevicePushTokenVoIP(),
    );
    if (token == null) return null;
    if (token is String) return token;
    return token.toString();
  }

  /// Returns the raw active call list from the plugin.
  Future<List<Map<String, dynamic>>> activeCalls() async {
    if (!_shouldUseCallKit('fetch active calls')) {
      return <Map<String, dynamic>>[];
    }

    final calls = await _safe<dynamic>(FlutterCallkitIncoming.activeCalls);
    if (calls is List) {
      return calls
          .whereType<Map<dynamic, dynamic>>()
          .map(Map<String, dynamic>.from)
          .toList();
    }
    return <Map<String, dynamic>>[];
  }

  /// Checks for active calls and clears them if they are not tracked by the app.
  @override
  Future<void> checkAndCleanActiveCalls() async {
    if (!_shouldUseCallKit('check active calls')) return;

    try {
      final calls = await activeCalls();
      if (calls.isNotEmpty) {
        developer.log(
          'Found ${calls.length} active CallKit calls on startup. Cleaning up.',
          name: 'callkit',
        );
        await endAllCalls();
      }
    } catch (error, stackTrace) {
      developer.log(
        'Failed to clean up active calls: $error',
        name: 'callkit',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// The CallKit events a voice call reacts to (end, decline, timeout, hold
  /// and mute from the system UI), mapped to the core's call events.
  @override
  Stream<VoiceCallKitEvent> get events {
    if (!_callKitAllowed) {
      return const Stream<VoiceCallKitEvent>.empty();
    }
    return FlutterCallkitIncoming.onEvent
        .map(voiceCallKitEventFrom)
        .where((event) => event != null)
        .cast<VoiceCallKitEvent>()
        .map((event) {
          // Hung up from the system UI: the call ends without [endCall], and
          // a connected signal still waiting on Telecom must not follow it.
          if (event is VoiceCallKitEnded) _liveCallIds.remove(event.callId);
          return event;
        });
  }

  /// The core event for a plugin [event], or null when a voice call does not
  /// react to it.
  ///
  /// CallKit names a call by its own spelling of the id, in upper case, where
  /// the event is its own (hold, mute); the call was started in lower case.
  static VoiceCallKitEvent? voiceCallKitEventFrom(CallEvent? event) {
    return switch (event) {
      CallEventActionCallEnded(:final callKitParams) => VoiceCallKitEnded(
        callKitParams.id.toLowerCase(),
      ),
      CallEventActionCallDecline(:final callKitParams) => VoiceCallKitEnded(
        callKitParams.id.toLowerCase(),
      ),
      CallEventActionCallTimeout(:final id) => VoiceCallKitEnded(
        id.toLowerCase(),
      ),
      CallEventActionCallToggleMute(:final id, :final isMuted) =>
        VoiceCallKitMuteToggled(id.toLowerCase(), isMuted: isMuted),
      CallEventActionCallToggleHold(:final id, :final isOnHold) =>
        VoiceCallKitHoldChanged(id.toLowerCase(), isOnHold: isOnHold),
      _ => null,
    };
  }

  CallKitParams _buildParams({
    required String id,
    required String callerName,
    required String handle,
    String? avatar,
    int durationMs = _defaultCallDurationMs,
  }) {
    final l10n = currentAppLocalizations();
    return CallKitParams(
      id: id,
      nameCaller: callerName,
      appName: 'Conduit',
      avatar: avatar,
      handle: handle,
      type: 0, // 0 = audio call
      duration: durationMs,
      missedCallNotification: NotificationParams(
        showNotification: true,
        isShowCallback: true,
        subtitle: l10n.missedCall,
        callbackText: l10n.callBack,
      ),
      callingNotification: NotificationParams(
        showNotification: true,
        isShowCallback: true,
        subtitle: l10n.calling,
        callbackText: l10n.hangUp,
      ),
      extra: const <String, dynamic>{'transport': 'voice'},
      android: AndroidParams(
        isCustomNotification: true,
        isShowLogo: true,
        ringtonePath: 'system_ringtone_default',
        backgroundColor: '#0D1726',
        actionColor: '#4CAF50',
        textAccept: l10n.acceptCall,
        textDecline: l10n.declineCall,
        incomingCallNotificationChannelName: l10n.incomingCallChannelName,
        missedCallNotificationChannelName: l10n.missedCallChannelName,
      ),
      ios: const IOSParams(
        iconName: '',
        handleType: 'generic',
        // Calling back from the Phone app's Recents only opens Conduit (#590).
        includesCallsInRecents: false,
        supportsVideo: false,
        audioSessionMode: 'voiceChat',
        audioSessionActive: false,
        configureAudioSession: false,
        audioSessionPreferredSampleRate: 44100.0,
        audioSessionPreferredIOBufferDuration: 0.005,
        supportsDTMF: true,
        supportsHolding: true,
        supportsGrouping: false,
        supportsUngrouping: false,
        ringtonePath: 'system_ringtone_default',
      ),
    );
  }

  Future<T?> _safe<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (error, stackTrace) {
      developer.log(
        'CallKit error: $error',
        name: 'callkit',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  bool _shouldUseCallKit(String reason) {
    if (_callKitAllowed) return true;
    if (_loggedCallKitDisabled) return false;
    _loggedCallKitDisabled = true;
    developer.log(
      'CallKit disabled on iOS devices set to mainland China; '
      'skipping $reason.',
      name: 'callkit',
    );
    return false;
  }

  static bool _computeCallKitAllowed() => PhoneVoiceHost.forSystem(
    Platform.operatingSystem,
  ).callKitRegionAllowed(ui.PlatformDispatcher.instance.locale.countryCode);
}

@Riverpod(keepAlive: true)
CallKitService callKitService(Ref ref) => CallKitService();
