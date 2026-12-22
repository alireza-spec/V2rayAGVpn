import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:zxing2/qrcode.dart';

import '../app/store.dart';
import '../engine/native.dart';

/// Decode a QR code from image bytes on a background isolate.
/// Image is downscaled first so weak phones never decode a
/// full-resolution photo on the UI thread. Returns null when
/// no QR code is found.
String? decodeQrImage(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  var im = decoded;
  const maxSide = 1200;
  if (im.width > maxSide || im.height > maxSide) {
    im = img.copyResize(
      im,
      width: im.width >= im.height ? maxSide : null,
      height: im.height > im.width ? maxSide : null,
    );
  }
  final pixels = Int32List(im.width * im.height);
  var i = 0;
  for (final p in im) {
    pixels[i++] =
        0xFF000000 | (p.r.toInt() << 16) | (p.g.toInt() << 8) | p.b.toInt();
  }
  for (final invert in [false, true]) {
    try {
      LuminanceSource src = RGBLuminanceSource(im.width, im.height, pixels);
      if (invert) src = InvertedLuminanceSource(src);
      final hints = DecodeHints()..put(DecodeHintType.characterSet, 'UTF-8');
      final result = QRCodeReader().decode(
        BinaryBitmap(HybridBinarizer(src)),
        hints: hints,
      );
      final text = repairQrText(result);
      if (text.isNotEmpty) return text;
    } catch (_) {
      // try inverted / give up
    }
  }
  return null;
}

/// zxing2 hands the raw byte segment to the charset codec as a
/// signed Int8List, so every UTF-8 byte >= 0x80 (all Persian /
/// emoji bytes) decodes as U+FFFD even with the UTF-8 hint —
/// English survives, Persian shows as �. Reinterpret the byte
/// segments as unsigned UTF-8 ourselves: a single segment is
/// the whole payload; in mixed payloads each run of � is one
/// byte segment, spliced back in order when its length matches.
String repairQrText(Result result) {
  final text = result.text;
  if (!text.contains('\uFFFD')) return text;
  final meta = result.resultMetadata[ResultMetadataType.byteSegments];
  if (meta is! List || meta.isEmpty) return text;
  final segments = <String>[];
  for (final seg in meta) {
    if (seg is! List<int>) return text;
    try {
      segments.add(utf8.decode([for (final b in seg) b & 0xFF]));
    } catch (_) {
      return text; // not UTF-8 bytes: keep the decoder's verdict
    }
  }
  if (segments.length == 1 && !segments.single.contains('\uFFFD')) {
    // Whole-payload byte segment (what this app and most QR
    // generators emit): every payload byte became exactly one
    // character in the mangled text (ASCII as itself, each
    // UTF-8 byte >= 0x80 as one �), so equal lengths prove the
    // segment is the whole payload and its UTF-8 reading is
    // the text. Longer text means non-byte segments added
    // characters around it — the �-run splice below applies.
    if (text.length == (meta.single as List<int>).length) {
      return segments.single;
    }
  }
  var out = text;
  var offset = 0;
  final runs = RegExp('\uFFFD+').allMatches(text).toList();
  if (runs.length != segments.length) return text;
  for (var i = 0; i < runs.length; i++) {
    final segBytes = (meta[i] as List<int>).length;
    if (runs[i].end - runs[i].start != segBytes) return text;
    out = out.replaceRange(
      runs[i].start + offset,
      runs[i].end + offset,
      segments[i],
    );
    offset += segments[i].length - segBytes;
  }
  return out.contains('\uFFFD') ? text : out;
}

/// Pick an image and decode its QR text (background isolate).
/// Null when cancelled or no QR found.
Future<String?> pickQrText() async {
  final f = await FilePicker.pickFile(type: FileType.image);
  if (f == null) return null;
  final bytes = await f.readAsBytes();
  return compute(decodeQrImage, bytes);
}

class QrStudioPage extends StatefulWidget {
  const QrStudioPage(this.s, {super.key});
  final Store s;
  @override
  State<QrStudioPage> createState() => _QrStudioState();
}

class _QrStudioState extends State<QrStudioPage> {
  final _ctl = TextEditingController();
  final _qrKey = GlobalKey();
  Timer? _debounce;
  String _qrData = '';
  String _extracted = '';
  bool _decoding = false;

  String _tr(String en, String fa) => widget.s.fa ? fa : en;

  @override
  void dispose() {
    _debounce?.cancel();
    _ctl.dispose();
    super.dispose();
  }

  void _toast(String m) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
    }
  }

  Future<Uint8List?> _qrPng() async {
    final boundary =
        _qrKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 3);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List();
  }

  Future<void> _saveQr() async {
    try {
      final bytes = await _qrPng();
      if (bytes == null) return;
      await FilePicker.saveFile(fileName: 'v2rayag-qr.png', bytes: bytes);
    } catch (_) {
      _toast(_tr('Could not save the image', 'ذخیره عکس نشد'));
    }
  }

  Future<void> _shareQr() async {
    try {
      final bytes = await _qrPng();
      if (bytes == null || !await Native.shareImage(bytes)) {
        _toast(_tr('Could not share the image', 'اشتراک عکس نشد'));
      }
    } catch (_) {
      _toast(_tr('Could not share the image', 'اشتراک عکس نشد'));
    }
  }

  Future<void> _pickAndDecode() async {
    final f = await FilePicker.pickFile(type: FileType.image);
    if (f == null || !mounted) return;
    setState(() => _decoding = true);
    try {
      final bytes = await f.readAsBytes();
      final text = await compute(decodeQrImage, bytes);
      if (!mounted) return;
      setState(() {
        _decoding = false;
        _extracted = text ?? '';
      });
      if (text == null) {
        _toast(_tr('No QR code found in this image', 'تو این عکس QR پیدا نشد'));
      }
    } catch (_) {
      if (mounted) setState(() => _decoding = false);
      _toast(_tr('Could not read this image', 'این عکس خوانده نشد'));
    }
  }

  Widget _glass(BuildContext context, Widget child) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withOpacity(.45),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cs.outlineVariant.withOpacity(.6)),
      ),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    return Scaffold(
      appBar: AppBar(title: Text(_tr('QR Code studio', 'استودیو QR'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _glass(
            context,
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _tr('Make a QR code', 'ساخت QR'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _ctl,
                  minLines: 2,
                  maxLines: 5,
                  decoration: InputDecoration(
                    labelText: _tr(
                      'Text, config or subscription link',
                      'متن، کانفیگ یا لینک اشتراک',
                    ),
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.content_paste),
                      tooltip: _tr('Paste', 'چسباندن'),
                      onPressed: () async {
                        final d = await Clipboard.getData('text/plain');
                        if (d?.text != null) {
                          _ctl.text = d!.text!;
                          setState(() => _qrData = d.text!.trim());
                        }
                      },
                    ),
                  ),
                  onChanged: (v) {
                    _debounce?.cancel();
                    _debounce = Timer(const Duration(milliseconds: 350), () {
                      if (mounted) setState(() => _qrData = v.trim());
                    });
                  },
                ),
                if (_qrData.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Center(
                    child: RepaintBoundary(
                      key: _qrKey,
                      child: Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: QrImageView(
                          // qr_flutter encodes data as UTF-8 bytes
                          // (QrByte); no ECI segment exists in the
                          // qr package, so decoders must guess —
                          // UTF-8 is the universal guess for
                          // non-ASCII payloads, and our own decoder
                          // forces it (see repairQrText).
                          data: _qrData,
                          version: QrVersions.auto,
                          errorCorrectionLevel: QrErrorCorrectLevel.M,
                          size: 230,
                          backgroundColor: Colors.white,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.tonalIcon(
                          icon: const Icon(Icons.download_outlined, size: 18),
                          label: Text(_tr('Save image', 'ذخیره عکس')),
                          onPressed: _saveQr,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton.tonalIcon(
                          icon: const Icon(Icons.share_outlined, size: 18),
                          label: Text(_tr('Share', 'اشتراک')),
                          onPressed: _shareQr,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.tonalIcon(
                          icon: const Icon(Icons.copy, size: 18),
                          label: Text(_tr('Copy text', 'کپی متن')),
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: _qrData),
                            );
                            _toast(s.t('copied'));
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
          _glass(
            context,
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _tr('Read a QR code from an image', 'خواندن QR از عکس'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 10),
                FilledButton.tonalIcon(
                  icon: _decoding
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.image_outlined, size: 18),
                  label: Text(
                    _tr('Pick an image from the phone', 'انتخاب عکس از گوشی'),
                  ),
                  onPressed: _decoding ? null : _pickAndDecode,
                ),
                if (_extracted.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.surface
                          .withOpacity(.6),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: Theme.of(context).colorScheme.outlineVariant
                            .withOpacity(.6),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: SelectableText(_extracted)),
                        IconButton(
                          icon: const Icon(Icons.copy, size: 20),
                          tooltip: _tr('Copy', 'کپی'),
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: _extracted),
                            );
                            _toast(s.t('copied'));
                          },
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.tonalIcon(
                    icon: const Icon(Icons.download_done_outlined, size: 18),
                    label: Text(
                      _tr(
                        'Import if it is a config / subscription',
                        'وارد کردن اگر کانفیگ یا اشتراک است',
                      ),
                    ),
                    onPressed: () async {
                      final r = await s.addText(_extracted);
                      _toast('${_tr('Imported', 'وارد شد')}: $r');
                    },
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
