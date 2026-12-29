import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/src/rust/engine/inspect.dart';
import 'package:hayn/src/rust/api/size.dart';
import 'package:hayn/src/rust/engine/estimate/model.dart';
import 'package:hayn/src/rust/frb_generated.dart';

/// DarkLib's size estimator for tests without the library: a photo is 1000
/// bytes by its dimensions and 400 once looked at, whatever the output.
class FakeSizeBatch extends Fake implements SizeBatch {
  FakeSizeBatch(this.images);
  final List<SizeSource> images;
  final looked = <int, String>{};
  (int, int)? pixels;
  List<Output?> outputs = [];
  bool _disposed = false;

  @override
  bool get isDisposed => _disposed;
  @override
  void dispose() => _disposed = true;

  int _size(int i) => looked.containsKey(i) ? 400 : 1000;
  SizeEstimate _around(int v) =>
      SizeEstimate(low: v ~/ 2, expected: v, high: v * 2);

  @override
  Future<Uint32List> order({required int count}) async => Uint32List.fromList([
    for (var i = 0; i < images.length && i < count; i++) i,
  ]);
  @override
  Future<void> lookFile({required int index, required List<int> bytes}) async {
    if (bytes.length < 10) throw 'not an image';
    looked[index] = 'file';
  }

  @override
  Future<void> lookThumbnail({
    required int index,
    required List<int> bytes,
  }) async {
    if (bytes.length < 10) throw 'not an image';
    looked.putIfAbsent(index, () => 'thumbnail');
  }

  @override
  Future<void> lookPixels({
    required int index,
    required int width,
    required int height,
    required List<int> rgba,
  }) async {
    expectSync(rgba, hasLength(width * height * 4));
    looked[index] = 'pixels';
    pixels = (width, height);
  }

  @override
  SizeEstimate? image({
    required int index,
    required Output output,
    required int quality,
  }) => _around(_size(index));
  @override
  Future<SizeEstimate> total({
    required List<Output?> outputs,
    required int quality,
  }) async {
    expectSync(outputs, hasLength(images.length));
    this.outputs = outputs;
    return _around(
      [
        for (var i = 0; i < images.length; i++)
          outputs[i] == null ? 0 : _size(i),
      ].sum,
    );
  }
}

extension on List<int> {
  int get sum => fold(0, (a, b) => a + b);
}

class FakeSizeApi extends Fake implements DarkLibApi {
  final batches = <FakeSizeBatch>[];
  @override
  SizeBatch crateApiSizeSizeBatchNew({required List<SizeSource> images}) {
    batches.add(FakeSizeBatch(images));
    return batches.last;
  }

  @override
  Future<SizeBatch> crateApiSizeSizeBatchAfter({
    required SizeBatch before,
    required List<SizeSource> images,
    required List<int?> from,
  }) async {
    final last = before as FakeSizeBatch;
    expectSync(last.isDisposed, isFalse);
    final next = FakeSizeBatch(images);
    for (final (at, i) in from.indexed) {
      if (last.looked[i] case final how?) next.looked[at] = how;
    }
    batches.add(next);
    return next;
  }

  /// Of any image: stored upright.
  @override
  Future<Facts> crateApiInspectInspectImage({required List<int> bytes}) async =>
      _Upright();
}

class _Upright extends Fake implements Facts {
  @override
  int get orientation => 1;
  @override
  int get width => 0;
  @override
  int get height => 0;
  @override
  int get bitDepth => 0;
  @override
  Presence get alpha => Presence.unknown;
  @override
  Presence get gainMap => Presence.unknown;
  @override
  Transfer get transfer => Transfer.unknown;
}
