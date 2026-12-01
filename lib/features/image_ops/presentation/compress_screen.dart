import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_avif/flutter_avif.dart' show AvifImage;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../app/theme/motion.dart';
import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../data/index/index_providers.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../library/presentation/widgets/id_thumbnail.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../trash/data/trash_repository.dart';
import '../data/compress_estimate_controller.dart';
import '../data/image_compress_task.dart';
import '../data/image_encoder.dart';
import '../data/image_probe.dart';
import '../data/native_image_encoder.dart';
import '../data/native_image_info.dart';
import '../data/platform_pixels.dart';
import '../data/region_image.dart';
import '../data/source_facts.dart';
import '../domain/image_format_policy.dart';
import '../../library/presentation/full_res_image.dart';
import 'preview_encodes.dart';
import 'widgets/compress_estimate_card.dart';
import 'widgets/region_tiles.dart';
import '../data/current_asset_bytes.dart';

// ─────────────────────────────────────────────────────────────────────────────
// CompressScreen — same philosophy as Surgical Arena: comparison preview on
// top, Auto/Advanced toggle below, estimate card, then the primary action.
//
//   [Cancel]   Compress image   [Done]
//   ┌────────────────────────────────────┐
//   │ Comparison viewer (zoomable)       │
//   └────────────────────────────────────┘
//   [Auto | Advanced]
//   auto banner OR advanced settings
//   ┌────────────────────────────────────┐
//   │ Estimated 4.8 MB → 1.2 MB · -75%   │
//   └────────────────────────────────────┘
//   [Compress now]
// ─────────────────────────────────────────────────────────────────────────────

enum _Mode { auto, advanced }

class CompressScreen extends ConsumerStatefulWidget {
  const CompressScreen({required this.assetIds, super.key});
  final List<String> assetIds;

  @override
  ConsumerState<CompressScreen> createState() => _CompressScreenState();
}

class _CompressScreenState extends ConsumerState<CompressScreen> {
  _Mode _mode = _Mode.auto;
  DefaultFormat _format = DefaultFormat.auto;
  double _quality = 80;
  bool _keepMetadata = true;
  // Off by default: the copy gets the current time so it lands at the top of
  // the timeline. The user opts in to keep the original capture date.
  bool _keepOriginalTime = false;

  /// The smaller encode replaces the original instead of a new copy
  /// (EDIT-15). Off by default.
  bool _replaceOriginal = false;

  // Work from ids only — `select all` can hand us thousands. The active
  // preview + estimate are resolved lazily by id; we never build an
  // AssetEntity list.
  List<String> get _ids => widget.assetIds;
  bool get _isSingle => _ids.length == 1;
  Uint8List? _previewBytes;
  int _activeAssetIndex = 0;

  /// Summed original byte size of the WHOLE selection, from the index.
  int _originalBytes = 0;

  // ── Multi-image live size estimate ─────────────────────────────────────
  EstimateResult? _estimate;
  Timer? _estimateDebounce;

  // ── Single-image real encode ──────────────────────────────────────────
  // For ONE image we don't guess: load the original, probe alpha, and run the
  // ACTUAL encoder (debounced), so the before/after preview + size are the
  // truth. Skipped for multi-select (that would mean loading every original —
  // which is exactly what the index-based estimate avoids).
  Uint8List? _originBytes;
  String? _originId; // the image [_originBytes] belongs to
  Uint8List? _originShown; // what the "before" pane draws (IMG-13 on Android)
  int _beforeSize = 0;
  SourceFacts? _facts; // alpha + HDR of the ORIGINAL, read once per image
  bool? get _hasAlpha => _facts?.alpha;
  NativeImageInfo? _info; // real bit depth / alpha / HDR of the source
  int _bitDepth = 0; // target: 0 = match source (preserves HDR), 8 = SDR
  EncodedImage? _encoded;
  double _encodeMs = 0; // active image's real encode time (anchors the ETA)
  bool _encoding = false;
  bool _encodeFailed = false; // the last preview encode failed (no result)
  Timer? _debounce;
  // Each encode keeps the request it started with; a change makes it stale
  // at once, and the save reuses a result only under its own request (RV-01).
  // It waits in the heavy-work gate like a task (RUN-02).
  final _previews = PreviewEncodes();
  int _loadGen = 0; // the newest _loadActive; an older one publishes nothing
  int _estimateGen = 0; // likewise for _runEstimate

  // The compare panes show both images bounded from afar and read them by
  // tiles when zoomed (PERF-03), so neither is ever decoded whole. A region
  // is null where none reads it (non-AVIF on iOS, M-07; a PQ/HLG AVIF):
  // that pane is then decoded within [_comparePreviewEdge].
  final _compareCtrl = TransformationController();
  final _compareKey = GlobalKey();
  RegionImage? _beforeRegion;
  RegionImage? _afterRegion;
  Uint8List? _encodedShown; // what the "after" pane draws (IMG-13/21)
  static const int _compareBaseEdge = 2048;
  static const int _comparePreviewEdge = 4096;

  @override
  void initState() {
    super.initState();
    // Seed from the user's saved defaults so this screen AGREES with the
    // selection chip (which projects savings from the same defaults) AND so Auto
    // mode actually USES those defaults — quality included — instead of a
    // hard-coded format=auto/q80.
    _format = ref.read(defaultFormatProvider);
    _quality = qualityIntFor(ref.read(defaultQualityProvider)).toDouble();
    // Always open in Auto — it simply honours the saved defaults (format +
    // quality). We never force the user into Advanced; that's opt-in for tweaks.
    _mode = _Mode.auto;
    _loadActive();
    if (!_isSingle) _loadOriginalBytes();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _previews.invalidate();
    _estimateDebounce?.cancel();
    _compareCtrl.dispose();
    _beforeRegion?.close();
    _afterRegion?.close();
    super.dispose();
  }

  Future<void> _loadOriginalBytes() async {
    // Real sizes from the index span the whole selection (no asset.file).
    final facts = await ref.read(mediaIndexDatabaseProvider).factsFor(_ids);
    final sum = facts.fold<int>(0, (s, f) => s + f.sizeBytes);
    if (mounted) setState(() => _originalBytes = sum);
    _scheduleEstimate(); // instant metadata prior; refines after the encode
  }

  /// Load the ACTIVE image (single, or the one selected in the batch switcher):
  /// origin + thumbnail + alpha/HDR probe, then kick a real encode for the
  /// preview. The encode of this one image doubles as the calibration anchor for
  /// a batch estimate — so we never encode the whole selection (that OOM'd).
  Future<void> _loadActive() async {
    if (_ids.isEmpty) return;
    final gen = ++_loadGen;
    final id = _ids[_activeAssetIndex];
    final entity = await AssetEntityCache.load(id);
    if (!mounted || gen != _loadGen) return;
    if (entity == null) {
      setState(() => _encodeFailed = true);
      return;
    }
    // Only the dimmed backdrop while encoding: the library may give none
    // (UI-10: iOS Photos makes none for a 10-bit AVIF), which must not stop
    // the panes, which come from the original.
    Uint8List? thumb;
    try {
      thumb = await entity.thumbnailDataWithSize(
        const ThumbnailSize.square(1080),
      );
    } catch (_) {
      thumb = null;
    }
    if (thumb == null) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.display,
        MediaDiagnosticCode.unavailable,
      );
    }
    final origin = await CurrentAssetBytes.read(entity);
    if (!mounted) return;
    final facts = origin == null ? null : await SourceInspector.inspect(origin);
    final info = origin == null ? null : await NativeImageProbe.probe(origin);
    final region = origin == null ? null : await RegionImage.open(origin);
    final shown = origin == null
        ? null
        : await PlatformPixels.forDisplay(
            origin,
            maxEdge: region != null ? _compareBaseEdge : _comparePreviewEdge,
          );
    // Another load started meanwhile (another image, or A→B→A): it fills
    // the panes.
    if (!mounted || gen != _loadGen) {
      await region?.close();
      return;
    }
    setState(() {
      _previewBytes = thumb;
      _originBytes = origin;
      _originId = id;
      _originShown = shown;
      _beforeRegion?.close();
      _beforeRegion = region;
      _beforeSize = origin?.length ?? 0;
      _facts = facts;
      _info = info;
      _encodeFailed = origin == null;
    });
    _scheduleEncode();
  }

  /// Debounced real encode of the ACTIVE image — re-runs when format / quality /
  /// metadata change, without thrashing on every slider tick. Runs for both
  /// single and multi (multi uses it as the preview + the estimate anchor).
  void _scheduleEncode() {
    if (_originBytes == null) return;
    // What is in flight was asked for other settings.
    _previews.invalidate();
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), _runEncode);
  }

  Future<void> _runEncode() async {
    final src = _originBytes;
    final request = _request(_originId);
    if (src == null || request == null) return;
    final caps = ref.read(formatCapabilitiesProvider);
    final target = ImageFormatPolicy.resolve(
      choice: request.format,
      hasAlpha: _hasAlpha,
      caps: caps,
      giant: _facts?.giant ?? false,
    );
    final job = _previews.begin(request);
    setState(() {
      _encoding = true;
      _encodeFailed = false;
    });
    if (!_isSingle) _scheduleEstimate(); // show prior + spinner while encoding
    try {
      final sw = Stopwatch()..start();
      final result = await ImageEncoder.encode(
        source: src,
        target: target.format,
        allowFormatFallback: request.format == DefaultFormat.auto,
        quality: request.quality,
        facts:
            _facts ??
            const SourceFacts(alpha: null, directHdr: null, gainMap: null),
        keepMetadata: request.keepMetadata,
        keepOriginalTime: request.keepOriginalTime,
        bitDepth: request.bitDepth,
        ticket: job.ticket,
      );
      sw.stop();
      if (!mounted || !_previews.isCurrent(job)) return;
      final region = await RegionImage.open(result.bytes);
      final shown = await PlatformPixels.forDisplay(
        result.bytes,
        maxEdge: region != null ? _compareBaseEdge : _comparePreviewEdge,
      );
      if (!mounted || !_previews.complete(job, result)) {
        await region?.close();
        return;
      }
      setState(() {
        _encoded = result;
        _encodedShown = shown;
        _afterRegion?.close();
        _afterRegion = region;
        _encodeMs = sw.elapsedMicroseconds / 1000.0;
        _encoding = false;
      });
      if (!_isSingle) {
        _runEstimate(); // refine the batch estimate with the anchor
      }
    } catch (_) {
      if (!mounted || !_previews.isCurrent(job)) return;
      // No result for these settings: never show the previous ones' instead.
      _previews.clear();
      setState(() {
        _encoding = false;
        _encodeFailed = true;
        _encoded = null;
        _encodedShown = null;
        _afterRegion?.close();
        _afterRegion = null;
      });
      if (!_isSingle) _runEstimate();
    }
  }

  /// Debounced batch estimate (multi only). Light: metadata prior calibrated by
  /// the active image's real encode (the anchor) — no per-image sampling.
  void _scheduleEstimate() {
    if (_isSingle || _ids.isEmpty) return;
    _estimateDebounce?.cancel();
    _estimateDebounce = Timer(const Duration(milliseconds: 250), _runEstimate);
  }

  Future<void> _runEstimate() async {
    if (_isSingle) return;
    final gen = ++_estimateGen;
    final ctrl = CompressEstimateController(ref);
    final q = _quality.round();
    // Anchor on the active image once its real encode is in.
    final anchored = _encoded != null && !_encoding;
    final res = await ctrl.estimate(
      ids: _ids,
      target: _format,
      quality: q,
      anchorId: anchored ? _ids[_activeAssetIndex] : null,
      anchorRealBytes: anchored ? _encoded!.bytes.length : null,
      anchorMs: anchored ? _encodeMs : null,
    );
    // A newer estimate (other settings) runs or ran: this one is stale.
    if (!mounted || gen != _estimateGen) return;
    setState(
      () => _estimate = EstimateResult(
        size: res.size,
        refining: _encoding, // still computing the anchor
        etaSeconds: res.etaSeconds,
      ),
    );
  }

  /// The "after" pane: the REAL full-resolution encode (single AND multi now —
  /// multi compresses the active image for the preview). While that encode is in
  /// flight it shows a CLEAR "compressing…" state over the dimmed source, never a
  /// fake desaturated "result", so the user always knows whether it's done.
  Widget _afterWidget() {
    final enc = _encoded;
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    if (!_encoding && enc == null && _encodeFailed) {
      return Stack(
        fit: StackFit.expand,
        children: [
          if (_previewBytes != null)
            Opacity(
              opacity: 0.3,
              child: Image.memory(
                _previewBytes!,
                fit: BoxFit.contain,
                gaplessPlayback: true,
              ),
            ),
          Center(
            child: Text(
              l.compressPreviewFailed,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: hc.text2),
            ),
          ),
        ],
      );
    }
    if (_encoding || enc == null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          if (_previewBytes != null)
            Opacity(
              opacity: 0.3,
              child: Image.memory(
                _previewBytes!,
                fit: BoxFit.contain,
                gaplessPlayback: true,
              ),
            ),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.4,
                    color: hc.accent,
                  ),
                ),
                const SizedBox(height: AppSpacing.s3),
                Text(
                  l.compressComputing,
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: hc.text2),
                ),
              ],
            ),
          ),
        ],
      );
    }
    // The comparison is for zooming in on REAL compression artefacts: the
    // tiles in view come at full detail. Android shows a HEIC or AVIF through
    // its bridge (IMG-13, and the HEIC's profile, IMG-21).
    final shown = _encodedShown ?? enc.bytes;
    final region = _afterRegion;
    if (region != null) {
      return _tiledPane(_bounded(shown, _compareBaseEdge), region);
    }
    if (identical(shown, enc.bytes) && enc.format == DefaultFormat.avif) {
      return AvifImage.memory(enc.bytes, fit: BoxFit.contain);
    }
    return _bounded(shown, _comparePreviewEdge);
  }

  /// [bytes] decoded within [maxEdge]; the thumbnail if they will not decode.
  Widget _bounded(Uint8List bytes, int maxEdge) => Image(
    image: boundedImage(bytes, maxEdge),
    fit: BoxFit.contain,
    gaplessPlayback: true,
    errorBuilder: (_, __, ___) => _previewBytes != null
        ? Image.memory(_previewBytes!, fit: BoxFit.contain)
        : const SizedBox.shrink(),
  );

  /// A pane read by tiles: [base] from afar, [region]'s tiles in view once
  /// zoomed past it, in one box of the image's shape.
  Widget _tiledPane(Widget base, RegionImage region) => AspectRatio(
    aspectRatio: region.width / region.height,
    child: Stack(
      fit: StackFit.expand,
      children: [
        base,
        RegionTiles(
          region: region,
          transform: _compareCtrl,
          baseLongEdge: _compareBaseEdge,
          viewportKey: _compareKey,
        ),
      ],
    ),
  );

  /// The "before" pane: the original, its tiles in view at full detail when
  /// zoomed (so zooming compares true quality), with the quick thumbnail as
  /// the placeholder until it loads / if a format can't decode in the engine.
  Widget _beforeWidget() {
    final origin = _originShown;
    final region = _beforeRegion;
    if (origin != null && region != null) {
      return _tiledPane(_bounded(origin, _compareBaseEdge), region);
    }
    if (origin != null) return _bounded(origin, _comparePreviewEdge);
    final thumb = _previewBytes;
    if (thumb == null) return const SizedBox.shrink();
    return Image.memory(thumb, fit: BoxFit.contain, gaplessPlayback: true);
  }

  /// Light note on a format: only what the active image has and that choice
  /// drops (user decision 2026-09-29). Never a warning; nothing for images
  /// without transparency or HDR.
  String? _formatNote(DefaultFormat choice) {
    final facts = _facts;
    if (facts == null) return null;
    final resolved = ImageFormatPolicy.resolve(
      choice: choice,
      hasAlpha: facts.alpha,
      caps: ref.read(formatCapabilitiesProvider),
      giant: facts.giant,
    ).format;
    final lost = ImageFormatPolicy.losses(
      format: resolved,
      sourceAlpha: facts.alpha == true,
      sourceDirectHdr: facts.directHdr == true,
      sourceGainMap: facts.gainMap == true,
      sourceIsAvif:
          _originBytes != null &&
          ImageProbe.sniff(_originBytes!) == SniffedFormat.avif,
      keepMetadata: _keepMetadata,
      platformCopiesGainMap: Platform.isIOS,
    );
    final l = AppLocalizations.of(context);
    return switch (lost) {
      (alpha: true, hdr: true) => l.formatNoteNoAlphaNoHdr,
      (alpha: true, hdr: false) => l.formatNoteNoAlpha,
      (alpha: false, hdr: true) => l.formatNoteNoHdr,
      (alpha: false, hdr: false) => null,
    };
  }

  void _switchActive(int newIndex) {
    if (newIndex == _activeAssetIndex) return;
    // The previous image's encode, pending or done, is not this one's; nor
    // are its bytes and facts, which a settings change would encode.
    _debounce?.cancel();
    _previews.invalidate();
    _previews.clear();
    setState(() {
      _activeAssetIndex = newIndex;
      _previewBytes = null;
      _originBytes = null;
      _originId = null;
      _originShown = null;
      _facts = null;
      _info = null;
      _encoding = false;
      _encodeFailed = false;
      _encoded = null;
      _encodedShown = null;
      _beforeRegion?.close();
      _beforeRegion = null;
      _afterRegion?.close();
      _afterRegion = null;
      _compareCtrl.value = Matrix4.identity();
    });
    HapticFeedback.selectionClick();
    _loadActive();
  }

  /// The current settings for image [id]; null without one. The depth is
  /// the user's within what the resolved format offers (IMG-23).
  PreviewRequest? _request(String? id) {
    if (id == null) return null;
    final caps = ref.read(formatCapabilitiesProvider);
    final resolved = ImageFormatPolicy.resolve(
      choice: _format,
      hasAlpha: _hasAlpha,
      caps: caps,
      giant: _facts?.giant ?? false,
    ).format;
    return PreviewRequest(
      assetId: id,
      format: _format,
      quality: _quality.round(),
      keepMetadata: _keepMetadata,
      // A replaced original keeps its capture time.
      keepOriginalTime: _replaceOriginal || _keepOriginalTime,
      bitDepth: _isSingle
          ? ImageFormatPolicy.depthFor(_bitDepth, resolved, caps)
          : 0,
    );
  }

  void _apply() {
    if (_ids.isEmpty) return;
    HapticFeedback.lightImpact();
    final l = AppLocalizations.of(context);
    final q = _quality.round();
    final request = _request(_ids[_activeAssetIndex])!;
    // Hand the engine the active image's already-finished encode when it was
    // made for this image and exactly these settings — the task writes those
    // bytes as-is (metadata + time + format already baked in) instead of
    // encoding it again. For a single image that means the save is instant;
    // for a batch it spares the previewed image a second pass. A result made
    // for anything else (RV-01) → null, so we never save stale bytes.
    final activeId = request.assetId;
    final reuse = _previews.reusable(request);
    // Enqueue the real engine — it encodes each id + saves a new gallery asset,
    // surfacing in the floating Tasks badge with progress/cancel.
    unawaited(
      ref
          .read(taskRunnerProvider.notifier)
          .enqueue(
            ImageCompressTask(
              assetIds: _ids,
              format: _format,
              quality: q,
              keepMetadata: _keepMetadata,
              keepOriginalTime: _keepOriginalTime,
              bitDepth: request.bitDepth,
              precomputedId: reuse == null ? null : activeId,
              precomputed: reuse,
              replaceOriginal: _replaceOriginal,
              trash: ref.read(trashRepositoryProvider),
            ),
          ),
    );
    HaynSnack.success(context, l.compressQueued(1));
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final isBatch = _ids.length > 1;

    final caps = ref.watch(formatCapabilitiesProvider);
    // A giant image is offered JPEG and HEIC only (RUN-01): a choice it is not
    // offered shows, and encodes, as Auto for it.
    final giant = _facts?.giant ?? false;
    bool offered(DefaultFormat f) => ImageFormatPolicy.offers(
      f,
      giant: giant,
      hasAlpha: _hasAlpha,
      caps: caps,
    );
    final shownFormat = offered(_format) ? _format : DefaultFormat.auto;
    final autoResolved = giant
        ? ImageFormatPolicy.resolve(
            choice: DefaultFormat.auto,
            hasAlpha: _hasAlpha,
            caps: caps,
            giant: true,
          ).format
        : DefaultFormat.resolveAuto(caps);
    final autoFormat = shownFormat == DefaultFormat.auto
        ? autoResolved
        : shownFormat;

    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.compressTitle,
        onDone: _apply,
        doneLabel: l.commonDone,
      ),
      // The preview + Auto/Advanced toggle stay FIXED at the top; only the
      // settings/result/button below scroll. So you can zoom-compare and reach
      // the controls independently without the preview scrolling away.
      body: Column(
        children: [
          // ── Fixed: comparison preview ─────────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.s2,
              AppSpacing.md,
              0,
            ),
            child: AspectRatio(
              aspectRatio: 4 / 3,
              // The panes come from the original; the library may give no
              // thumbnail (UI-10: iOS Photos makes none for a 10-bit AVIF).
              child: (_originShown ?? _previewBytes) == null
                  ? Container(
                      decoration: BoxDecoration(
                        color: hc.surfaceSunken,
                        borderRadius: BorderRadius.circular(AppRadius.lg),
                      ),
                      child: const Center(
                        child: CircularProgressIndicator(strokeWidth: 2.4),
                      ),
                    )
                  : HaynComparisonViewer(
                      key: _compareKey,
                      controller: _compareCtrl,
                      beforeLabel: l.compressOriginalLabel,
                      afterLabel: l.compressPreviewLabel,
                      before: _beforeWidget(),
                      after: _afterWidget(),
                    ),
            ),
          ),

          // ── Fixed: asset switcher (only when batch) ───────────────────
          if (isBatch)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.s2,
                AppSpacing.md,
                0,
              ),
              child: SizedBox(
                height: 56,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _ids.length,
                  separatorBuilder: (_, __) =>
                      const SizedBox(width: AppSpacing.s2),
                  itemBuilder: (ctx, i) => _AssetSwitcherTile(
                    id: _ids[i],
                    selected: i == _activeAssetIndex,
                    onTap: () => _switchActive(i),
                  ),
                ),
              ),
            ),

          // ── Fixed: Auto/Advanced toggle ───────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.s3,
              AppSpacing.md,
              AppSpacing.s3,
            ),
            child: HaynSegmentedPill<_Mode>(
              value: _mode,
              onChanged: (m) {
                if (m == _mode) return;
                setState(() => _mode = m);
              },
              items: [
                HaynSegmentItem(value: _Mode.auto, label: l.compressModeAuto),
                HaynSegmentItem(
                  value: _Mode.advanced,
                  label: l.compressModeAdvanced,
                ),
              ],
            ),
          ),

          // ── Scrollable: settings + result + action ────────────────────
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                0,
                AppSpacing.md,
                120,
              ),
              children: [
                // ── Mode content ───────────────────────────────────────────────
                AnimatedSwitcher(
                  duration: AppDuration.normal,
                  switchInCurve: AppCurves.decelerate,
                  transitionBuilder: fadeScaleTransition,
                  child: _mode == _Mode.auto
                      ? HaynInlineBanner(
                          key: const ValueKey('auto'),
                          tone: HaynBannerTone.info,
                          icon: Icons.auto_awesome_rounded,
                          message: l.compressAutoChose(
                            DefaultFormat.labelFor(
                              autoFormat,
                              supportsHeic: caps.supportsHeic,
                              supportsHeif: caps.supportsHeif,
                            ),
                          ),
                        )
                      : HaynAdvancedSettingsCard(
                          key: const ValueKey('advanced'),
                          format: shownFormat,
                          offered: offered,
                          autoResolved: autoResolved,
                          formatNote: _formatNote,
                          quality: _quality,
                          keepMetadata: _keepMetadata,
                          bitDepth: _isSingle ? _bitDepth : null,
                          sourceBitDepth:
                              _facts?.bitDepth ??
                              ((_info?.bitDepth ?? 0) > 0
                                  ? _info!.bitDepth
                                  : null),
                          onBitDepthChanged: (v) {
                            setState(() => _bitDepth = v);
                            _scheduleEncode();
                          },
                          onFormatChanged: (v) {
                            setState(() => _format = v);
                            _scheduleEncode();
                            _scheduleEstimate();
                          },
                          onQualityChanged: (v) {
                            setState(() => _quality = v);
                            _scheduleEncode();
                            _scheduleEstimate();
                          },
                          onKeepMetaChanged: (v) {
                            setState(() => _keepMetadata = v);
                            _scheduleEncode();
                          },
                          // A replaced original keeps its capture time.
                          keepOriginalTime: _replaceOriginal
                              ? null
                              : _keepOriginalTime,
                          onKeepOriginalTimeChanged: _replaceOriginal
                              ? null
                              : (v) => setState(() => _keepOriginalTime = v),
                        ),
                ),
                const SizedBox(height: AppSpacing.md),

                // ── Save mode: a new copy, or in the original's place ─────────
                HaynSegmentedPill<bool>(
                  value: _replaceOriginal,
                  onChanged: (v) {
                    if (v == _replaceOriginal) return;
                    setState(() => _replaceOriginal = v);
                    // The time baked into the preview's encode changes.
                    if (!_keepOriginalTime) _scheduleEncode();
                  },
                  items: [
                    HaynSegmentItem(
                      value: false,
                      label: l.compressSaveModeCopy,
                    ),
                    HaynSegmentItem(
                      value: true,
                      label: l.compressSaveModeReplace,
                    ),
                  ],
                ),
                if (_replaceOriginal) ...[
                  const SizedBox(height: AppSpacing.s2),
                  Text(
                    NativeImageEncoder.android
                        ? l.compressReplaceAndroidHint
                        : l.compressReplaceIosHint,
                    style: theme.textTheme.bodySmall?.copyWith(color: hc.text2),
                    textAlign: TextAlign.center,
                  ),
                ],
                const SizedBox(height: AppSpacing.md),

                // ── Result (single = real) / estimate (multi = heuristic) ──────
                if (_isSingle)
                  _RealResultCard(
                    encoding: _encoding,
                    failed: _encodeFailed,
                    beforeBytes: _beforeSize,
                    encoded: _encoded,
                  )
                else
                  CompressEstimateCard(
                    originalBytes: _originalBytes,
                    estimate: _estimate,
                  ),
                const SizedBox(height: AppSpacing.lg),

                // ── Compress button ────────────────────────────────────────────
                HaynPrimaryButton(
                  label: isBatch
                      ? '${l.compressTitle} (${_ids.length})'
                      : l.compressTitle,
                  icon: Icons.compress_rounded,
                  onPressed: _apply,
                  size: HaynButtonSize.large,
                ),
                const SizedBox(height: AppSpacing.s3),

                Center(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.lock_outline_rounded,
                        size: 12,
                        color: hc.text3,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          l.settingsPrivacy,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: hc.text3,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _AssetSwitcherTile — small thumbnail used to switch the comparison preview
// to a specific asset in a batch.
// ─────────────────────────────────────────────────────────────────────────────

class _AssetSwitcherTile extends StatelessWidget {
  const _AssetSwitcherTile({
    required this.id,
    required this.selected,
    required this.onTap,
  });

  final String id;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: AppDuration.fast,
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          color: hc.surfaceSunken,
          borderRadius: BorderRadius.circular(AppRadius.md),
          border: Border.all(
            color: selected ? hc.accent : Colors.transparent,
            width: 2.5,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: IdThumbnail(id: id, placeholderColor: hc.surfaceSunken),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _RealResultCard — the TRUTH for a single image: actual original → actual
// encoded bytes + percent, plus the format actually produced (which may differ
// from the request if a fallback kicked in). No heuristic. Shows a warning tone
// if the chosen format grew the file (e.g. PNG of a photo).
// ─────────────────────────────────────────────────────────────────────────────

class _RealResultCard extends StatelessWidget {
  const _RealResultCard({
    required this.encoding,
    required this.failed,
    required this.beforeBytes,
    required this.encoded,
  });

  final bool encoding;
  final bool failed;
  final int beforeBytes;
  final EncodedImage? encoded;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final l = AppLocalizations.of(context);

    final loading = !failed && (encoding || encoded == null || beforeBytes == 0);
    final after = encoded?.bytes.length ?? 0;
    final grew = after > beforeBytes && beforeBytes > 0;
    final pct = beforeBytes == 0
        ? 0
        : (((beforeBytes - after).abs() / beforeBytes) * 100).round();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: (failed || grew) ? hc.surfaceSunken : hc.successSoft,
            borderRadius: BorderRadius.circular(AppRadius.lg),
          ),
          child: failed
              ? Row(
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 18,
                      color: hc.text3,
                    ),
                    const SizedBox(width: AppSpacing.s3),
                    Flexible(
                      child: Text(
                        l.compressPreviewFailed,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: hc.text2,
                        ),
                      ),
                    ),
                  ],
                )
              : loading
              ? Row(
                  children: [
                    SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: hc.text3,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s3),
                    Text(
                      l.compressComputing,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: hc.text2,
                      ),
                    ),
                  ],
                )
              : Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              _fmt(beforeBytes),
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium?.copyWith(
                                color: hc.text3,
                                decoration: TextDecoration.lineThrough,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.s2),
                          Icon(
                            Icons.arrow_forward_rounded,
                            size: 16,
                            color: hc.text3,
                          ),
                          const SizedBox(width: AppSpacing.s2),
                          Flexible(
                            child: Text(
                              _fmt(after),
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium?.copyWith(
                                color: grew ? hc.warningColor : hc.successColor,
                                fontWeight: FontWeight.w800,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s2),
                    // Actual format produced (surfaces any fallback).
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.s2,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: hc.surface2,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                      child: Text(
                        encoded!.format.techName,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: hc.text2,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s2),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.s2,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: grew ? hc.warningColor : hc.successColor,
                        borderRadius: BorderRadius.circular(AppRadius.full),
                      ),
                      child: Text(
                        grew ? '+$pct%' : '−$pct%',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  static String _fmt(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
