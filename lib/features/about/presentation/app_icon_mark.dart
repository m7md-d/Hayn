import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

// ─────────────────────────────────────────────────────────────────────────────
// AppIconMark — the app's own icon on the About screen.
//
// Android: the launcher icon as this device draws it (its adaptive layers
// under the system's mask shape), from MainActivity's hayn/app_icon channel.
// iOS: the icon images tool/app_icon/generate.py makes, in iOS's icon shape,
// by the app's theme. iOS has no API for the icon as its home screen draws it
// (iOS 18's dark plate, iOS 26's glass), so those looks are not imitated.
// ─────────────────────────────────────────────────────────────────────────────

class AppIconMark extends StatefulWidget {
  const AppIconMark({this.size = 96, super.key});

  final double size;

  static const channel = MethodChannel('hayn/app_icon');
  static const lightAsset = 'assets/brand/app_icon_light.png';
  static const darkAsset = 'assets/brand/app_icon_dark.png';

  @override
  State<AppIconMark> createState() => _AppIconMarkState();
}

class _AppIconMarkState extends State<AppIconMark> {
  Future<Uint8List?>? _launcherIcon;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (defaultTargetPlatform == TargetPlatform.android &&
        _launcherIcon == null) {
      final px = (widget.size * MediaQuery.devicePixelRatioOf(context)).round();
      _launcherIcon = _loadLauncherIcon(px);
    }
  }

  static Future<Uint8List?> _loadLauncherIcon(int px) async {
    try {
      return await AppIconMark.channel.invokeMethod<Uint8List>('appIcon', {
        'size': px,
      });
    } on Exception catch (e) {
      // PlatformException or MissingPluginException: show the generated
      // icon instead, and say so in the log.
      developer.log(
        'launcher icon unavailable, showing the generated icon: $e',
        name: 'hayn.about',
        level: 900,
      );
      return null;
    }
  }

  Widget _generated(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Image.asset(
      dark ? AppIconMark.darkAsset : AppIconMark.lightAsset,
      width: widget.size,
      height: widget.size,
      // 1024 px source scaled down to the mark.
      filterQuality: FilterQuality.high,
    );
  }

  @override
  Widget build(BuildContext context) {
    final launcherIcon = _launcherIcon;
    if (launcherIcon == null) return _generated(context);
    return FutureBuilder<Uint8List?>(
      future: launcherIcon,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return SizedBox.square(dimension: widget.size);
        }
        final bytes = snapshot.data;
        if (bytes == null) return _generated(context);
        return Image.memory(bytes, width: widget.size, height: widget.size);
      },
    );
  }
}
