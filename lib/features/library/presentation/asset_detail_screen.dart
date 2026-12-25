import 'dart:async';
import 'dart:math' show max;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../video_ops/presentation/confirm_remove_audio.dart';
import '../../video_ops/data/video_selection.dart';
import '../../settings/providers/advanced_preferences.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../image_ops/data/image_upscale_task.dart';
import '../../image_ops/data/gallery_saver.dart';
import '../../image_ops/data/metadata.dart';
import '../../image_ops/data/native_image_encoder.dart';
import '../../image_ops/data/original_rendition.dart';
import '../../image_ops/data/output_name.dart';
import '../../image_ops/data/platform_pixels.dart';
import '../../image_ops/data/region_image.dart';
import '../../image_ops/data/strip_metadata_task.dart';
import '../../image_ops/presentation/widgets/region_tiles.dart';
import '../data/gallery_delete.dart';
import '../data/native_share.dart';
import 'providers/asset_entity_cache.dart';
import 'providers/library_provider.dart';
import 'providers/thumbnail_cache.dart';
import 'full_res_image.dart';
import 'widgets/animated_asset_image.dart';
import 'widgets/asset_filmstrip.dart';
import 'widgets/asset_metadata_sheet.dart';
import 'widgets/bar_slots.dart';
import 'widgets/media_thumbnail.dart' show assetHeroShuttle;
import 'widgets/asset_video_player.dart';
import '../../image_ops/data/current_asset_bytes.dart';

// ─────────────────────────────────────────────────────────────────────────────
// AssetDetailScreen — full-screen photo/video viewer with horizontal swipe
// between siblings. UI auto-hides on single tap. Pinch + double-tap to zoom.
//
// Hero tag uses the asset id, matching MediaThumbnail in the Library grid.
// Sibling list is read from libraryProvider so swiping never goes stale.
// ─────────────────────────────────────────────────────────────────────────────

class AssetDetailScreen extends ConsumerStatefulWidget {
  const AssetDetailScreen({
    required this.assetId,
    this.bareVideo = false,
    super.key,
  });
  final String assetId;

  /// Just this video, without the tools or the library strip: the batch
  /// screen's player (VID-33).
  final bool bareVideo;

  @override
  ConsumerState<AssetDetailScreen> createState() => _AssetDetailScreenState();
}

class _AssetDetailScreenState extends ConsumerState<AssetDetailScreen> {
  PageController? _ctrl;
  int _currentIndex = 0;
  bool _uiVisible = true;
  // The spine (ids + light metadata) shared with the grid. Pages materialise
  // their AssetEntity lazily, so this can span the whole 10k library.
  List<LibraryEntry> _entries = const [];

  /// True when opened on an asset that isn't in the library spine (e.g. a
  /// task's freshly-saved output). We then keep a one-item spine and don't
  /// adopt the live library entries in build.
  bool _standalone = false;

  /// The id of the asset currently displayed, used to follow it when the
  /// library spine mutates (e.g. a finished task inserts a new item at index 0).
  late String _currentAssetId;

  /// Fade factor for the bottom action bar — driven by the active page's
  /// inline info sheet (0 = sheet closed, 1 = sheet fully open). The bar
  /// fades out while the sheet rises so they never visually overlap.

  /// How far the info sheet is up. Only the bars' fade follows it; the screen
  /// is built again when the sheet leaves or reaches the bottom (AUD-75).
  final _infoProgress = ValueNotifier<double>(0);

  /// Mirrors the active page's zoom state. While true the PageView is locked
  /// (NeverScrollableScrollPhysics) so 2-finger pinches can't be hijacked as
  /// horizontal swipes to neighbouring assets.
  bool _zoomLocked = false;

  /// Video sound, shared by every video page and toggled from the app bar;
  /// it stays as set while the viewer is open.
  bool _muted = false;

  /// Bumped by the app bar's info button; the active page opens (or closes)
  /// its pull-up details sheet, the same one a swipe up reveals.
  final ValueNotifier<int> _infoToggle = ValueNotifier(0);

  /// The photo being deleted, while it shrinks and fades out before its
  /// neighbour slides into its place (as Photos does). Swipes are off then.
  String? _leavingId;
  bool _deletePending = false;

  /// The neighbour sliding into its place: see [AssetFilmstrip.closing].
  int _closing = 0;

  /// The sharp rendition on screen, for the copy that takes a replaced
  /// original's place: the same picture, so the change does not show.
  ({String id, Uint8List bytes})? _sharp;

  StreamSubscription<String>? _evictions;

  @override
  void initState() {
    super.initState();
    _entries = ref.read(libraryProvider).entries;
    final found = widget.bareVideo
        ? -1
        : _entries.indexWhere((e) => e.id == widget.assetId);
    if (widget.bareVideo) {
      _entries = [LibraryEntry(id: widget.assetId, type: AssetType.video)];
      _currentIndex = 0;
      _standalone = true;
    } else if (found < 0) {
      // The id isn't in the current spine — e.g. opened straight from a task's
      // "View" before the index has synced the freshly-saved asset. Stand up a
      // one-item spine for exactly this asset so the viewer shows the right
      // photo instead of silently landing on library item #0. The page
      // materialises the real AssetEntity by id, so the type here is just a
      // placeholder.
      _entries = [LibraryEntry(id: widget.assetId, type: AssetType.image)];
      _currentIndex = 0;
      _standalone = true;
    } else {
      _currentIndex = found;
    }
    _currentAssetId = _entries[_currentIndex].id;
    _ctrl = PageController(initialPage: _currentIndex);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(detailFocusIndexProvider.notifier).state = _currentIndex;
    });
    _preloadNeighbors(_currentIndex);
    // Its size decides the tools offered (AUD-64).
    _evictions = ThumbnailCache.evicted.listen((id) {
      if (_shown?.id == id) unawaited(_loadFacts(id));
    });
  }

  /// Warms the immediate neighbours' SMALL (360-px) thumbnail through the
  /// shared bounded cache so the next swipe shows something instantly. The
  /// crisp 1080-px version is loaded by the page itself only once it's the
  /// active one (see [_AssetPageState._scheduleHiRes]) — decoding full-res for
  /// neighbours is what made scrubbing large photos lurch.
  void _preloadNeighbors(int index) {
    for (final offset in const [-1, 1]) {
      final i = index + offset;
      if (i < 0 || i >= _entries.length) continue;
      final id = _entries[i].id;
      if (ThumbnailCache.get(id) != null) continue;
      AssetEntityCache.load(id).then((asset) {
        if (asset != null) ThumbnailCache.load(asset);
      });
    }
  }

  @override
  void dispose() {
    _evictions?.cancel();
    _ctrl?.dispose();
    _infoToggle.dispose();
    _videoControls.dispose();
    _infoProgress.dispose();
    super.dispose();
  }

  void _toggleUi() {
    setState(() {
      _uiVisible = !_uiVisible;
      _moreOpen = false;
    });
  }

  void _onPageChanged(int i) {
    // A tick for each photo a swipe lands on. Only for the user's own drag
    // and its fling: a filmstrip scrub, which ticks itself, and the jumps
    // that follow a changed library stay silent.
    final position = _ctrl?.hasClients == true ? _ctrl!.position : null;
    if (position != null &&
        position.userScrollDirection != ScrollDirection.idle) {
      HapticFeedback.selectionClick();
    }
    setState(() {
      _currentIndex = i;
      if (i >= 0 && i < _entries.length) {
        _currentAssetId = _entries[i].id;
      }
      // A fresh asset starts with no info-sheet pull-in, and "more" closed:
      // its tools were for the previous one.
      _infoProgress.value = 0;
      _moreOpen = false;
    });
    // Report the focused index so closing the viewer returns the grid here.
    ref.read(detailFocusIndexProvider.notifier).state = i;
    _preloadNeighbors(i);
    // Album/legacy mode loads in pages — pull more as we approach the end so
    // swiping never dead-ends. No-op in index-backed mode (whole spine loaded).
    if (i >= _entries.length - 5) {
      ref.read(libraryProvider.notifier).loadMore();
    }
  }

  void _jumpToIndex(int i) {
    if (_ctrl == null) return;
    HapticFeedback.selectionClick();
    _ctrl!.animateToPage(
      i,
      duration: AppDuration.normal,
      curve: AppCurves.standard,
    );
  }

  /// Live follow while the filmstrip is scrubbed: snap the main image to the
  /// centred tile instantly (no animation). `onPageChanged` syncs _currentIndex.
  void _scrubToIndex(int i) {
    if (_ctrl == null || i == _currentIndex) return;
    _ctrl!.jumpToPage(i);
  }

  // ── App-bar "more" → asset actions (share / duplicate / delete) ────────────

  /// Hand the original file to the OS share sheet (native, no network).
  Future<void> _share() async {
    final l = AppLocalizations.of(context);
    final entity = await AssetEntityCache.load(_curId);
    final file = entity == null ? null : await CurrentAssetBytes.file(entity);
    if (!mounted) return;
    if (file == null) {
      HaynSnack.info(context, l.actionFailed);
      return;
    }
    if (!await NativeShare.shareFiles([file.path]) && mounted) {
      HaynSnack.info(context, l.actionFailed);
    }
  }

  /// Save a pixel-exact copy as a new gallery asset (no re-encode).
  Future<void> _duplicate() async {
    final l = AppLocalizations.of(context);
    final entity = await AssetEntityCache.load(_curId);
    if (entity == null) {
      if (mounted) HaynSnack.info(context, l.actionFailed);
      return;
    }
    final name = await _duplicateName(entity);
    AssetEntity? saved;
    if (entity.type == AssetType.video) {
      final file = await entity.originFile;
      if (file != null) {
        saved = await GallerySaver.saveVideo(
          file,
          filename: name,
          creationDate: DateTime.now(),
          latitude: entity.latitude,
          longitude: entity.longitude,
        );
      }
    } else {
      final bytes = await CurrentAssetBytes.tryRead(entity);
      if (bytes != null) {
        saved = await GallerySaver.saveImage(
          bytes,
          filename: name,
          creationDate: DateTime.now(),
          latitude: entity.latitude,
          longitude: entity.longitude,
        );
      }
    }
    if (!mounted) return;
    if (saved != null) {
      unawaited(ref.read(libraryProvider.notifier).ingestNewAssets([saved.id]));
      HaynSnack.success(context, l.duplicateDone);
    } else {
      HaynSnack.error(context, l.actionFailed);
    }
  }

  Future<String> _duplicateName(AssetEntity e) async {
    final title = await e.titleAsync;
    final dot = title.lastIndexOf('.');
    final ext = (dot >= 0 && dot < title.length - 1)
        ? title.substring(dot + 1)
        : (e.type == AssetType.video ? 'mp4' : 'jpg');
    return outputFilename(e, ext, suffix: 'copy');
  }

  /// Delete from the device gallery. iOS ENFORCES its own deletion dialog (apps
  /// can't silently delete photos), so we don't stack a second confirmation —
  /// that system prompt IS the clear confirm. On confirm the file lands in
  /// Recently Deleted. We then drop it from the library immediately (no waiting
  /// for the debounced device-change sync) and stay in the viewer on the photo
  /// that takes its place (the next one, or the previous when it was the
  /// last; build follows the shrunk spine). Only the last photo, or a
  /// standalone viewer, closes it.
  Future<void> _delete() async {
    if (_deletePending || _leavingId != null) return;
    final l = AppLocalizations.of(context);
    final id = _curId;
    setState(() => _deletePending = true);
    final List<String> deleted;
    try {
      deleted = await deleteFromGallery([id]);
    } catch (_) {
      if (mounted) {
        setState(() => _deletePending = false);
        HaynSnack.info(context, l.actionFailed);
      }
      return;
    }
    if (!mounted) return;
    if (!deleted.contains(id)) {
      setState(() => _deletePending = false);
      return;
    }
    HapticFeedback.lightImpact();
    final stays = !_standalone && _entries.length > 1;
    // The photo shrinks and fades where it is…
    setState(() {
      _deletePending = false;
      _leavingId = id;
    });
    await Future<void>.delayed(AssetFilmstrip.leaveDuration);
    if (!mounted) return;
    if (stays && _ctrl?.hasClients == true) {
      // …then its neighbour slides into the gap, in the strip too: the next
      // one, or the previous when it was the last.
      final from = _currentIndex;
      final to = from + 1 < _entries.length ? from + 1 : from - 1;
      setState(() => _closing = to - from);
      await _ctrl!.animateToPage(
        to,
        duration: AssetFilmstrip.closeDuration,
        curve: AssetFilmstrip.closeCurve,
      );
      if (!mounted) return;
    }
    // Out of the spine at once, the index after it; build keeps the neighbour
    // in place in the same frame.
    unawaited(ref.read(libraryProvider.notifier).removeAssets({id}));
    setState(() {
      _leavingId = null;
      _closing = 0;
    });
    HaynSnack.success(context, l.deleteDone);
    if (stays) return;
    if (Navigator.of(context).canPop()) Navigator.of(context).pop();
  }

  /// Where a built page went when the list changed. Without it the photo on
  /// screen is built anew at its new index, black until it is decoded (UI-72).
  int? _pageIndexOf(Key key) {
    for (var i = max(0, _currentIndex - 1); i <= _currentIndex + 1; i++) {
      if (i < _entries.length && ValueKey(_entries[i].id) == key) return i;
    }
    return null;
  }

  // iOS PhotoKit ids contain '/' (e.g. UUID/L0/001); a raw interpolation into
  // a `/route/:id` path splits into extra segments and the target screen
  // resolves the wrong (or no) asset. Encode so the id stays one segment;
  // go_router decodes pathParameters back on the other side.
  String get _curId => _entries[_currentIndex].id;
  String get _curIdPath => Uri.encodeComponent(_curId);

  void _compress() {
    HapticFeedback.lightImpact();
    context.push('/compress', extra: [_curId]);
  }

  /// The current video's timeline, drawn above the filmstrip so it stays put
  /// whatever the video's shape.
  final _videoControls = VideoControlsSlot();

  /// What the bar's tools are built from (UI-45). It stays on the asset
  /// last read until the current one's are, so the bar changes once, never
  /// with facts still unknown.
  _ToolFacts? _shown;
  String? _factsLoading;

  /// How long the current asset may take to read before the bar's taps,
  /// ignored meanwhile, count as a fault.
  static const _factsDeadline = Duration(milliseconds: 500);

  /// Whether the bar's "more" shows the tools that do not fit on it.
  bool _moreOpen = false;

  void _closeMore() {
    if (_moreOpen) setState(() => _moreOpen = false);
  }

  void _toggleMore() {
    if (_moreOpen) {
      HapticFeedback.selectionClick();
    } else {
      HapticFeedback.lightImpact();
    }
    setState(() => _moreOpen = !_moreOpen);
  }

  /// Reads the current asset's facts once, outside the build that asks.
  void _ensureFacts(String id) {
    if (_shown?.id == id || _factsLoading == id) return;
    _factsLoading = id;
    unawaited(_loadFacts(id));
    Timer(_factsDeadline, () {
      if (mounted && _factsLoading == id && _curId == id) {
        MediaDiagnostics.record(
          MediaBackend.gallery,
          MediaOperation.display,
          MediaDiagnosticCode.toolsLate,
        );
      }
    });
  }

  Future<void> _loadFacts(String id) async {
    final video = _entries[_currentIndex].isVideo;
    var facts = (id: id, video: video, width: 0, height: 0, moves: false);
    try {
      final asset = await AssetEntityCache.load(id);
      if (asset != null) {
        // The size stands even if the motion check below fails.
        facts = (
          id: id,
          video: video,
          width: asset.width,
          height: asset.height,
          moves: false,
        );
        facts = (
          id: id,
          video: video,
          width: asset.width,
          height: asset.height,
          moves: !video && await loadAnimatedAsset(asset) != null,
        );
      }
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.display,
        MediaDiagnosticCode.exception,
      );
    }
    if (_factsLoading == id) _factsLoading = null;
    if (!mounted || _curId != id) return;
    setState(() => _shown = facts);
  }

  /// The tools of the asset [_shown] is for, in the user's order (SET-01).
  /// A photo's upscale is for a still and a frame for a moving one. Until
  /// the current asset is read they are the previous one's, and a tap on
  /// them does nothing.
  List<_BarAction> _tools(AppLocalizations l) {
    final facts = _shown;
    if (facts == null) return const [];
    final (:id, :video, :width, :height, :moves) = facts;
    final path = Uri.encodeComponent(id);
    void open(String route) {
      HapticFeedback.lightImpact();
      context.push(route);
    }

    _BarAction tool(
      ViewerTool tool,
      VoidCallback onTap, {
      bool dimmed = false,
    }) => (
      viewerToolIcon(tool),
      viewerToolLabel(tool, l),
      () {
        // Still the previous asset's tools: not for this one.
        if (_shown?.id != _curId) return;
        _closeMore();
        onTap();
      },
      dimmed: dimmed,
    );

    final allowLarge =
        video && (ref.watch(largeVideoUpscaleProvider).valueOrNull ?? false);
    final largePhotos = ref.watch(
      advancedSettingsProvider.select((s) => s.largeUpscale),
    );
    final tooLarge =
        width * height >
        (largePhotos ? upscaleLargeMaxPixels : upscaleMaxPixels);
    _BarAction? action(ViewerTool t) => switch (t) {
      ViewerTool.compress => tool(t, _compress),
      ViewerTool.crop => tool(t, _crop),
      ViewerTool.strip => tool(t, _stripMetadata),
      ViewerTool.upscale => tool(
        t,
        tooLarge
            ? () => HaynSnack.info(
                context,
                largePhotos ? l.upscaleTooLarge : l.upscaleLimit,
              )
            : () => open('/upscale/$path'),
        dimmed: tooLarge,
      ),
      ViewerTool.still => tool(t, () => open('/still-frame/$path')),
      ViewerTool.trim => tool(t, _trim),
      ViewerTool.cropVideo => tool(t, _cropVideo),
      ViewerTool.compressVideo => tool(t, _compressVideo),
      ViewerTool.removeAudio => tool(t, _removeAudio),
      ViewerTool.upscaleVideo =>
        showVideoUpscale(width, height, allowLarge: allowLarge)
            ? tool(t, () => open('/upscale-video/$path'))
            : null,
      ViewerTool.animate => tool(t, () => open('/animate/video/$path')),
      ViewerTool.separateMusic => tool(t, () => open('/audio-separate/$path')),
    };
    final kind = video
        ? ViewerKind.video
        : moves
        ? ViewerKind.animated
        : ViewerKind.photo;
    return [
      for (final t in ref.watch(advancedSettingsProvider).toolsFor(kind).shown)
        ?action(t),
    ];
  }

  void _crop() {
    HapticFeedback.lightImpact();
    context.push('/crop/$_curIdPath');
  }

  void _compressVideo() {
    HapticFeedback.lightImpact();
    context.push('/compress-video/$_curIdPath');
  }

  void _trim() {
    HapticFeedback.lightImpact();
    context.push('/trim/$_curIdPath');
  }

  void _cropVideo() {
    HapticFeedback.lightImpact();
    context.push('/crop-video/$_curIdPath');
  }

  void _removeAudio() {
    HapticFeedback.lightImpact();
    unawaited(confirmRemoveAudio(context, ref, _curId));
  }

  Future<void> _stripMetadata() async {
    final l = AppLocalizations.of(context);
    final id = _entries[_currentIndex].id;
    // Peek at what's actually there — skip the whole flow if there's nothing
    // to remove (no pointless clean-copy).
    final entity = await AssetEntityCache.load(id);
    final bytes = entity == null
        ? null
        : await CurrentAssetBytes.tryRead(entity);
    if (!mounted) return;
    if (bytes != null) {
      // HEIC & co. have no lossless pure-Dart stripper — tell the user up front
      // (and point them at Compress) instead of queuing a task that just skips.
      if (!MetadataStripper.canStrip(bytes)) {
        HaynSnack.info(context, l.stripHeicUnsupported);
        return;
      }
      final summary = await MetadataReader.read(bytes);
      if (!mounted) return;
      // Unknown (null) goes on to the confirmation: the strip decides.
      if (summary != null && summary.isEmpty) {
        HaynSnack.info(context, l.stripNothingFound);
        return;
      }
    }
    final ok = await showHaynDestructiveConfirm(
      context: context,
      title: l.toolStripMetadata,
      message: l.toolStripDesc,
      confirmLabel: l.commonContinue,
      cancelLabel: l.commonCancel,
      icon: Icons.auto_fix_high_rounded,
    );
    if (!ok || !mounted) return;
    unawaited(
      ref
          .read(taskRunnerProvider.notifier)
          .enqueue(StripMetadataTask(assetIds: [id])),
    );
    HaynSnack.success(context, l.stripMetadataQueued(1));
  }

  @override
  Widget build(BuildContext context) {
    // Track spine growth (album/legacy load-more) so swiping never dead-ends —
    // but only in the normal in-library case. A standalone viewer (task output
    // not yet in the spine) keeps its one-item spine.
    if (!_standalone) {
      final live = ref.watch(libraryProvider.select((s) => s.entries));
      // Held while a deleted photo leaves: Photos reports the deletion and
      // the library drops it mid-animation, which would shift the pages under
      // the slide and land one photo too far. Taken once the slide is done.
      if (!_deletePending && _leavingId == null) _entries = live;
    }
    if (_entries.isEmpty) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(child: CircularProgressIndicator(color: Colors.white)),
      );
    }
    // Follow the active asset when the spine shifts (e.g. a newly saved item
    // inserted at index 0) so actions never target the wrong photo.
    if (!_standalone &&
        (_currentIndex >= _entries.length ||
            _entries[_currentIndex].id != _currentAssetId)) {
      var relocated = _entries.indexWhere((e) => e.id == _currentAssetId);
      if (relocated < 0) {
        // A replaced original: stay on the copy in its place.
        final copy = ref
            .read(libraryProvider.notifier)
            .standInFor(_currentAssetId);
        if (copy != null) {
          relocated = _entries.indexWhere((e) => e.id == copy);
          if (relocated >= 0) {
            if (_sharp case (:final id, :final bytes)?
                when id == _currentAssetId) {
              _sharp = (id: copy, bytes: bytes);
            }
            _currentAssetId = copy;
          }
        }
      }
      if (relocated >= 0) {
        _currentIndex = relocated;
        // Same photo, new index (a deleted one before it, a saved one
        // inserted): move the scroll offset in this very layout, so no frame
        // shows the photo that now sits at the old index.
        final ctrl = _ctrl;
        if (ctrl != null && ctrl.hasClients) {
          final position = ctrl.position;
          if (position.hasViewportDimension) {
            position
              ..correctPixels(relocated * position.viewportDimension)
              // A list of the same length is not laid out again by itself.
              // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
              ..notifyListeners();
          }
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              _ctrl != null &&
              _ctrl!.hasClients &&
              _ctrl!.page?.round() != relocated) {
            _ctrl!.jumpToPage(relocated);
          }
        });
      } else {
        if (_currentIndex >= _entries.length) {
          _currentIndex = _entries.length - 1;
        }
        _currentAssetId = _entries[_currentIndex].id;
      }
    } else if (_currentIndex >= _entries.length) {
      _currentIndex = _entries.length - 1;
    }

    final isVideo = _entries[_currentIndex].isVideo;
    if (!widget.bareVideo) _ensureFacts(_curId);
    final playbackBar = ValueListenableBuilder<VideoControls?>(
      valueListenable: _videoControls,
      builder: (context, controls, _) => controls == null
          ? const SizedBox.shrink()
          : VideoPlaybackBar(
              playback: controls.playback,
              start: controls.start,
              end: controls.end(),
              onSeek: controls.seek,
              onFullscreen: controls.fullscreen,
            ),
    );

    // Transparent scaffold so the rubber-band dismiss can fade the bg down to
    // fully transparent (the library tab shows through). A black Container
    // sits below the image and its alpha is keyed to the drag progress.
    return Scaffold(
      backgroundColor: Colors.transparent,
      extendBodyBehindAppBar: true,
      extendBody: true,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(52),
        child: AnimatedSlide(
          duration: AppDuration.normal,
          curve: AppCurves.standard,
          offset: _uiVisible ? Offset.zero : const Offset(0, -1),
          child: _fadedByInfo(
            0.6,
            _DetailAppBar(
              title: _titleFor(_entries[_currentIndex]),
              muted: isVideo ? _muted : null,
              onToggleMute: () {
                HapticFeedback.selectionClick();
                setState(() => _muted = !_muted);
              },
              onInfo: () {
                HapticFeedback.selectionClick();
                _infoToggle.value++;
              },
              onShare: _share,
              onDuplicate: _duplicate,
              onDelete: _delete,
            ),
          ),
        ),
      ),
      body: Stack(
        children: [
          // Background tap surface — toggles UI
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleUi,
            ),
          ),

          PageView.builder(
            controller: _ctrl,
            onPageChanged: _onPageChanged,
            // While the current page is zoom-locked (2+ fingers or scale > 1)
            // the PageView is frozen so a horizontal pinch motion never gets
            // hijacked as a swipe to the next asset. Same while its details
            // sheet is up, so the sheet never stays over another photo.
            physics:
                _zoomLocked ||
                    _infoProgress.value > 0 ||
                    _deletePending ||
                    _leavingId != null
                ? const NeverScrollableScrollPhysics()
                : const BouncingScrollPhysics(),
            itemCount: _entries.length,
            findChildIndexCallback: _pageIndexOf,
            itemBuilder: (ctx, i) {
              final entry = _entries[i];
              final leaving = entry.id == _leavingId;
              final page = _AssetPage(
                key: ValueKey(entry.id),
                entry: entry,
                sharp: _sharp?.id == entry.id ? _sharp!.bytes : null,
                onSharp: (bytes) => _sharp = (id: entry.id, bytes: bytes),
                isActive: i == _currentIndex,
                muted: _muted,
                onMutedChanged: (muted) => setState(() => _muted = muted),
                infoToggle: _infoToggle,
                onTap: _toggleUi,
                uiVisible: _uiVisible,
                videoControls: i == _currentIndex ? _videoControls : null,
                onInfoProgressChanged: i == _currentIndex
                    ? (p) {
                        final wasUp = _infoProgress.value > 0;
                        _infoProgress.value = p;
                        if (wasUp == p > 0) return;
                        setState(() {
                          if (p > 0) _moreOpen = false;
                        });
                      }
                    : null,
                onZoomLockedChanged: i == _currentIndex
                    ? (locked) {
                        if (_zoomLocked == locked) return;
                        setState(() => _zoomLocked = locked);
                      }
                    : null,
              );
              // A deleted photo shrinks and fades to black (not to the grid
              // behind the see-through viewer) before the gap closes.
              return ColoredBox(
                key: ValueKey(entry.id),
                color: leaving ? Colors.black : Colors.transparent,
                child: AnimatedScale(
                  scale: leaving ? 0.82 : 1,
                  duration: AssetFilmstrip.leaveDuration,
                  curve: AssetFilmstrip.leaveCurve,
                  child: AnimatedOpacity(
                    opacity: leaving ? 0 : 1,
                    duration: AssetFilmstrip.leaveDuration,
                    curve: Curves.easeIn,
                    child: page,
                  ),
                ),
              );
            },
          ),

          // Bottom: filmstrip + action bar. Fades out while the inline info
          // sheet rises so they don't share the bottom region.
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: IgnorePointer(
              // The filmstrip changes photos too; locked with the pager.
              ignoring:
                  !_uiVisible ||
                  _infoProgress.value > 0 ||
                  _deletePending ||
                  _leavingId != null,
              child: AnimatedSlide(
                duration: AppDuration.normal,
                curve: AppCurves.standard,
                offset: _uiVisible ? Offset.zero : const Offset(0, 1),
                child: _fadedByInfo(
                  1,
                  // No SafeArea: the action bar's backdrop runs to the
                  // screen's bottom edge and pads its buttons above the
                  // home indicator itself.
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (widget.bareVideo)
                        SafeArea(top: false, child: playbackBar)
                      else ...[
                        playbackBar,
                        if (_entries.length > 1)
                          AssetFilmstrip(
                            entries: _entries,
                            currentIndex: _currentIndex,
                            onSelect: _jumpToIndex,
                            onScrub: _scrubToIndex,
                            leavingId: _leavingId,
                            closing: _closing,
                          ),
                        // The bottom bar's "more" is for additional TOOLS
                        // (its own topic) — distinct from the app-bar dots
                        // which are asset actions (share/duplicate/delete).
                        _DetailActionBar(
                          tools: _tools(AppLocalizations.of(context)),
                          slots: ref.watch(
                            advancedSettingsProvider.select((s) => s.barSlots),
                          ),
                          moreOpen: _moreOpen,
                          onMore: _toggleMore,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// [bar] gone with the rest of the controls, and [by] as much of it as the
  /// info sheet is up.
  Widget _fadedByInfo(double by, Widget bar) => ValueListenableBuilder<double>(
    valueListenable: _infoProgress,
    child: bar,
    builder: (_, up, child) => Opacity(
      opacity: _uiVisible ? (1.0 - up * by).clamp(0.0, 1.0) : 0.0,
      child: child,
    ),
  );

  String _titleFor(LibraryEntry entry) {
    final created = entry.created;
    if (created == null) return '';
    final locale = Localizations.localeOf(context).languageCode;
    return DateFormat.yMMMd(locale).format(created);
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _AssetPage — one page in the PageView. Loads a 1080-px thumbnail (fast +
// memory-friendly) and shows it inside InteractiveViewer for pinch/pan.
// Wrapped in Hero so the open/close animation snaps back to the grid tile.
// ─────────────────────────────────────────────────────────────────────────────

class _AssetPage extends StatefulWidget {
  const _AssetPage({
    required this.entry,
    required this.isActive,
    required this.muted,
    required this.onMutedChanged,
    required this.infoToggle,
    required this.onTap,
    this.sharp,
    this.onSharp,
    this.uiVisible = true,
    this.videoControls,
    this.onInfoProgressChanged,
    this.onZoomLockedChanged,
    super.key,
  });

  /// Whether the viewer shows its controls; a video's play button follows.
  final bool uiVisible;

  /// Set for the current page: its video's timeline goes to the viewer.
  final VideoControlsSlot? videoControls;

  final LibraryEntry entry;

  /// A sharp rendition to start from, and where this page's own goes.
  final Uint8List? sharp;
  final ValueChanged<Uint8List>? onSharp;
  final bool isActive;
  final bool muted;
  final ValueChanged<bool> onMutedChanged;
  final ValueListenable<int> infoToggle;
  final VoidCallback onTap;

  /// Reports the inline-info-sheet open progress (0..1) so the parent can
  /// fade out the bottom action bar that would otherwise sit over the sheet.
  final ValueChanged<double>? onInfoProgressChanged;

  /// Reports when the page enters / leaves zoom mode (2+ fingers or
  /// scale > 1). Parents wire this to the PageView's physics so horizontal
  /// pinch motions can't be hijacked as page swipes.
  final ValueChanged<bool>? onZoomLockedChanged;

  @override
  State<_AssetPage> createState() => _AssetPageState();
}

/// [horizontal] is a swipe between photos: the PageView owns it and the
/// page ignores the rest of that touch.
enum _DragMode { idle, dismissDown, infoUp, horizontal }

class _AssetPageState extends State<_AssetPage> with TickerProviderStateMixin {
  Uint8List? _lowResBytes;
  Uint8List? _hiResBytes;
  ImageProvider? _animation;
  bool _checkedAnimation = false;
  RegionImage? _region; // the original read by tiles, opened on zoom
  Uint8List? _fullResBytes; // where it cannot be (see _loadFullRes)
  bool _loadingFull = false;
  // Where the library gives no thumbnail (UI-10: iOS Photos makes none for a
  // 10-bit AVIF), the original's own 1080-px rendition, from its tiles.
  ui.Image? _baseImage;
  bool _unshowable = false; // nothing could render it: say so, never spin
  int _edits = 0; // in place, while open: a read from before one is void
  StreamSubscription<String>? _evictions;

  /// Width / height of the photo as displayed. The page sizes one frame from
  /// it and every rendition (360 px, 1080 px, original) fills that frame, so
  /// the sharper one replaces the placeholder in place instead of growing
  /// out of it. Null until known; the renditions then take their own size.
  double? _aspect;

  // Materialised lazily from the entry id; needed for the video player and the
  // inline metadata sheet. Null until it resolves.
  AssetEntity? _entity;
  final TransformationController _txCtrl = TransformationController();
  late final AnimationController _zoomAnim;
  late final AnimationController _dismissAnim;
  late final AnimationController _infoAnim;

  // Drag state — direction-locked once the finger has travelled
  // [_dirLockSlop], by the dominant axis: a swipe between photos drifts a
  // little vertically and must never raise the info sheet (which locks the
  // pager) or start a dismiss; dismiss-down and info-up never fight either.
  double _dismissDy = 0;
  double _infoY = 0; // pulled-up height of the info sheet
  bool _infoLoaded = false; // mount metadata sheet lazily on first pull/open
  _DragMode _dragMode = _DragMode.idle;

  // Zoom lock — true while ≥2 fingers are or have been engaging the image
  // since the last full zoom-out. Cleared only when scale returns to 1.0
  // AND the user is back to ≤1 finger.
  final Set<int> _activePointers = {};
  bool _zoomLocked = false;

  static const double _minScale = 1.0;
  static const double _maxScale = 8.0;
  static const double _dismissThreshold = 120;
  static const double _dismissVelocityThreshold = 800;
  static const double _infoThreshold = 90;
  static const double _infoVelocityThreshold = 600;
  static const double _infoMaxHeight = 420;
  static const double _dirLockSlop = 8.0;

  @override
  void initState() {
    super.initState();
    _zoomAnim = AnimationController(vsync: this, duration: AppDuration.normal)
      ..addListener(_applyZoomAnim);
    _dismissAnim = AnimationController(
      vsync: this,
      duration: AppDuration.normal,
    );
    _infoAnim = AnimationController(vsync: this, duration: AppDuration.normal);
    _txCtrl.addListener(_syncZoomLock);
    widget.infoToggle.addListener(_onInfoToggle);
    _evictions = ThumbnailCache.evicted.listen(_onEvicted);

    // Show the cached small thumb instantly (Hero landing), then materialise
    // the entity lazily and swap in the crisp 1080-px version.
    _lowResBytes = widget.sharp ?? ThumbnailCache.get(widget.entry.id);
    _aspect = _aspectOf(AssetEntityCache.get(widget.entry.id));
    if (_aspect == null && _lowResBytes != null) _aspectFrom(_lowResBytes!);
    _load();
  }

  static double? _aspectOf(AssetEntity? entity) {
    if (entity == null) return null;
    final size = entity.orientatedSize;
    return size.width > 0 && size.height > 0 ? size.width / size.height : null;
  }

  /// Reads the aspect from a decoded rendition when the entity has no size.
  void _aspectFrom(Uint8List bytes) {
    final stream = MemoryImage(bytes).resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener((info, _) {
      stream.removeListener(listener);
      final w = info.image.width, h = info.image.height;
      if (mounted && _aspect == null && w > 0 && h > 0) {
        setState(() => _aspect = w / h);
      }
    }, onError: (_, __) => stream.removeListener(listener));
    stream.addListener(listener);
  }

  Widget _playAnimation(ImageProvider animation, Uint8List? poster) => Image(
    image: animation,
    fit: BoxFit.contain,
    frameBuilder: (_, child, frame, sync) => frame != null || sync
        ? child
        : poster == null
        ? const Center(child: _LoadingBlock())
        : Image.memory(poster, fit: BoxFit.contain),
    errorBuilder: (_, __, ___) => poster == null
        ? const Center(child: _UnshowableBlock())
        : Image.memory(poster, fit: BoxFit.contain),
  );

  /// A video's cached thumb in the frame its player will fill.
  Widget _videoPoster(Uint8List bytes) {
    final image = Image.memory(
      bytes,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      filterQuality: FilterQuality.low,
    );
    return _aspect == null
        ? SizedBox.expand(child: image)
        : AspectRatio(aspectRatio: _aspect!, child: image);
  }

  /// The photo's display frame: as large as fits, at the photo's aspect.
  Widget _framed(Widget renditions) => _aspect == null
      ? renditions
      : AspectRatio(aspectRatio: _aspect!, child: renditions);

  Future<void> _load() async {
    final edits = _edits;
    AssetEntity? entity;
    try {
      entity = await AssetEntityCache.load(
        widget.entry.id,
        cancelled: () => !mounted,
      );
    } catch (_) {
      entity = null;
    }
    if (!mounted || _edits != edits) return;
    if (entity == null) {
      // The library no longer gives it: say so, never spin (UI-64).
      if (!widget.entry.isVideo) setState(() => _unshowable = true);
      return;
    }
    setState(() {
      _entity = entity;
      _aspect ??= _aspectOf(entity);
    });
    _scheduleHiRes();
  }

  Future<void> _loadAnimation(AssetEntity entity) async {
    if (_checkedAnimation || widget.entry.isVideo) return;
    _checkedAnimation = true;
    final edits = _edits;
    try {
      final animation = await loadAnimatedAsset(entity);
      if (mounted && _edits == edits && animation != null) {
        setState(() => _animation = animation);
      }
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.display,
        MediaDiagnosticCode.exception,
      );
    }
  }

  /// Decode the crisp 1080-px image only for the ACTIVE page, and only after a
  /// short settle — so flinging the filmstrip past dozens of large photos
  /// doesn't decode full-res for every transient page. The cached low-res
  /// (360-px) carries the view in the meantime.
  void _scheduleHiRes() {
    if (_entity == null || !widget.isActive) return;
    unawaited(_loadAnimation(_entity!));
    if (_hiResBytes != null) return;
    final edits = _edits;
    Future.delayed(const Duration(milliseconds: 130), () async {
      if (!mounted ||
          !widget.isActive ||
          _hiResBytes != null ||
          _entity == null ||
          _edits != edits) {
        return;
      }
      Uint8List? data;
      try {
        data = await _entity!.thumbnailDataWithSize(
          const ThumbnailSize.square(1080),
        );
      } catch (_) {
        data = null;
      }
      if (!mounted || _edits != edits) return;
      if (data == null || data.isEmpty) {
        if (widget.entry.isVideo) return; // the player shows a video
        MediaDiagnostics.record(
          MediaBackend.gallery,
          MediaOperation.display,
          MediaDiagnosticCode.unavailable,
        );
        setState(() => _takeEdited(null));
        await _renditionFromOriginal();
        return;
      }
      setState(() {
        _hiResBytes = data;
        _takeEdited(data);
      });
      widget.onSharp?.call(data);
      if (_aspect == null) _aspectFrom(data);
    });
  }

  /// The 1080-px rendition from the original itself, where the library gives
  /// none (UI-10): the whole image sampled from its region reader (AVIF
  /// everywhere, the rest on Android), else the original decoded within
  /// 4096 ([_loadFullRes]). With neither, a failure state.
  Future<void> _renditionFromOriginal() async {
    final edits = _edits;
    await _loadFullRes();
    if (!mounted || _edits != edits) return;
    final region = _region;
    if (region != null) {
      final sample = OriginalRendition.sampleFor(
        region.width,
        region.height,
        1080,
      );
      final whole = Rect.fromLTWH(
        0,
        0,
        region.width.toDouble(),
        region.height.toDouble(),
      );
      ui.Image? image;
      try {
        image = await region.tile(whole, sample);
      } catch (_) {
        MediaDiagnostics.record(
          MediaBackend.gallery,
          MediaOperation.display,
          MediaDiagnosticCode.exception,
        );
      }
      if (!mounted || _edits != edits) {
        image?.dispose();
        return;
      }
      if (image != null) {
        setState(() => _baseImage = image);
        return;
      }
    }
    // The original may come back as it is, in a format Flutter cannot decode
    // either (UI-64): checked here, as a failed Image paints nothing.
    final original = _fullResBytes;
    var failed = original == null;
    if (original != null) {
      await precacheImage(
        fullResImage(original),
        context,
        onError: (_, __) => failed = true,
      );
      if (!mounted || _edits != edits) return;
    }
    if (failed) {
      setState(() {
        _fullResBytes = null;
        _unshowable = true;
      });
    }
  }

  /// The photo was edited in place (AUD-64): what was read of it is void. Its
  /// old picture stays until the new one is there ([_takeEdited]).
  void _onEvicted(String id) {
    if (id != widget.entry.id || widget.entry.isVideo) return;
    _edits++;
    _region?.close();
    _baseImage?.dispose();
    setState(() {
      _lowResBytes = _hiResBytes ?? _lowResBytes;
      _hiResBytes = _fullResBytes = null;
      _region = null;
      _baseImage = null;
      _animation = null;
      _checkedAnimation = false;
      _unshowable = false;
    });
    _txCtrl.value = Matrix4.identity();
    _load();
  }

  /// With an edited photo's new picture, its new shape too.
  void _takeEdited(Uint8List? picture) {
    if (_edits == 0) return;
    _lowResBytes = picture;
    _aspect = _aspectOf(_entity);
  }

  @override
  void didUpdateWidget(_AssetPage old) {
    super.didUpdateWidget(old);
    // Became the active page (e.g. the scrub settled here) → load full-res.
    if (widget.isActive && !old.isActive) _scheduleHiRes();
  }

  @override
  void dispose() {
    _evictions?.cancel();
    widget.infoToggle.removeListener(_onInfoToggle);
    _zoomAnim.dispose();
    _dismissAnim.dispose();
    _infoAnim.dispose();
    _txCtrl.removeListener(_syncZoomLock);
    _txCtrl.dispose();
    _region?.close();
    _baseImage?.dispose();
    super.dispose();
  }

  // ── Zoom lock + manual pointer-based drag ──────────────────────────────
  //
  // Why Listener instead of GestureDetector: the surrounding PageView ships
  // its own HorizontalDragGestureRecognizer in the gesture arena. As soon as
  // GestureDetector's verticalDrag *claims* a pointer (or PageView's claims
  // first), the InteractiveViewer scale recogniser can no longer engage with
  // that pointer — making direct two-finger pinches fail until the user
  // lifts and retries. By tracking pointer events through a Listener (which
  // observes events *without* participating in the arena) we keep the scale
  // recogniser free to win the moment a second finger lands, and we drive
  // the dismiss/info gestures from raw deltas instead of an arena recognizer.

  bool get _isZoomed => _txCtrl.value.getMaxScaleOnAxis() > 1.02;

  Offset? _firstPointerStart;
  Offset? _firstPointerLast;
  int? _firstPointerId;
  Duration? _firstPointerStartTime;

  void _setZoomLocked(bool locked) {
    if (_zoomLocked == locked) return;
    setState(() => _zoomLocked = locked);
    if (locked) _loadFullRes(); // zooming in → swap to the full-res original
    widget.onZoomLockedChanged?.call(locked);
  }

  /// On zoom, the original's detail: the 1080-px hi-res blurs when
  /// magnified. It is read by tiles, those in view at the detail the zoom
  /// needs (PERF-03), never whole. Where nothing reads it so (non-AVIF on
  /// iOS, M-07; a PQ/HLG AVIF), the original is decoded within
  /// [kFullResMaxEdge] instead. One image, on demand, never for the whole
  /// library. Falls back to hi-res on failure.
  Future<void> _loadFullRes() async {
    if (_animation != null ||
        _region != null ||
        _fullResBytes != null ||
        _loadingFull ||
        _entity == null) {
      return;
    }
    _loadingFull = true;
    final edits = _edits;
    try {
      final origin = await CurrentAssetBytes.read(_entity!);
      if (origin == null || origin.isEmpty) return;
      final region = await RegionImage.open(origin);
      if (region != null) {
        if (!mounted || _edits != edits) {
          await region.close();
          return;
        }
        setState(() {
          _region = region;
          _aspect ??= region.width / region.height;
        });
        return;
      }
      // iOS would paint a damaged AVIF black without an error (IMG-55): what
      // the library gave stays, or the page says it could not show it.
      if (await NativeImageEncoder.refusesDamaged(origin)) return;
      // Same bound as the compare preview; only the Android AVIF/HEIC bridge
      // (IMG-13) uses it, other images stay at full resolution.
      final data = await PlatformPixels.forDisplay(origin, maxEdge: 4096);
      if (mounted && _edits == edits) {
        setState(() => _fullResBytes = data);
      }
    } catch (_) {
      // keep the hi-res
    } finally {
      _loadingFull = false;
    }
  }

  void _onPointerDown(PointerDownEvent e) {
    if (!mounted) return;
    _activePointers.add(e.pointer);
    if (_activePointers.length == 1) {
      _firstPointerId = e.pointer;
      _firstPointerStart = e.position;
      _firstPointerLast = e.position;
      _firstPointerStartTime = e.timeStamp;
      _dismissAnim.stop();
      _dragMode = _DragMode.idle;
    }
    if (_activePointers.length >= 2 && !_zoomLocked) {
      // Engage zoom lock immediately so the parent PageView freezes its
      // physics before any horizontal pinch motion is interpreted as a
      // page swipe. Cancel any in-flight dismiss drag in the same beat.
      if (_dragMode != _DragMode.idle) {
        _dragMode = _DragMode.idle;
        _springBackDismiss();
        _animateInfoTo(0);
      }
      _setZoomLocked(true);
    }
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (!mounted) return;
    if (_activePointers.length != 1) return;
    if (e.pointer != _firstPointerId) return;
    if (_zoomLocked || _isZoomed) return;

    final start = _firstPointerStart;
    if (start == null) return;
    _firstPointerLast = e.position;
    final delta = e.position - start;

    if (_dragMode == _DragMode.idle) {
      if (delta.distance < _dirLockSlop) return;
      if (delta.dx.abs() >= delta.dy.abs()) {
        _dragMode = _DragMode.horizontal;
        return;
      }
      _dragMode = delta.dy > 0 ? _DragMode.dismissDown : _DragMode.infoUp;
      _infoAnim.stop();
    }
    switch (_dragMode) {
      case _DragMode.dismissDown:
        setState(() => _dismissDy = delta.dy.clamp(0, 9999));
        break;
      case _DragMode.infoUp:
        setState(() {
          _infoY = (-delta.dy).clamp(0.0, _infoMaxHeight);
        });
        _notifyInfoProgress();
        break;
      case _DragMode.idle:
      case _DragMode.horizontal:
        break;
    }
  }

  void _onPointerUp(PointerEvent e) {
    if (!mounted) return;
    final wasFirst = e.pointer == _firstPointerId;
    _activePointers.remove(e.pointer);
    _syncZoomLock();
    if (wasFirst) {
      _resolveDragOnRelease(e);
      _firstPointerId = null;
      _firstPointerStart = null;
      _firstPointerLast = null;
      _firstPointerStartTime = null;
    }
  }

  /// Keep the PageView frozen whenever the image is zoomed (by pinch OR
  /// double-tap) or a pinch is in progress — otherwise a one-finger pan on a
  /// zoomed image is stolen by the PageView as a swipe to the next photo.
  /// Unlocks once back to 1× and down to ≤1 finger.
  void _syncZoomLock() {
    final shouldLock =
        _txCtrl.value.getMaxScaleOnAxis() > 1.02 || _activePointers.length >= 2;
    if (shouldLock == _zoomLocked) return;
    if (shouldLock) {
      _setZoomLocked(true);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_txCtrl.value.getMaxScaleOnAxis() <= 1.02 &&
            _activePointers.length < 2) {
          _setZoomLocked(false);
        }
      });
    }
  }

  void _resolveDragOnRelease(PointerEvent e) {
    if (_dragMode == _DragMode.idle) return;
    final last = _firstPointerLast ?? e.position;
    final start = _firstPointerStart ?? e.position;
    final delta = last - start;
    final dt =
        (e.timeStamp - (_firstPointerStartTime ?? e.timeStamp)).inMicroseconds;
    final velocityDy = dt > 0
        ? (delta.dy * 1000000) /
              dt // px/sec from total travel
        : 0.0;

    switch (_dragMode) {
      case _DragMode.dismissDown:
        if (_dismissDy > _dismissThreshold ||
            velocityDy > _dismissVelocityThreshold) {
          Navigator.of(context).maybePop();
        } else {
          _springBackDismiss();
        }
        break;
      case _DragMode.infoUp:
        if (_infoY > _infoThreshold || velocityDy < -_infoVelocityThreshold) {
          _animateInfoTo(_infoMaxHeight);
        } else {
          _animateInfoTo(0);
        }
        break;
      case _DragMode.idle:
      case _DragMode.horizontal:
        break;
    }
    _dragMode = _DragMode.idle;
  }

  void _springBackDismiss() {
    if (_dismissDy == 0) return;
    final start = _dismissDy;
    _dismissAnim.value = 0;
    final tween = Tween<double>(begin: start, end: 0).animate(
      CurvedAnimation(
        parent: _dismissAnim,
        curve: const Cubic(0.3, 1.5, 0.4, 1),
      ),
    );
    void listener() {
      if (!mounted) return;
      setState(() => _dismissDy = tween.value);
    }

    _dismissAnim.addListener(listener);
    _dismissAnim.forward().whenComplete(() {
      _dismissAnim.removeListener(listener);
      if (mounted) setState(() => _dismissDy = 0);
    });
  }

  void _animateInfoTo(double target) {
    final start = _infoY;
    if (start == target) return;
    if (target > 0 && !_infoLoaded) {
      _infoLoaded = true;
    }
    _infoAnim.value = 0;
    final tween = Tween<double>(
      begin: start,
      end: target,
    ).animate(CurvedAnimation(parent: _infoAnim, curve: AppCurves.emphasized));
    void listener() {
      if (!mounted) return;
      setState(() => _infoY = tween.value);
      _notifyInfoProgress();
    }

    _infoAnim.addListener(listener);
    _infoAnim.forward().whenComplete(() {
      _infoAnim.removeListener(listener);
    });
  }

  /// The info button: the same sheet as the swipe up, opened or closed with
  /// the same animation. Only the page on screen answers.
  void _onInfoToggle() {
    if (!widget.isActive || _entity == null) return;
    _animateInfoTo(_infoY > 0 ? 0 : _infoMaxHeight);
  }

  void _notifyInfoProgress() {
    final progress = (_infoY / _infoMaxHeight).clamp(0.0, 1.0);
    widget.onInfoProgressChanged?.call(progress);
  }

  Matrix4? _animFrom;
  Matrix4? _animTo;

  void _applyZoomAnim() {
    if (_animFrom == null || _animTo == null) return;
    _txCtrl.value = Matrix4Tween(
      begin: _animFrom,
      end: _animTo,
    ).evaluate(_zoomAnim);
  }

  void _onDoubleTap(TapDownDetails details) {
    final current = _txCtrl.value.getMaxScaleOnAxis();
    if (current > 1.05) {
      _animateTo(Matrix4.identity());
    } else {
      final position = details.localPosition;
      final zoom = Matrix4.identity()
        ..translateByDouble(-position.dx * 1.5, -position.dy * 1.5, 0, 1)
        ..scaleByDouble(2.5, 2.5, 1, 1);
      _animateTo(zoom);
    }
  }

  void _animateTo(Matrix4 target) {
    _animFrom = _txCtrl.value;
    _animTo = target;
    _zoomAnim
      ..value = 0
      ..forward();
  }

  void _onInteractionEnd(ScaleEndDetails details) {
    // If the user released at (near-)min scale, snap the image back to its
    // centred identity. Prevents the "stuck pulled to a corner" state at 1×.
    final scale = _txCtrl.value.getMaxScaleOnAxis();
    if (scale <= 1.02) {
      _animateTo(Matrix4.identity());
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = widget.entry.isVideo;
    final bytesToShow = _hiResBytes ?? _lowResBytes;
    final shown =
        _animation != null ||
        bytesToShow != null ||
        _baseImage != null ||
        _fullResBytes != null;

    // Nothing could render it (UI-10): say so instead of spinning forever.
    if (!shown && _unshowable) {
      return GestureDetector(
        onTap: widget.onTap,
        child: const _BlackPage(child: _UnshowableBlock()),
      );
    }

    // Nothing to paint yet (no cached thumb and the entity is still
    // resolving) → show the loader. A video with a cached thumb shows it
    // while its entity resolves, so the Hero lands on the first frame.
    if (!shown || (isVideo && _entity == null && bytesToShow == null)) {
      return GestureDetector(
        onTap: widget.onTap,
        child: const _BlackPage(child: _LoadingBlock()),
      );
    }

    return AnimatedBuilder(
      animation: _txCtrl,
      builder: (ctx, _) {
        final scale = _txCtrl.value.getMaxScaleOnAxis();
        final isZoomed = scale > 1.02;

        // Rubber-band visuals — only the dismiss-down gesture moves the image
        // and fades the background. The info-up gesture leaves the image
        // alone and only animates the inline sheet below.
        final dragProgress = (_dismissDy / _dismissThreshold).clamp(0.0, 1.0);
        final dragScale = 1.0 - dragProgress * 0.15;
        final bgDim = 1.0 - dragProgress;
        final infoProgress = (_infoY / _infoMaxHeight).clamp(0.0, 1.0);

        final imageContent = Center(
          child: Hero(
            tag: 'asset-${widget.entry.id}',
            // Straight rect tween → the tapped photo scales directly up to fill
            // the screen. (The default Material arc made it swoop, which read as
            // a janky entry.)
            createRectTween: (a, b) => RectTween(begin: a, end: b),
            flightShuttleBuilder: assetHeroShuttle(widget.entry.id),
            child: isVideo && _entity == null
                ? _videoPoster(bytesToShow!)
                : isVideo
                ? AssetVideoPlayer(
                    asset: _entity!,
                    poster: bytesToShow == null
                        ? null
                        : _videoPoster(bytesToShow),
                    muted: widget.muted,
                    onMutedChanged: widget.onMutedChanged,
                    allowFullscreen: true,
                    onTap: widget.onTap,
                    controlsVisible: widget.uiVisible,
                    controls: widget.videoControls,
                    inlineTimeline: false,
                  )
                : _animation != null && widget.isActive
                ? _framed(_playAnimation(_animation!, bytesToShow))
                : _framed(
                    Stack(
                      alignment: Alignment.center,
                      fit: _aspect != null ? StackFit.expand : StackFit.loose,
                      children: [
                        if (_lowResBytes != null)
                          Image.memory(
                            _lowResBytes!,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.low,
                          ),
                        AnimatedSwitcher(
                          duration: AppDuration.normal,
                          switchInCurve: AppCurves.decelerate,
                          // Same frame as the placeholder beneath it.
                          layoutBuilder: (current, previous) => Stack(
                            alignment: Alignment.center,
                            fit: _aspect != null
                                ? StackFit.expand
                                : StackFit.loose,
                            children: [...previous, ?current],
                          ),
                          child: _hiResBytes == null
                              ? const SizedBox.shrink(key: ValueKey('hi-empty'))
                              : Image.memory(
                                  _hiResBytes!,
                                  key: const ValueKey('hi-loaded'),
                                  fit: BoxFit.contain,
                                  gaplessPlayback: true,
                                  filterQuality: FilterQuality.high,
                                ),
                        ),
                        if (_baseImage != null)
                          RawImage(
                            image: _baseImage,
                            fit: BoxFit.contain,
                            filterQuality: FilterQuality.high,
                          ),
                        // The original's tiles in view, on top once zoomed in.
                        if (_region != null && _animation == null)
                          Positioned.fill(
                            child: RegionTiles(
                              region: _region!,
                              transform: _txCtrl,
                              baseLongEdge: 1080,
                            ),
                          ),
                        // Or the bounded original where tiles are unavailable.
                        if (_fullResBytes != null && _animation == null)
                          Image(
                            image: fullResImage(_fullResBytes!),
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.high,
                            errorBuilder: (_, __, ___) =>
                                const SizedBox.shrink(),
                          ),
                      ],
                    ),
                  ),
          ),
        );

        // InteractiveViewer is the canonical zoom/pan host. We mount it the
        // same way in both modes — only the surrounding gesture handlers
        // differ.
        final viewer = InteractiveViewer(
          transformationController: _txCtrl,
          minScale: _minScale,
          maxScale: _maxScale,
          panEnabled: isZoomed,
          scaleEnabled: !isVideo,
          // boundaryMargin zero clamps panning to the image's edges — the
          // image can't be pushed off-screen no matter how hard the user
          // pans. EdgeInsets.all(infinity) would let them keep flicking
          // past the edge forever, which feels broken on a phone.
          boundaryMargin: EdgeInsets.zero,
          clipBehavior: Clip.none,
          onInteractionEnd: _onInteractionEnd,
          child: imageContent,
        );

        // The GestureDetector only handles tap + double-tap. Vertical drag
        // is tracked manually via the outer Listener's onPointerMove so
        // it never competes with the InteractiveViewer scale recognizer
        // (or the parent PageView's horizontal drag) in the gesture arena.
        final gestureLayer = GestureDetector(
          onTap: () {
            if (_infoY > 0) {
              _animateInfoTo(0);
            } else {
              widget.onTap();
            }
          },
          // Double-tap zooms photos only. Registering it on a video would
          // hold every single tap until the double-tap window passes.
          onDoubleTapDown: widget.entry.isVideo ? null : _onDoubleTap,
          onDoubleTap: widget.entry.isVideo ? null : () {},
          child: viewer,
        );

        return Stack(
          fit: StackFit.expand,
          children: [
            // Background — fades from black to transparent so the route
            // beneath shows through during dismiss.
            Positioned.fill(
              child: Container(color: Colors.black.withValues(alpha: bgDim)),
            ),
            // Image + transforms. Listener tracks every pointer event (it
            // does NOT participate in the gesture arena) so the scale
            // recognizer inside InteractiveViewer is free to win the moment
            // a second finger lands.
            Transform.translate(
              offset: Offset(0, _dismissDy),
              child: Transform.scale(
                scale: dragScale,
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: _onPointerDown,
                  onPointerMove: _onPointerMove,
                  onPointerUp: _onPointerUp,
                  onPointerCancel: _onPointerUp,
                  child: gestureLayer,
                ),
              ),
            ),
            // Inline info sheet — mounted lazily once pulled/tapped so swiping
            // across photos doesn't load full originBytes for every asset.
            if (_entity != null && (_infoLoaded || _infoY > 0))
              _InlineInfoSheet(
                asset: _entity!,
                infoY: _infoY,
                maxHeight: _infoMaxHeight,
                infoProgress: infoProgress,
                onDragUpdate: (dy) {
                  if (_zoomLocked) return;
                  _infoAnim.stop();
                  setState(() {
                    _infoLoaded = true;
                    _infoY = (_infoY - dy).clamp(0.0, _infoMaxHeight);
                  });
                  _notifyInfoProgress();
                },
                onDragEnd: (velocity) {
                  if (velocity > _infoVelocityThreshold) {
                    _animateInfoTo(0);
                  } else if (velocity < -_infoVelocityThreshold ||
                      _infoY > _infoMaxHeight * 0.5) {
                    _animateInfoTo(_infoMaxHeight);
                  } else {
                    _animateInfoTo(0);
                  }
                },
                onClose: () => _animateInfoTo(0),
              ),
          ],
        );
      },
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _InlineInfoSheet — a metadata sheet that lives inside the asset page and
// is dragged up by the user (gradually) rather than appearing modally.
// Renders its own scrim that fades in with `infoProgress`, taps the scrim to
// close.
// ─────────────────────────────────────────────────────────────────────────────

class _InlineInfoSheet extends StatelessWidget {
  const _InlineInfoSheet({
    required this.asset,
    required this.infoY,
    required this.maxHeight,
    required this.infoProgress,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onClose,
  });

  final AssetEntity asset;
  final double infoY;
  final double maxHeight;
  final double infoProgress;
  final ValueChanged<double> onDragUpdate;
  final ValueChanged<double> onDragEnd;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;

    return Stack(
      children: [
        // Scrim above the sheet — fades in with progress, taps close.
        if (infoProgress > 0.01)
          Positioned.fill(
            child: IgnorePointer(
              ignoring: infoProgress < 0.1,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onClose,
                child: Container(
                  color: Colors.black.withValues(alpha: 0.45 * infoProgress),
                ),
              ),
            ),
          ),
        // The sheet itself.
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: maxHeight,
          child: Transform.translate(
            offset: Offset(0, maxHeight - infoY),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragUpdate: (d) => onDragUpdate(d.delta.dy),
              onVerticalDragEnd: (d) =>
                  onDragEnd(d.velocity.pixelsPerSecond.dy),
              child: Container(
                decoration: BoxDecoration(
                  color: hc.surface,
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(AppRadius.xl),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.18),
                      blurRadius: 16,
                      offset: const Offset(0, -4),
                    ),
                  ],
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    const HaynSheetHandle(),
                    Expanded(
                      // Pulling the content DOWN while it's already at the top
                      // (overscroll) closes the sheet — so a swipe-down anywhere
                      // dismisses it, not just a drag on the handle. When there
                      // IS more content above, the same gesture scrolls first.
                      child: NotificationListener<ScrollNotification>(
                        onNotification: (n) {
                          if (n is OverscrollNotification &&
                              n.overscroll < 0 &&
                              n.dragDetails != null) {
                            onDragUpdate(-n.overscroll);
                            return true;
                          }
                          if (n is ScrollEndNotification) {
                            onDragEnd(0);
                          }
                          return false;
                        },
                        child: AssetMetadataSheet(
                          key: ObjectKey(asset), // an edit reads it again
                          asset: asset,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// The viewer's black page with [child] centred, for when there is no image
/// yet or at all: the route is transparent, so without it the library shows
/// through (UI-64).
class _BlackPage extends StatelessWidget {
  const _BlackPage({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Colors.black,
    child: Center(child: child),
  );
}

class _UnshowableBlock extends StatelessWidget {
  const _UnshowableBlock();
  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(
          Icons.broken_image_outlined,
          size: 40,
          color: Colors.white70,
        ),
        const SizedBox(height: AppSpacing.s3),
        Text(
          l.viewerUnshowable,
          style: Theme.of(
            context,
          ).textTheme.bodyMedium?.copyWith(color: Colors.white70),
        ),
      ],
    );
  }
}

class _LoadingBlock extends StatelessWidget {
  const _LoadingBlock();
  @override
  Widget build(BuildContext context) => const SizedBox(
    width: 80,
    height: 80,
    child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white),
  );
}

// ─────────────────────────────────────────────────────────────────────────────
// _DetailAppBar — translucent over the photo. Back + date title + info / more.
// ─────────────────────────────────────────────────────────────────────────────

class _DetailAppBar extends StatelessWidget {
  const _DetailAppBar({
    required this.title,
    required this.muted,
    required this.onToggleMute,
    required this.onInfo,
    required this.onShare,
    required this.onDuplicate,
    required this.onDelete,
  });
  final String title;

  /// Sound state of the video on screen; null for a photo (no button).
  final bool? muted;
  final VoidCallback onToggleMute;
  final VoidCallback onInfo;
  final VoidCallback onShare;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.black.withValues(alpha: 0.55), Colors.transparent],
        ),
      ),
      child: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        foregroundColor: Colors.white,
        systemOverlayStyle: SystemUiOverlayStyle.light,
        leading: IconButton(
          tooltip: MaterialLocalizations.of(context).backButtonTooltip,
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        title: Text(
          title,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        actions: [
          if (muted case final muted?)
            IconButton(
              tooltip: muted
                  ? AppLocalizations.of(context).videoUnmute
                  : AppLocalizations.of(context).videoMute,
              icon: Icon(
                muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
              ),
              onPressed: onToggleMute,
            ),
          IconButton(
            tooltip: AppLocalizations.of(context).selectionInfo,
            icon: const Icon(Icons.info_outline_rounded),
            onPressed: onInfo,
          ),
          // A popup anchored to the button (it scales out FROM here, just under
          // the dots) rather than a sheet from the bottom.
          PopupMenuButton<int>(
            tooltip: AppLocalizations.of(context).selectionMore,
            icon: const Icon(Icons.more_horiz_rounded),
            color: context.hc.surface,
            position: PopupMenuPosition.under,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.lg),
            ),
            onSelected: (v) {
              HapticFeedback.lightImpact();
              switch (v) {
                case 0:
                  onShare();
                case 1:
                  onDuplicate();
                case 2:
                  onDelete();
              }
            },
            itemBuilder: (ctx) {
              final l = AppLocalizations.of(ctx);
              final hc = ctx.hc;
              PopupMenuItem<int> item(
                int v,
                IconData icon,
                String label, {
                Color? color,
              }) => PopupMenuItem<int>(
                value: v,
                child: Row(
                  children: [
                    Icon(icon, size: 20, color: color ?? hc.text2),
                    const SizedBox(width: AppSpacing.s3),
                    Text(label, style: TextStyle(color: color)),
                  ],
                ),
              );
              return [
                item(0, Icons.ios_share_rounded, l.actionShare),
                item(1, Icons.copy_rounded, l.actionDuplicate),
                const PopupMenuDivider(),
                item(
                  2,
                  Icons.delete_outline_rounded,
                  l.commonDelete,
                  color: hc.dangerColor,
                ),
              ];
            },
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _DetailActionBar — bottom row of operations relevant to the asset type.
// Translucent black with edge fade-in, down to the screen's bottom edge.
// ─────────────────────────────────────────────────────────────────────────────

/// A bar button. A dimmed one still answers its tap (to say why it does
/// not apply).
/// What an asset's tools depend on beyond its spine entry.
typedef _ToolFacts = ({
  String id,
  bool video,
  int width,
  int height,
  bool moves,
});

typedef _BarAction = (
  IconData icon,
  String label,
  VoidCallback onTap, {
  bool dimmed,
});

class _DetailActionBar extends StatelessWidget {
  const _DetailActionBar({
    required this.tools,
    required this.slots,
    required this.moreOpen,
    required this.onMore,
  });

  /// The bar's cells, the same for photos and videos (UI-45): 4 or 5, as
  /// the user set (SET-01).
  final int slots;

  /// The columns of the row "more" opens; it is not bound by [slots].
  static const trayColumns = 5;

  /// Every tool the asset offers, in order; [splitBarTools] decides which
  /// sit on the bar and which "more" holds.
  final List<_BarAction> tools;
  final bool moreOpen;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final (:bar, :more) = splitBarTools(tools, slots: slots);
    final open = moreOpen && more.isNotEmpty;
    final List<_BarAction> cells = [
      ...bar,
      if (more.isNotEmpty)
        (
          open ? Icons.close_rounded : Icons.more_horiz_rounded,
          l.selectionMore,
          onMore,
          dimmed: false,
        ),
    ];
    // A row's tools share its whole width evenly, never packed to one side.
    Widget row(List<_BarAction> items) => Row(
      children: [
        for (final (icon, label, cb, :dimmed) in items)
          Expanded(
            child: DetailActionButton(
              icon: icon,
              label: label,
              onTap: cb,
              dimmed: dimmed,
            ),
          ),
      ],
    );

    // The backdrop runs under the home indicator to the screen's bottom edge;
    // only the buttons sit above the inset. "More" lays its tools over what
    // is above the bar (the filmstrip), so nothing moves.
    return HaynBarTray(
      open: open,
      tray: ColoredBox(
        color: Colors.black.withValues(alpha: 0.88),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final items in trayRows(more, columns: trayColumns))
              row(items),
          ],
        ),
      ),
      child: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [Colors.black.withValues(alpha: 0.6), Colors.transparent],
          ),
        ),
        padding: EdgeInsets.only(
          top: AppSpacing.md,
          bottom: AppSpacing.s2 + MediaQuery.paddingOf(context).bottom,
        ),
        child: row(cells),
      ),
    );
  }
}

@visibleForTesting
class DetailActionButton extends StatefulWidget {
  const DetailActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.dimmed = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool dimmed;

  @override
  State<DetailActionButton> createState() => _DetailActionButtonState();
}

class _DetailActionButtonState extends State<DetailActionButton> {
  bool _pressed = false;
  @override
  Widget build(BuildContext context) {
    final color = widget.dimmed ? Colors.white38 : Colors.white;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _pressed = true),
      onTapUp: (_) => setState(() => _pressed = false),
      onTapCancel: () => setState(() => _pressed = false),
      onTap: widget.onTap,
      child: AnimatedScale(
        duration: AppDuration.micro,
        scale: _pressed ? 0.92 : 1.0,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(widget.icon, color: color, size: 24),
              const SizedBox(height: 4),
              // The cell's width is the bar's share: a label too long for
              // it, at large text, shrinks instead of being cut (UI-51).
              Padding(
                // Labels shrunk to their cells' width would touch.
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    widget.label,
                    style: TextStyle(
                      color: color,
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                    maxLines: 1,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
