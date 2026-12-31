import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('app.cogwheel.conduit/platform_environment');

/// How long Android wants a notice with a button to stay (`NoticeTime.kt`):
/// until it is closed, or for some time at least.
typedef NoticeTime = ({bool untilClosed, Duration atLeast});

const _unasked = (untilClosed: false, atLeast: Duration.zero);

/// As it was read last. Nothing is asked for before that, and everywhere else.
NoticeTime get noticeTime => _noticeTime;
NoticeTime _noticeTime = _unasked;

@visibleForTesting
void debugSetNoticeTime([NoticeTime time = _unasked]) => _noticeTime = time;

/// Asks Android, as the app starts and each time it comes back: these are
/// settings made elsewhere.
Future<void> readNoticeTime() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  try {
    final now = await _channel.invokeMapMethod<String, Object?>('noticeTime');
    if (now == null) return;
    _noticeTime = (
      untilClosed: now['untilClosed'] == true,
      atLeast: Duration(milliseconds: now['atLeastMs'] as int? ?? 0),
    );
  } catch (_) {
    // What was read last still is the best there is.
  }
}
