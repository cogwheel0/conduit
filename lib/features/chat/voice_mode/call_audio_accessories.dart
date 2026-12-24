import 'package:audio_session/audio_session.dart';

/// Device types that give a call somewhere to play other than the phone
/// itself. Built-in earpiece, speaker and microphone are deliberately absent.
///
/// So are A2DP and AirPlay. A voice call runs the session in communication
/// mode, which cannot route to either, so a device offering only those is not
/// somewhere the call can play. Headsets that also speak HFP still show up
/// here as [AudioDeviceType.bluetoothSco].
const Set<AudioDeviceType> externalCallAccessoryTypes = {
  AudioDeviceType.wiredHeadset,
  AudioDeviceType.wiredHeadphones,
  AudioDeviceType.headsetMic,
  AudioDeviceType.bluetoothSco,
  AudioDeviceType.bluetoothLe,
  AudioDeviceType.usbAudio,
  AudioDeviceType.hearingAid,
  AudioDeviceType.carAudio,
  AudioDeviceType.dock,
  AudioDeviceType.lineAnalog,
  AudioDeviceType.lineDigital,
  AudioDeviceType.hdmi,
  AudioDeviceType.hdmiArc,
};
