import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../shared/widgets/widgets.dart';
import '../../image_ops/presentation/widgets/crop_canvas.dart';
import '../data/photo_animation.dart';
import '../data/photo_frame_render.dart';

class PhotoFramingScreen extends StatefulWidget {
  const PhotoFramingScreen({
    required this.photo,
    required this.framing,
    required this.canvasAspect,
    super.key,
  });

  final Future<({Uint8List bytes, Size size})?> photo;
  final PhotoFraming framing;
  final double canvasAspect;

  @override
  State<PhotoFramingScreen> createState() => _PhotoFramingScreenState();
}

class _PhotoFramingScreenState extends State<PhotoFramingScreen> {
  late Rect _crop = widget.framing.crop;
  late Offset _position = widget.framing.position;
  int _reset = 0;
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    _loadPreview();
  }

  Future<void> _loadPreview() async {
    try {
      final photo = await widget.photo;
      if (!mounted || photo == null) return;
      final codec = await ui.instantiateImageCodec(photo.bytes);
      try {
        final image = (await codec.getNextFrame()).image;
        if (mounted) {
          setState(() => _image = image);
        } else {
          image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } catch (_) {
      // The crop canvas already reports a thumbnail that cannot be decoded.
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return FutureBuilder(
      future: widget.photo,
      builder: (context, snapshot) {
        final photo = snapshot.data;
        return Scaffold(
          appBar: HaynModalAppBar(
            title: l.photoFraming,
            doneLabel: l.commonDone,
            onDone: photo == null
                ? null
                : () => Navigator.pop(
                    context,
                    PhotoFraming(crop: _crop, position: _position),
                  ),
          ),
          body: photo == null
              ? Center(
                  child: snapshot.connectionState == ConnectionState.done
                      ? Text(l.actionFailed)
                      : const CircularProgressIndicator(),
                )
              : SafeArea(
                  child: Column(
                    children: [
                      Expanded(
                        child: CropCanvas(
                          key: ValueKey(_reset),
                          imageBytes: photo.bytes,
                          imageWidth: photo.size.width.round(),
                          imageHeight: photo.size.height.round(),
                          rotationQuarters: 0,
                          flipH: false,
                          flipV: false,
                          aspectRatio: null,
                          initialFraction: _crop,
                          onChange: (rect) {
                            if (rect != _crop) setState(() => _crop = rect);
                          },
                        ),
                      ),
                      if (_image case final image?)
                        SizedBox(
                          height: 90,
                          child: AspectRatio(
                            aspectRatio: widget.canvasAspect,
                            child: ColoredBox(
                              color: Theme.of(context).colorScheme.scrim,
                              child: CustomPaint(
                                painter: _PlacementPainter(
                                  image,
                                  PhotoFraming(
                                    crop: _crop,
                                    position: _position,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      HaynValueSlider(
                        label: l.photoHorizontalPosition,
                        valueLabel: '${(_position.dx * 100).round()}%',
                        semanticFormatter: (v) => '${(v * 100).round()}%',
                        value: _position.dx,
                        min: -1,
                        max: 1,
                        onChanged: (value) => setState(
                          () => _position = Offset(value, _position.dy),
                        ),
                      ),
                      HaynValueSlider(
                        label: l.photoVerticalPosition,
                        valueLabel: '${(_position.dy * 100).round()}%',
                        semanticFormatter: (v) => '${(v * 100).round()}%',
                        value: _position.dy,
                        min: -1,
                        max: 1,
                        onChanged: (value) => setState(
                          () => _position = Offset(_position.dx, value),
                        ),
                      ),
                      TextButton(
                        onPressed: () => setState(() {
                          _crop = const PhotoFraming().crop;
                          _position = Offset.zero;
                          _reset++;
                        }),
                        child: Text(l.cropReset),
                      ),
                    ],
                  ),
                ),
        );
      },
    );
  }
}

class _PlacementPainter extends CustomPainter {
  const _PlacementPainter(this.image, this.framing);
  final ui.Image image;
  final PhotoFraming framing;

  @override
  void paint(Canvas canvas, Size size) {
    final rects = photoFrameRects(
      Size(image.width.toDouble(), image.height.toDouble()),
      size,
      framing,
    );
    canvas.drawImageRect(
      image,
      rects.source,
      rects.destination,
      Paint()..filterQuality = FilterQuality.medium,
    );
  }

  @override
  bool shouldRepaint(_PlacementPainter oldDelegate) =>
      image != oldDelegate.image ||
      framing.crop != oldDelegate.framing.crop ||
      framing.position != oldDelegate.framing.position;
}
