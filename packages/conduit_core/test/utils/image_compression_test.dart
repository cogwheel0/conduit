import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/utils/image_compression.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

Uint8List _png(int width, int height) =>
    img.encodePng(img.Image(width: width, height: height));

Uint8List _jpeg(int width, int height) =>
    img.encodeJpg(img.Image(width: width, height: height));

void main() {
  test('a picture larger than the size is scaled down within it, keeping '
      'its shape and its format', () {
    final png = compressImageBytes(
      _png(400, 200),
      contentType: 'image/png',
      size: (width: 100, height: 100),
    )!;
    final decoded = img.decodePng(png.bytes)!;
    check(decoded.width).equals(100);
    check(decoded.height).equals(50);
    check(png.contentType).equals('image/png');

    final jpeg = compressImageBytes(
      _jpeg(300, 600),
      contentType: 'image/jpeg',
      size: (width: null, height: 150),
    )!;
    final jpegImage = img.decodeJpg(jpeg.bytes)!;
    check(jpegImage.width).equals(75);
    check(jpegImage.height).equals(150);
    check(jpeg.contentType).equals('image/jpeg');
  });

  test('a picture that already fits, or what is not a picture, is left '
      'as it is', () {
    check(
      compressImageBytes(
        _png(80, 40),
        contentType: 'image/png',
        size: (width: 100, height: 100),
      ),
    ).isNull();
    check(
      compressImageBytes(
        Uint8List.fromList('plain text'.codeUnits),
        contentType: 'text/plain',
        size: (width: 10, height: 10),
      ),
    ).isNull();
    check(
      compressImageBytes(
        Uint8List.fromList('not a png'.codeUnits),
        contentType: 'image/png',
        size: (width: 10, height: 10),
      ),
    ).isNull();
  });
}
