import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/app_theme_extension.dart';
import '../../../../app/theme/design_tokens.dart';
import '../providers/library_provider.dart';
import 'id_thumbnail.dart';
import 'media_label.dart';

// ─────────────────────────────────────────────────────────────────────────────
// AssetFilmstrip — horizontal strip of tiny thumbnails for the whole sibling
// spine. Keeps the active asset centred; the tile under the fixed centre frame
// is the selection. Driven by the lightweight spine (ids), so tiles paint
// lazily via IdThumbnail and the strip can span the entire library.
//
// Scrubbing: the main image follows LIVE as you drag/fling (throttled), and on
// release the strip snaps to the centred tile with an instant jump so a fresh
// fling is never fought by a settle animation.
// ─────────────────────────────────────────────────────────────────────────────

class AssetFilmstrip extends StatefulWidget {
  const AssetFilmstrip({
    required this.entries,
    required this.currentIndex,
    required this.onSelect,
    required this.onScrub,
    this.leavingId,
    this.closing = 0,
    super.key,
  });

  final List<LibraryEntry> entries;
  final int currentIndex;

  /// Tap on a tile → jump (animated) to it.
  final ValueChanged<int> onSelect;

  /// The tile under the centre line changed while dragging/flinging the strip
  /// → the main image should follow it immediately (no animation).
  final ValueChanged<int> onScrub;

  /// The photo being deleted: its tile shrinks away as the photo does.
  final String? leavingId;

  /// Then the gap closes with the photos sliding: 1 when the next photo takes
  /// the place, -1 the previous one, 0 before that. The strip itself stays
  /// put, so nothing jumps when [entries] lose the photo (UI-72).
  final int closing;

  /// The viewer's delete, the photo and its tile alike.
  static const leaveDuration = Duration(milliseconds: 220);
  static const leaveCurve = Curves.easeInCubic;
  static const closeDuration = Duration(milliseconds: 320);
  static const closeCurve = Curves.easeInOutCubic;

  static const tileSize = 40.0;
  static const tileGap = 4.0;

  @override
  State<AssetFilmstrip> createState() => _AssetFilmstripState();
}

class _AssetFilmstripState extends State<AssetFilmstrip> {
  // Starts on the current tile: a strip opened at 0 and then moved builds
  // every tile on the way (AUD-32).
  late final _ctrl = ScrollController(
    initialScrollOffset: widget.currentIndex * _stride,
    keepScrollOffset: false,
  );

  // The padding centres tile 0 at offset 0, so offset = index * stride lands
  // tile `index` exactly on the screen centre. No viewport math needed.
  static const _stride = AssetFilmstrip.tileSize + AssetFilmstrip.tileGap;

  // True only while the user is driving the strip (drag + the fling after it),
  // so we don't re-centre underneath their finger or echo our own jumps back.
  bool _userDriving = false;

  // Throttle live scrub commits so a fast fling doesn't jump the heavy main
  // PageView every single frame.
  int _lastScrubIndex = -1;
  DateTime _lastScrubAt = DateTime.fromMillisecondsSinceEpoch(0);

  // The tile under the centre frame at the last tick: one tick per tile that
  // crosses it while the user drives the strip, as the Photos scrubber does.
  // Not throttled like the scrub, so a fast fling still ticks every tile.
  int _lastTickIndex = -1;

  // Where [AssetFilmstrip.leavingId] is, -1 without one.
  int _leavingIndex = -1;

  @override
  void didUpdateWidget(AssetFilmstrip old) {
    super.didUpdateWidget(old);
    final leaving = widget.leavingId;
    if (leaving != old.leavingId) {
      _leavingIndex = leaving == null
          ? -1
          : widget.entries.indexWhere((e) => e.id == leaving);
    }
    // The tiles move into the gap, not the strip.
    if (leaving != null || _userDriving) return;
    final moved = old.currentIndex != widget.currentIndex;
    final listed = moved && !identical(old.entries, widget.entries);
    if (old.leavingId != null || listed) {
      // The list changed, not the photo: one before it went or came, or a
      // copy took its place. The strip follows in this very layout, unseen.
      if (_ctrl.hasClients) {
        _ctrl.position
          ..correctPixels(widget.currentIndex * _stride)
          // A list of the same length is not laid out again by itself.
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          ..notifyListeners();
      }
    } else if (moved) {
      // Re-centre only when the index changed from elsewhere (a main-image
      // swipe) — never while the user is scrubbing the strip itself.
      WidgetsBinding.instance.addPostFrameCallback((_) => _centerOnCurrent());
    }
  }

  /// How many tiles tile [i] moves, towards the end, to close the gap.
  int _shift(int i) => switch (widget.closing) {
    > 0 when i > _leavingIndex => -1,
    < 0 when i < _leavingIndex => 1,
    _ => 0,
  };

  void _centerOnCurrent() {
    if (!_ctrl.hasClients) return;
    final target = (widget.currentIndex * _stride).clamp(
      0.0,
      _ctrl.position.maxScrollExtent,
    );
    _ctrl.animateTo(
      target,
      duration: AppDuration.normal,
      curve: AppCurves.standard,
    );
  }

  int _centeredIndex() =>
      (_ctrl.offset / _stride).round().clamp(0, widget.entries.length - 1);

  bool _onNotification(ScrollNotification n) {
    if (n is ScrollStartNotification) {
      // dragDetails != null ⇒ a real finger drag (not our programmatic centre).
      if (n.dragDetails != null) {
        _userDriving = true;
        _lastTickIndex = _centeredIndex();
      }
    } else if (n is ScrollUpdateNotification && _userDriving) {
      // Live follow, throttled: update the main image as the centre tile
      // changes, but no more than ~every 60 ms so the PageView keeps up.
      final c = _centeredIndex();
      if (c != _lastTickIndex) {
        _lastTickIndex = c;
        HapticFeedback.selectionClick();
      }
      final now = DateTime.now();
      if (c != _lastScrubIndex &&
          now.difference(_lastScrubAt).inMilliseconds >= 60) {
        _lastScrubIndex = c;
        _lastScrubAt = now;
        if (c != widget.currentIndex) widget.onScrub(c);
      }
    } else if (n is ScrollEndNotification && _userDriving) {
      _userDriving = false;
      final c = _centeredIndex();
      _lastScrubIndex = c;
      if (c != widget.currentIndex) widget.onScrub(c);
      // Instant snap to the exact tile centre — no animation to fight a fresh
      // fling the user may start immediately after.
      if (_ctrl.hasClients) {
        _ctrl.jumpTo((c * _stride).clamp(0.0, _ctrl.position.maxScrollExtent));
      }
    }
    return false;
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final leaving = widget.leavingId != null;
    // One tile wider than the screen on each side: a list paints no tile that
    // starts outside it, and closing a gap brings one in from there.
    final side =
        MediaQuery.sizeOf(context).width / 2 -
        AssetFilmstrip.tileSize / 2 +
        _stride;
    return SizedBox(
      width: double.infinity,
      height: AssetFilmstrip.tileSize + 16,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Positioned(
            left: -_stride,
            right: -_stride,
            top: 0,
            bottom: 0,
            child: NotificationListener<ScrollNotification>(
              onNotification: _onNotification,
              child: ListView.builder(
                controller: _ctrl,
                scrollDirection: Axis.horizontal,
                physics: const BouncingScrollPhysics(),
                padding: EdgeInsetsDirectional.fromSTEB(
                  side,
                  8,
                  side - AssetFilmstrip.tileGap, // the last tile has its gap
                  8,
                ),
                itemCount: widget.entries.length,
                // A known extent finds any offset without laying out the tiles
                // before it (AUD-32).
                itemExtent: _stride,
                // Without a delete the durations are zero: once the photo is out
                // of [entries], the tiles are in place in that same frame.
                itemBuilder: (ctx, i) => AnimatedSlide(
                  offset: Offset((rtl ? -_shift(i) : _shift(i)).toDouble(), 0),
                  duration: leaving
                      ? AssetFilmstrip.closeDuration
                      : Duration.zero,
                  curve: AssetFilmstrip.closeCurve,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(
                      end: AssetFilmstrip.tileGap,
                    ),
                    child: AnimatedScale(
                      scale: leaving && i == _leavingIndex ? 0 : 1,
                      duration: leaving
                          ? AssetFilmstrip.leaveDuration
                          : Duration.zero,
                      curve: AssetFilmstrip.leaveCurve,
                      child: _FilmTile(
                        entry: widget.entries[i],
                        selected: i == widget.currentIndex,
                        onTap: () {
                          HapticFeedback.selectionClick();
                          widget.onSelect(i);
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Fixed centre frame: the tile sitting under it is the selection,
          // so it's obvious which one you'll land on as you scrub.
          IgnorePointer(
            child: Container(
              width: AssetFilmstrip.tileSize + 8,
              height: AssetFilmstrip.tileSize + 8,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.xs + 4),
                border: Border.all(color: hc.accent, width: 2.5),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FilmTile extends StatelessWidget {
  const _FilmTile({
    required this.entry,
    required this.selected,
    required this.onTap,
  });
  final LibraryEntry entry;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // Uniform tiles — the fixed centre frame indicates the selection, so tiles
    // don't need per-item borders/opacity (which also keeps scrubbing cheap).
    return Semantics(
      label: mediaLabel(
        AppLocalizations.of(context),
        video: entry.isVideo,
        created: entry.created,
      ),
      selected: selected,
      button: true,
      child: GestureDetector(
        onTap: onTap,
        child: SizedBox(
          width: AssetFilmstrip.tileSize,
          height: AssetFilmstrip.tileSize,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.xs),
            child: Stack(
              fit: StackFit.expand,
              children: [
                IdThumbnail(id: entry.id, placeholderColor: Colors.white12),
                if (entry.isVideo)
                  const Center(
                    child: Icon(
                      Icons.play_arrow_rounded,
                      color: Colors.white,
                      size: 16,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
