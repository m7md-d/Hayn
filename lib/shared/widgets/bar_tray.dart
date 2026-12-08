import 'package:flutter/material.dart';

import '../../app/theme/design_tokens.dart';

// ─────────────────────────────────────────────────────────────────────────────
// HaynBarTray — a row of extra tools shown directly above a bottom bar, over
// whatever is there, without moving the bar or the layout behind it. Fades
// and slides in when [open], and out when closed.
// ─────────────────────────────────────────────────────────────────────────────

class HaynBarTray extends StatefulWidget {
  const HaynBarTray({
    required this.open,
    required this.tray,
    required this.child,
    super.key,
  });

  final bool open;

  /// Kept on screen while it leaves, even after the host stops building it.
  final Widget tray;

  /// The bar the tray sits on.
  final Widget child;

  @override
  State<HaynBarTray> createState() => _HaynBarTrayState();
}

class _HaynBarTrayState extends State<HaynBarTray>
    with SingleTickerProviderStateMixin {
  final _link = LayerLink();
  final _portal = OverlayPortalController();
  late final _motion = AnimationController(
    vsync: this,
    duration: AppDuration.fast,
  )..addStatusListener(_onStatus);
  late final _curve = CurvedAnimation(
    parent: _motion,
    curve: AppCurves.standard,
  );
  Widget? _shown;

  @override
  void initState() {
    super.initState();
    if (widget.open) {
      _shown = widget.tray;
      _motion.value = 1;
    }
    // The portal stays up and paints nothing while the tray is closed;
    // showing it on demand is not allowed during a build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _portal.show();
    });
  }

  @override
  void didUpdateWidget(HaynBarTray old) {
    super.didUpdateWidget(old);
    if (widget.open) {
      _shown = widget.tray;
      _motion.forward();
    } else if (old.open) {
      _motion.reverse();
    }
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && mounted) {
      setState(() => _shown = null);
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CompositedTransformTarget(
    link: _link,
    child: OverlayPortal(
      controller: _portal,
      overlayChildBuilder: (_) => Positioned(
        left: 0,
        right: 0,
        top: 0,
        child: CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          targetAnchor: Alignment.topLeft,
          followerAnchor: Alignment.bottomLeft,
          child: IgnorePointer(
            ignoring: !widget.open,
            child: FadeTransition(
              opacity: _curve,
              child: SlideTransition(
                position: Tween(
                  begin: const Offset(0, .25),
                  end: Offset.zero,
                ).animate(_curve),
                child: _shown,
              ),
            ),
          ),
        ),
      ),
      child: widget.child,
    ),
  );
}
