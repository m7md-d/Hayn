import 'package:flutter/services.dart';

Future<void> lockAppToPortrait() =>
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);

Future<void> setFullscreenVideoOrientation({required bool landscape}) =>
    SystemChrome.setPreferredOrientations([
      if (!landscape) DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
