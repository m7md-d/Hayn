import 'dart:ffi';
import 'dart:io';

import 'package:flutter_avif_platform_interface/flutter_avif_platform_interface.dart';

/// Resolve the encoder, decoder and callback registration from the same
/// library. DarkLib also exports store_dart_post_cobject on iOS.
final animationAvifCodec = FlutterAvifImpl(
  DynamicLibrary.open(
    Platform.isIOS
        ? '@rpath/flutter_avif_ios.framework/flutter_avif_ios'
        : 'libflutter_avif.so',
  ),
);
