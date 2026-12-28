import 'package:flutter/foundation.dart';

/// How an answer to a question over Settings is drawn.
enum NativeSheetAlertStyle {
  /// An ordinary answer.
  normal,

  /// The answer that leaves things as they are.
  cancel,

  /// An answer that loses something.
  destructive;

  /// The name the native side reads.
  String get platformName => switch (this) {
    normal => 'default',
    cancel => 'cancel',
    destructive => 'destructive',
  };
}

/// One answer to a question asked over Settings.
@immutable
class NativeSheetAlertAction {
  const NativeSheetAlertAction(
    this.id,
    this.label, {
    this.style = NativeSheetAlertStyle.normal,
  });

  final String id;
  final String label;
  final NativeSheetAlertStyle style;
}
