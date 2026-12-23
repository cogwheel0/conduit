import 'dart:typed_data';

abstract interface class NativeSpeechPort {
  bool get isSupportedPlatform;
  bool get audioRecoverySupported;
  Future<NativeSttAvailability> checkAvailability({
    String? localeId,
    bool allowOnlineFallback,
  });
  Future<NativeSttLocales> getLocales({String? deviceLocaleId});
  Future<Stream<NativeSttEvent>> startListening({
    String? localeId,
    bool preserveAudioSession,
    bool emitPartialResults,
    bool accumulateResults,
    bool allowOnlineFallback,
    bool emitAudio,
  });
  Future<void> detachListeningEvents();
  Future<void> stopListening();
}

abstract interface class VoiceActivityPort {
  Stream<List<double>> get onSpeechEnd;
  Stream<({double isSpeech, double notSpeech, List<double> frame})>
  get onFrameProcessed;
  Stream<String> get onError;
  Future<void> startListening({
    required int frameSamples,
    required int minSpeechFrames,
    required int preSpeechPadFrames,
    required int redemptionFrames,
    required int endSpeechPadFrames,
    required double positiveSpeechThreshold,
    required double negativeSpeechThreshold,
    required Stream<Uint8List> audioStream,
  });
  Future<void> stopListening();
  Future<void> dispose();
}

class NativeSttAvailability {
  const NativeSttAvailability({
    required this.available,
    this.engine,
    this.reason,
    this.code,
    this.audioRecoverySupported,
  });

  final bool available;
  final String? engine;
  final String? reason;

  /// Names why a start was refused, where a host can tell it apart.
  final String? code;
  final bool? audioRecoverySupported;

  factory NativeSttAvailability.fromMap(Map<Object?, Object?>? map) {
    if (map == null) {
      return const NativeSttAvailability(
        available: false,
        reason: 'No native STT response',
      );
    }

    return NativeSttAvailability(
      available: map['available'] == true,
      engine: map['engine'] as String?,
      reason: map['reason'] as String?,
      code: map['code'] as String?,
      audioRecoverySupported: map['audioRecoverySupported'] as bool?,
    );
  }
}

class NativeSttEvent {
  const NativeSttEvent({
    required this.type,
    this.text,
    this.isFinal = false,
    this.stillCaption = false,
    this.engine,
    this.code,
    this.message,
    this.pcm,
  });

  final String type;
  final String? text;
  final bool isFinal;
  final bool stillCaption;
  final String? engine;
  final String? code;
  final String? message;
  final Uint8List? pcm;

  factory NativeSttEvent.fromMap(Map<Object?, Object?> map) {
    return NativeSttEvent(
      type: (map['type'] as String?) ?? 'unknown',
      text: map['text'] as String?,
      isFinal: map['final'] == true,
      stillCaption: map['stillCaption'] == true,
      engine: map['engine'] as String?,
      code: map['code'] as String?,
      message: map['message'] as String?,
      pcm: map['pcm'] as Uint8List?,
    );
  }
}

class NativeSttLocales {
  const NativeSttLocales({required this.locales, this.systemLocaleId});

  final List<NativeSttLocale> locales;
  final String? systemLocaleId;

  factory NativeSttLocales.fromMap(Map<Object?, Object?>? map) {
    if (map == null) {
      return const NativeSttLocales(locales: <NativeSttLocale>[]);
    }
    final rawLocales = map['locales'];
    final locales = rawLocales is List
        ? rawLocales
              .whereType<Map>()
              .map(
                (entry) =>
                    NativeSttLocale.fromMap(entry.cast<Object?, Object?>()),
              )
              .where((locale) => locale.localeId.isNotEmpty)
              .toList(growable: false)
        : const <NativeSttLocale>[];
    return NativeSttLocales(
      locales: locales,
      systemLocaleId: map['systemLocale'] as String?,
    );
  }
}

class NativeSttLocale {
  const NativeSttLocale({required this.localeId, required this.name});

  final String localeId;
  final String name;

  factory NativeSttLocale.fromMap(Map<Object?, Object?> map) {
    final localeId = (map['localeId'] as String?) ?? '';
    return NativeSttLocale(
      localeId: localeId,
      name: (map['name'] as String?)?.trim().isNotEmpty == true
          ? (map['name'] as String).trim()
          : localeId,
    );
  }
}

class NativeSttException implements Exception {
  const NativeSttException(this.message, {this.code});

  final String message;
  final String? code;

  @override
  String toString() {
    final prefix = code == null ? 'Native STT' : 'Native STT $code';
    return '$prefix: $message';
  }
}
