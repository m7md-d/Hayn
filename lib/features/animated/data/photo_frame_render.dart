import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'photo_animation.dart';

/// The editor preview and encoder both use this geometry. The source is
/// upright and the uncovered output area is transparent.
({ui.Rect source, ui.Rect destination}) photoFrameRects(
  ui.Size sourceSize,
  ui.Size canvasSize,
  PhotoFraming framing,
) {
  final crop = framing.crop;
  final source = ui.Rect.fromLTRB(
    crop.left * sourceSize.width,
    crop.top * sourceSize.height,
    crop.right * sourceSize.width,
    crop.bottom * sourceSize.height,
  );
  final scale = math.min(
    canvasSize.width / source.width,
    canvasSize.height / source.height,
  );
  final width = source.width * scale;
  final height = source.height * scale;
  return (
    source: source,
    destination: ui.Rect.fromLTWH(
      (canvasSize.width - width) * (framing.position.dx + 1) / 2,
      (canvasSize.height - height) * (framing.position.dy + 1) / 2,
      width,
      height,
    ),
  );
}

Future<Uint8List> renderPhotoFrame(
  Uint8List bytes,
  PhotoFrame frame,
  int width,
  int height, {
  bool rawRgba = false,
}) async {
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromUint8List(bytes),
    getTargetSize: (w, h) {
      final crop = frame.framing.crop;
      final scale = math.min(
        1.0,
        math.min(width / (w * crop.width), height / (h * crop.height)),
      );
      return ui.TargetImageSize(
        width: math.max(1, (w * scale).round()),
        height: math.max(1, (h * scale).round()),
      );
    },
  );
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      final rects = photoFrameRects(
        ui.Size(image.width.toDouble(), image.height.toDouble()),
        ui.Size(width.toDouble(), height.toDouble()),
        frame.framing,
      );
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawImageRect(
        image,
        rects.source,
        rects.destination,
        ui.Paint()..filterQuality = ui.FilterQuality.medium,
      );
      final picture = recorder.endRecording();
      try {
        final fitted = await picture.toImage(width, height);
        try {
          final data = await fitted.toByteData(
            format: rawRgba
                ? ui.ImageByteFormat.rawStraightRgba
                : ui.ImageByteFormat.png,
          );
          if (data == null) {
            throw StateError('Could not render animation frame');
          }
          return data.buffer.asUint8List(
            data.offsetInBytes,
            data.lengthInBytes,
          );
        } finally {
          fitted.dispose();
        }
      } finally {
        picture.dispose();
      }
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}
