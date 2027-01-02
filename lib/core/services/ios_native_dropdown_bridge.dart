import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../platform/conduit_platform_apis.g.dart';

import 'package:conduit_core/utils/debug_logger.dart';

void _logNativeDropdownBridgeError(
  String method,
  Object error,
  StackTrace stackTrace, {
  Map<String, Object?> data = const {},
}) {
  DebugLogger.error(
    'native-dropdown-bridge-call-failed',
    scope: 'native-dropdown',
    error: error,
    stackTrace: stackTrace,
    data: {'method': method, ...data},
  );
}

class IosNativeDropdownBridge {
  IosNativeDropdownBridge._();

  static final IosNativeDropdownBridge instance = IosNativeDropdownBridge._();

  final NativeDropdownHostApi _api = NativeDropdownHostApi();

  Future<bool>? _contextMenuInitialization;

  /// Coalesce simultaneous checks, but recheck a later host view.
  Future<bool> initializeContextMenu() =>
      _contextMenuInitialization ??= _initializeContextMenu().whenComplete(
        () => _contextMenuInitialization = null,
      );

  Future<bool> _initializeContextMenu() async {
    try {
      return await _api.initializeContextMenu();
    } catch (error, stackTrace) {
      _logNativeDropdownBridgeError('initializeContextMenu', error, stackTrace);
      return false;
    }
  }

  /// Presents a PNG at global logical bounds. Answers with the choice as soon as it is
  /// made, while the menu still closes; nil means dismissal without selection.
  /// Presentation errors propagate so the caller can activate its fallback.
  Future<String?> showContextMenu({
    required int requestId,
    required Rect sourceRect,
    required List<IosNativeDropdownOption> options,
    required Uint8List previewPng,
  }) async {
    try {
      return await _api.showContextMenu(
        requestId,
        PlatformDropdownRequest(
          options: options.map((option) => option.toPlatform()).toList(),
          sourceRect: _rectToPlatform(sourceRect),
        ),
        previewPng,
      );
    } catch (error, stackTrace) {
      _logNativeDropdownBridgeError('showContextMenu', error, stackTrace);
      rethrow;
    }
  }

  /// Completes as that menu starts to close, or with [gone] once it is gone; at once
  /// where there is none. False when iOS could not say.
  Future<bool> contextMenuCloses(int requestId, {required bool gone}) async {
    try {
      await _api.contextMenuCloses(requestId, gone);
      return true;
    } catch (error, stackTrace) {
      _logNativeDropdownBridgeError('contextMenuCloses', error, stackTrace);
      return false;
    }
  }

  /// Cancels only the identified request; cancellation errors are logged and suppressed.
  Future<void> cancelContextMenu(int requestId) async {
    try {
      await _api.cancelContextMenu(requestId);
    } catch (error, stackTrace) {
      _logNativeDropdownBridgeError('cancelContextMenu', error, stackTrace);
    }
  }

  Future<String?> show({
    required List<IosNativeDropdownOption> options,
    String? title,
    String? message,
    String? cancelLabel,
    Rect? sourceRect,
    bool rethrowErrors = false,
  }) async {
    // The target platform rather than the host's, so that the presentation
    // and its fallbacks run in widget tests that target iOS.
    if (defaultTargetPlatform != TargetPlatform.iOS || options.isEmpty) {
      return null;
    }
    try {
      return await _api.show(
        PlatformDropdownRequest(
          title: title,
          message: message,
          cancelLabel: cancelLabel,
          options: options.map((option) => option.toPlatform()).toList(),
          sourceRect: sourceRect == null ? null : _rectToPlatform(sourceRect),
        ),
      );
    } on PlatformException catch (error, stackTrace) {
      _logNativeDropdownBridgeError(
        'show',
        error,
        stackTrace,
        data: {'optionCount': options.length},
      );
      if (rethrowErrors) rethrow;
      return null;
    } catch (error, stackTrace) {
      _logNativeDropdownBridgeError(
        'show',
        error,
        stackTrace,
        data: {'optionCount': options.length},
      );
      if (rethrowErrors) rethrow;
      return null;
    }
  }

  Future<String?> showFromContext({
    required BuildContext context,
    required List<IosNativeDropdownOption> options,
    String? title,
    String? message,
    String? cancelLabel,
    bool rethrowErrors = false,
  }) {
    return show(
      title: title,
      message: message,
      cancelLabel: cancelLabel,
      options: options,
      sourceRect: _globalRectForContext(context),
      rethrowErrors: rethrowErrors,
    );
  }

  PlatformRect _rectToPlatform(Rect rect) {
    return PlatformRect(
      x: rect.left,
      y: rect.top,
      width: rect.width,
      height: rect.height,
    );
  }

  Rect? _globalRectForContext(BuildContext context) {
    final object = context.findRenderObject();
    if (object is! RenderBox || !object.hasSize) {
      return null;
    }
    final topLeft = object.localToGlobal(Offset.zero);
    return topLeft & object.size;
  }
}

class IosNativeDropdownOption {
  const IosNativeDropdownOption({
    required this.id,
    required this.label,
    this.subtitle,
    this.sfSymbol,
    this.enabled = true,
    this.destructive = false,
  });

  final String id;
  final String label;
  final String? subtitle;
  final String? sfSymbol;
  final bool enabled;
  final bool destructive;

  Map<String, Object?> toMap() {
    return {
      'id': id,
      'label': label,
      'subtitle': subtitle,
      'sfSymbol': sfSymbol,
      'enabled': enabled,
      'destructive': destructive,
    };
  }

  PlatformDropdownOption toPlatform() {
    return PlatformDropdownOption(
      id: id,
      label: label,
      subtitle: subtitle,
      sfSymbol: sfSymbol,
      enabled: enabled,
      destructive: destructive,
    );
  }
}
