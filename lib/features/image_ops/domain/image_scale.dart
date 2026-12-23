import 'dart:math' as math;

/// The size the user chose in compression (IMG-78), as a fraction of the
/// source's sides: one choice for a batch whose photos differ.
typedef ImageSize = ({int width, int height});

/// [width]×[height] at [scale], each side rounded and never below a pixel.
ImageSize scaledSize(int width, int height, double scale) => scale >= 1
    ? (width: width, height: height)
    : (
        width: math.max(1, (width * scale).round()),
        height: math.max(1, (height * scale).round()),
      );
