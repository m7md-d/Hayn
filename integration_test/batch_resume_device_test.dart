import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/data/index/media_size_channel.dart';
import 'package:integration_test/integration_test.dart';

import '../test/batch_cancel_test.dart' as cancel;
import '../test/batch_resume_test.dart' as batch;

// docs/36 on the phone: the platform answers how much space is free (what a
// batch pauses on), and the batch's pause, resume, restore, not-found and iOS
// deletion run on the phone's engine. The batch part uses its own fake
// library and an in-memory journal: it touches no photos and no app data.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the platform says how much space is free', (_) async {
    final free = await MediaSizeChannel.freeBytes();
    debugPrint('FREE_BYTES $free');
    expect(free, isNotNull);
    expect(free, greaterThan(50 * 1024 * 1024));
    expect(free, lessThan(4 * 1024 * 1024 * 1024 * 1024));
  });

  group('batch', batch.main);
  group('cancel', cancel.main); // REV-21
}
