import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/src/rust/api/size.dart';
import 'package:hayn/src/rust/engine/estimate/model.dart';
import 'package:hayn/src/rust/engine/format.dart';
import 'package:hayn/src/rust/frb_generated.dart';

// DarkLib's estimator through the bindings, on the real library, with the
// times a screen would wait (docs/size-estimation-research/CALIBRATION.md).
// Needs `cargo build --release` in native/darklib and the bench's images:
//   flutter test --no-pub tool/size_bench/api_test.dart
// Under `taskpolicy -b` it runs on the Mac's slow cores.

const _dir = 'test-data/size-bench/src';
const _formats = {'jpg': ImageFormat.jpeg, 'png': ImageFormat.png};

void main() {
  test('a batch of 1000 through the bindings', () async {
    await DarkLib.init(
      externalLibrary: ExternalLibrary.open(
        'native/darklib/target/release/libdarklib.dylib',
      ),
    );
    final files = [
      for (final line in File(
        'tool/size_bench/manifest.csv',
      ).readAsLinesSync().skip(1))
        if (line.split(',') case [
          final id,
          _,
          _,
          _,
          _,
          final f,
          ...final rest,
        ] when _formats.containsKey(f) && File('$_dir/$id.$f').existsSync())
          (
            path: '$_dir/$id.$f',
            source: SizeSource(
              width: int.parse(rest[0]),
              height: int.parse(rest[1]),
              bytes: int.parse(rest[2]),
              format: _formats[f]!,
              scale: 1,
            ),
          ),
    ];
    final images = [for (var i = 0; i < 1000; i++) files[i % files.length]];

    final watch = Stopwatch()..start();
    void lap(String what) {
      debugPrintSynchronously('$what: ${watch.elapsedMicroseconds / 1000} ms');
      watch.reset();
    }

    final batch = SizeBatch(images: [for (final i in images) i.source]);
    SizeEstimate total() => batch.total(output: Output.avif8, quality: 80);
    double width(SizeEstimate e) => e.high / e.low;
    final blind = total();
    lap('the first number');
    final order = await batch.order(count: 1000);
    lap('the order');

    // Four at a time, as an app would.
    Future<void> look(Iterable<int> indexes) {
      final left = indexes.iterator;
      Future<void> worker() async {
        while (left.moveNext()) {
          final i = left.current;
          await batch.lookFile(index: i, path: images[i].path);
        }
      }

      return Future.wait([for (var i = 0; i < 4; i++) worker()]);
    }

    await look(order.take(64));
    lap('64 looked at');
    final some = total();
    lap('the number after them');
    await look(order.skip(64));
    lap('the other 936');
    final all = total();
    lap('the number after all');

    expect(order.toSet(), hasLength(1000));
    expect(width(some), lessThan(width(blind)));
    expect(all.expected, inInclusiveRange(some.low * 0.8, some.high * 1.2));
    await expectLater(
      batch.lookFile(index: 0, path: 'none'),
      throwsA(anything),
    );
    expect(total(), all);
    batch.dispose();
  });
}
