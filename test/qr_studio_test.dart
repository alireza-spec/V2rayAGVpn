import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:qr/qr.dart';
import 'package:v2rayag/ui/qr_studio.dart';

void main() {
  test('decodeQrImage extracts text from a generated QR png', () {
    const text = 'vless://example-config-link';
    final qr = QrCode.fromData(
      data: text,
      errorCorrectLevel: QrErrorCorrectLevel.M,
    );
    final image = QrImage(qr);
    const scale = 8, quiet = 4;
    final size = (image.moduleCount + quiet * 2) * scale;
    final canvas = img.Image(width: size, height: size);
    img.fill(canvas, color: img.ColorRgb8(255, 255, 255));
    for (var y = 0; y < image.moduleCount; y++) {
      for (var x = 0; x < image.moduleCount; x++) {
        if (image.isDark(y, x)) {
          img.fillRect(
            canvas,
            x1: (x + quiet) * scale,
            y1: (y + quiet) * scale,
            x2: (x + quiet + 1) * scale - 1,
            y2: (y + quiet + 1) * scale - 1,
            color: img.ColorRgb8(0, 0, 0),
          );
        }
      }
    }
    expect(decodeQrImage(img.encodePng(canvas)), text);
  });

  test('Persian + emoji round-trip encode -> PNG -> decode', () {
    const text = 'سلام دنیا 🌍 تست QR فارسی 😀';
    final qr = QrCode.fromData(
      data: text,
      errorCorrectLevel: QrErrorCorrectLevel.M,
    );
    final image = QrImage(qr);
    const scale = 8, quiet = 4;
    final size = (image.moduleCount + quiet * 2) * scale;
    final canvas = img.Image(width: size, height: size);
    img.fill(canvas, color: img.ColorRgb8(255, 255, 255));
    for (var y = 0; y < image.moduleCount; y++) {
      for (var x = 0; x < image.moduleCount; x++) {
        if (image.isDark(y, x)) {
          img.fillRect(
            canvas,
            x1: (x + quiet) * scale,
            y1: (y + quiet) * scale,
            x2: (x + quiet + 1) * scale - 1,
            y2: (y + quiet + 1) * scale - 1,
            color: img.ColorRgb8(0, 0, 0),
          );
        }
      }
    }
    final decoded = decodeQrImage(img.encodePng(canvas));
    expect(decoded, text);
    expect(decoded, isNot(contains('\uFFFD')));
  });

  test('decodeQrImage returns null for non-QR image', () {
    final canvas = img.Image(width: 64, height: 64);
    img.fill(canvas, color: img.ColorRgb8(255, 255, 255));
    expect(decodeQrImage(img.encodePng(canvas)), isNull);
  });
}
