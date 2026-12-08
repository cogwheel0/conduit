import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../models/interface_settings.dart';

/// [bytes] scaled down to fit [size], keeping its shape, re-encoded as JPEG
/// when it was one and as PNG otherwise (as the web composer and the
/// phone's attachment service do). Null when it already fits, or is not a
/// picture this can read (it is then uploaded as it is).
({Uint8List bytes, String contentType})? compressImageBytes(
  Uint8List bytes, {
  required String? contentType,
  required ImageCompressionSize size,
}) {
  final type = contentType?.toLowerCase().split(';').first.trim() ?? '';
  if (!type.startsWith('image/') || type == 'image/svg+xml') return null;
  if (size.width == null && size.height == null) return null;
  final img.Image? image;
  try {
    image = img.decodeImage(bytes);
  } on Object {
    return null;
  }
  if (image == null) return null;
  final (w, h) = (image.width, image.height);
  final scale = [
    if (size.width case final max?) max / w,
    if (size.height case final max?) max / h,
  ].reduce((a, b) => a < b ? a : b);
  if (scale >= 1) return null;
  final resized = img.copyResize(
    image,
    width: (w * scale).round().clamp(1, w),
    height: (h * scale).round().clamp(1, h),
    interpolation: img.Interpolation.average,
  );
  final jpeg = type == 'image/jpeg' || type == 'image/jpg';
  return jpeg
      ? (bytes: img.encodeJpg(resized, quality: 90), contentType: 'image/jpeg')
      : (bytes: img.encodePng(resized), contentType: 'image/png');
}
