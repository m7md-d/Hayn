import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../data/video_compress_task.dart';

// ─────────────────────────────────────────────────────────────────────────────
// CompressVideoScreen (user decisions 2026-12-02, docs/19 «واجهة الضغط»):
//   • a bit-rate slider with the estimated size; quality buttons move it to
//     the preset DarkVid computes for the codec, size and frame rate;
//   • codec: only those with a hardware encoder on this phone;
//   • resolution: original, and 1080p / 720p / 480p below the source;
//   • frame rate: original, or 30 when the source is faster; a wider list
//     behind "Advanced";
//   • audio copied; behind "Advanced", re-encoded to AAC at a chosen rate.
// The numbers come from DarkVid (videoCompressPlan); nothing here computes
// them.
// ─────────────────────────────────────────────────────────────────────────────

class CompressVideoScreen extends ConsumerStatefulWidget {
  const CompressVideoScreen({required this.assetId, super.key});
  final String assetId;

  @override
  ConsumerState<CompressVideoScreen> createState() =>
      _CompressVideoScreenState();
}

class _CompressVideoScreenState extends ConsumerState<CompressVideoScreen> {
  AssetEntity? _asset;
  String? _path;
  rust.VideoEncoders? _encoders;
  rust.VideoCompressOptions? _options;
  rust.VideoFacts? _facts;
  rust.VideoCompressPlan? _plan;
  Object? _error;

  rust.VideoCodec _codec = rust.VideoCodec.hevc;
  rust.VideoQuality _quality = rust.VideoQuality.medium;
  int _shortSide = 0; // 0 = original
  int _fps = 0; // 0 = original
  BigInt? _bitrate; // null = the quality's preset
  BigInt _audioBitrate = BigInt.zero; // 0 = copy the audio
  bool _advanced = false;
  int _planSeq = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final a =
          AssetEntityCache.get(widget.assetId) ??
          await AssetEntityCache.load(widget.assetId);
      final file = await a?.file;
      if (a == null || file == null) throw StateError('no file');
      if (!await DarkLibCore.ensureReady()) throw StateError('DarkLib');
      final enc = await VideoEncoderChannel.encoders();
      final facts = await rust.videoFacts(path: file.path);
      final opts = await rust.videoCompressOptions(
        path: file.path,
        encoders: enc,
      );
      if (!mounted) return;
      setState(() {
        _asset = a;
        _path = file.path;
        _encoders = enc;
        _facts = facts;
        _options = opts;
        _codec = opts.codecs.first;
      });
      await _replan();
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  rust.VideoCompressRequest get _request => rust.VideoCompressRequest(
    codec: _codec,
    shortSide: _shortSide,
    fps: _fps,
    videoBitrate: _bitrate ?? BigInt.zero,
    quality: _quality,
    audioBitrate: _audioBitrate,
  );

  Future<void> _replan() async {
    final path = _path, enc = _encoders;
    if (path == null || enc == null) return;
    final seq = ++_planSeq;
    try {
      final plan = await rust.videoCompressPlan(
        path: path,
        encoders: enc,
        request: _request,
      );
      if (mounted && seq == _planSeq) setState(() => _plan = plan);
    } catch (e) {
      if (mounted && seq == _planSeq) setState(() => _error = e);
    }
  }

  void _set(VoidCallback change) {
    HapticFeedback.selectionClick();
    setState(change);
    unawaited(_replan());
  }

  /// A quality button moves the slider to its preset (user decision).
  void _pickQuality(rust.VideoQuality q) => _set(() {
    _quality = q;
    _bitrate = null;
  });

  // Logarithmic slider between the plan's bounds.
  double _toSlider(rust.VideoCompressPlan p, BigInt b) {
    final lo = math.log(p.minBitrate.toDouble());
    final hi = math.log(p.maxBitrate.toDouble());
    if (hi <= lo) return 1;
    return ((math.log(b.toDouble()) - lo) / (hi - lo)).clamp(0, 1);
  }

  BigInt _fromSlider(rust.VideoCompressPlan p, double t) {
    final lo = math.log(p.minBitrate.toDouble());
    final hi = math.log(p.maxBitrate.toDouble());
    return BigInt.from(math.exp(lo + (hi - lo) * t).round());
  }

  void _compress() {
    HapticFeedback.lightImpact();
    final l = AppLocalizations.of(context);
    final plan = _plan;
    if (plan == null) return;
    final request = rust.VideoCompressRequest(
      codec: _codec,
      shortSide: _shortSide,
      fps: _fps,
      videoBitrate: plan.videoBitrate,
      quality: _quality,
      audioBitrate: _audioBitrate,
    );
    unawaited(
      ref
          .read(taskRunnerProvider.notifier)
          .enqueue(
            VideoCompressTask(assetId: widget.assetId, request: request),
          ),
    );
    HaynSnack.success(context, l.compressQueued(1));
    Navigator.of(context).pop();
  }

  static String _mbps(BigInt b) {
    final m = b.toDouble() / 1e6;
    return m >= 10
        ? '${m.toStringAsFixed(0)} Mbps'
        : '${m.toStringAsFixed(1)} Mbps';
  }

  static String _kbps(BigInt b) => '${b ~/ BigInt.from(1000)} kbps';

  static String _bytes(num b) {
    final mb = b / (1024 * 1024);
    if (mb >= 1024) return '${(mb / 1024).toStringAsFixed(2)} GB';
    return mb >= 10
        ? '${mb.toStringAsFixed(0)} MB'
        : '${mb.toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final opts = _options, plan = _plan, facts = _facts, asset = _asset;

    Widget body;
    if (_error != null) {
      body = HaynEmptyState(
        icon: Icons.videocam_off_outlined,
        title: l.videoCompressUnavailable,
        message: l.videoCompressUnavailableDesc,
      );
    } else if (opts == null || plan == null || facts == null || asset == null) {
      body = const Center(child: CircularProgressIndicator(strokeWidth: 2.4));
    } else {
      final sourceBytes =
          (facts.videoBitrate + facts.audioBitrate).toDouble() *
          facts.durationUs.toDouble() /
          8e6;
      final fpsChoices = <int>{
        ...opts.frameRates,
        if (_advanced) ...opts.advancedFrameRates,
      }.toList()..sort();
      body = ListView(
        padding: const EdgeInsets.all(AppSpacing.md),
        children: [
          // ── Estimated size ─────────────────────────────────────────────
          Center(
            child: Column(
              children: [
                Text(
                  '≈ ${_bytes(plan.estimatedBytes.toDouble())}',
                  style: theme.textTheme.headlineMedium?.copyWith(
                    color: hc.accent,
                    fontWeight: FontWeight.w800,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${l.compressEstimatedSize} · ${l.compressOriginalLabel} ${_bytes(sourceBytes)}',
                  style: theme.textTheme.labelSmall?.copyWith(color: hc.text2),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),

          if (opts.codecs.length > 1) ...[
            Text(l.compressFormat, style: theme.textTheme.bodyMedium),
            const SizedBox(height: AppSpacing.s2),
            HaynSegmentedPill<rust.VideoCodec>(
              value: _codec,
              onChanged: (c) => _set(() {
                _codec = c;
                _bitrate = null;
              }),
              items: [
                for (final c in opts.codecs)
                  HaynSegmentItem(
                    value: c,
                    label: c == rust.VideoCodec.hevc ? 'HEVC' : 'H.264',
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
          ],

          // ── Quality buttons + bit-rate slider ──────────────────────────
          Text(l.compressQuality, style: theme.textTheme.bodyMedium),
          const SizedBox(height: AppSpacing.s2),
          HaynSegmentedPill<rust.VideoQuality>(
            value: _quality,
            onChanged: _pickQuality,
            items: [
              HaynSegmentItem(
                value: rust.VideoQuality.high,
                label: l.videoQualityHigh,
              ),
              HaynSegmentItem(
                value: rust.VideoQuality.medium,
                label: l.videoQualityMedium,
              ),
              HaynSegmentItem(
                value: rust.VideoQuality.low,
                label: l.videoQualityLow,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          HaynValueSlider(
            label: l.videoBitrate,
            valueLabel: _mbps(plan.videoBitrate),
            value: _toSlider(plan, plan.videoBitrate),
            min: 0,
            max: 1,
            onChanged: (t) {
              setState(() => _bitrate = _fromSlider(plan, t));
              unawaited(_replan());
            },
          ),
          const SizedBox(height: AppSpacing.md),

          // ── Resolution ─────────────────────────────────────────────────
          Text(l.videoResolution, style: theme.textTheme.bodyMedium),
          const SizedBox(height: AppSpacing.s2),
          HaynSegmentedPill<int>(
            value: _shortSide,
            onChanged: (s) => _set(() {
              _shortSide = s;
              _bitrate = null;
            }),
            items: [
              HaynSegmentItem(value: 0, label: l.compressOriginalLabel),
              for (final s in opts.shortSides)
                HaynSegmentItem(value: s, label: '${s}p'),
            ],
          ),
          const SizedBox(height: AppSpacing.s1),
          Text(
            '${plan.width} × ${plan.height}',
            textAlign: TextAlign.center,
            style: theme.textTheme.labelSmall?.copyWith(
              color: hc.text2,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: AppSpacing.md),

          // ── Frame rate ─────────────────────────────────────────────────
          if (fpsChoices.isNotEmpty) ...[
            Text(l.videoFrameRate, style: theme.textTheme.bodyMedium),
            const SizedBox(height: AppSpacing.s2),
            HaynSegmentedPill<int>(
              value: fpsChoices.contains(_fps) ? _fps : 0,
              onChanged: (f) => _set(() {
                _fps = f;
                _bitrate = null;
              }),
              items: [
                HaynSegmentItem(
                  value: 0,
                  label: '${l.compressOriginalLabel} ${facts.fps.round()}',
                ),
                for (final f in fpsChoices)
                  HaynSegmentItem(value: f, label: '$f'),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
          ],

          if (_advanced && opts.audioBitrates.isNotEmpty) ...[
            Text(l.videoAudio, style: theme.textTheme.bodyMedium),
            const SizedBox(height: AppSpacing.s2),
            HaynSegmentedPill<BigInt>(
              value: _audioBitrate,
              onChanged: (b) => _set(() => _audioBitrate = b),
              items: [
                HaynSegmentItem(
                  value: BigInt.zero,
                  label: l.compressOriginalLabel,
                ),
                for (final b in opts.audioBitrates)
                  HaynSegmentItem(value: b, label: '${b ~/ BigInt.from(1000)}'),
              ],
            ),
            const SizedBox(height: AppSpacing.s1),
            Text(
              _audioBitrate == BigInt.zero
                  ? _kbps(facts.audioBitrate)
                  : 'AAC · ${_kbps(_audioBitrate)}',
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(color: hc.text2),
            ),
            const SizedBox(height: AppSpacing.md),
          ],

          if (opts.advancedFrameRates.isNotEmpty ||
              opts.audioBitrates.isNotEmpty)
            HaynToggleRow(
              label: l.compressModeAdvanced,
              value: _advanced,
              onChanged: (v) => setState(() => _advanced = v),
            ),
        ],
      );
    }

    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.toolCompressVideo,
        onDone: plan == null ? null : _compress,
        doneLabel: l.commonStart,
      ),
      body: body,
    );
  }
}
