import 'dart:ui' show Rect;

/// Optional pre-compression edit that produces the pixels handed to
/// `CompressScreen`, so the user sees the comparison preview and chooses
/// output format, quality, metadata, and replace-original vs. copy in one place.
sealed class CompressEdit {
  const CompressEdit();
}

final class CropCompressEdit extends CompressEdit {
  const CropCompressEdit({
    required this.rotationQuarters,
    required this.flipH,
    required this.flipV,
    required this.cropFraction,
    required this.outWidth,
    required this.outHeight,
  });

  final int rotationQuarters;
  final bool flipH;
  final bool flipV;
  final Rect cropFraction;
  final int outWidth;
  final int outHeight;
}

final class UpscaleCompressEdit extends CompressEdit {
  const UpscaleCompressEdit();
}
