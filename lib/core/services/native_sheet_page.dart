import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/services.dart';

import 'native_sheet_bridge.dart';

const _channel = MethodChannel(NativeSheetBridge.nativeSheetChannelName);

/// Opens page [detailId] of the open native Settings sheet over the one it
/// shows. Returns false when the sheet isn't open or doesn't know the page.
Future<bool> openNativeSheetPage(String detailId) async {
  if (!NativeSheetBridge.instance.isAvailable) return false;
  try {
    return await _channel.invokeMethod<bool>('openDetail', detailId) ?? false;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'open-detail-failed',
      scope: 'native-sheet',
      error: error,
      stackTrace: stackTrace,
    );
    return false;
  }
}
