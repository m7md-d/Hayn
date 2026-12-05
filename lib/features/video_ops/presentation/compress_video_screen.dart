import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show NumberFormat;
import 'package:photo_manager/photo_manager.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../shared/widgets/widgets.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../data/video_compress_task.dart';
import '../data/video_failure.dart';
import '../data/video_selection.dart';
import '../data/video_source.dart';
import 'video_failure_text.dart';

class CompressVideoScreen extends StatefulWidget {
  const CompressVideoScreen({
    required this.asset,
    required this.path,
    required this.facts,
    required this.selection,
    this.initialRequest,
    super.key,
  });

  final String path;
  final AssetEntity asset;
  final rust.VideoFacts facts;
  final VideoSelection selection;
  final rust.VideoCompressRequest? initialRequest;

  @override
  State<CompressVideoScreen> createState() => _CompressVideoScreenState();
}

class _CompressVideoScreenState extends State<CompressVideoScreen> {
  rust.VideoEncoders? _encoders;
  rust.VideoCompressOptions? _options;
  rust.VideoCompressPlan? _plan;
  VideoFailure? _error;
  bool _planning = true;

  rust.VideoCodec _codec = rust.VideoCodec.hevc;
  rust.VideoQuality _quality = rust.VideoQuality.medium;
  int _shortSide = 0;
  int _fps = 0;
  BigInt? _bitrate;
  BigInt _audioBitrate = BigInt.zero;
  bool _advanced = false;
  int _planSeq = 0;
  int? _sourceBytes;
  Timer? _bitrateUpdate;
  late final Future<Uint8List?> _preview;

  @override
  void initState() {
    super.initState();
    _preview = _loadPreview();
    unawaited(_load());
  }

  Future<Uint8List?> _loadPreview() async {
    try {
      return await VideoSource.previewFrame(
        widget.asset,
        path: widget.path,
        width: widget.facts.width,
        height: widget.facts.height,
      );
    } catch (_) {
      VideoFailure.preview.record(MediaOperation.display);
      return null;
    }
  }

  Future<void> _load() async {
    setState(() {
      _error = null;
      _planning = true;
    });
    try {
      final enc = await VideoEncoderChannel.encoders();
      if (!enc.avc && !enc.hevc) throw VideoFailure.noEncoder;
      final sourceBytes = await File(widget.path).length();
      final opts = await rust.videoCompressOptions(
        path: widget.path,
        encoders: enc,
        region: widget.selection.compressionRegion(widget.facts),
      );
      if (!mounted) return;
      final initial = widget.initialRequest;
      setState(() {
        _sourceBytes = sourceBytes;
        _encoders = enc;
        _options = opts;
        _codec = initial != null && opts.codecs.contains(initial.codec)
            ? initial.codec
            : opts.codecs.first;
        _quality = initial?.quality ?? _quality;
        _shortSide = opts.shortSides.contains(initial?.shortSide)
            ? initial!.shortSide
            : 0;
        _fps =
            opts.advancedFrameRates.contains(initial?.fps) ||
                opts.frameRates.contains(initial?.fps)
            ? initial!.fps
            : 0;
        _bitrate = initial != null && initial.videoBitrate > BigInt.zero
            ? initial.videoBitrate
            : null;
        _audioBitrate = opts.audioBitrates.contains(initial?.audioBitrate)
            ? initial!.audioBitrate
            : BigInt.zero;
        _advanced =
            _bitrate != null ||
            _audioBitrate > BigInt.zero ||
            _fps > 0 ||
            _codec != opts.codecs.first;
      });
      await _replan();
    } catch (error) {
      _showFailure(error);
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
    final enc = _encoders;
    if (enc == null) return;
    final seq = ++_planSeq;
    try {
      final plan = await rust.videoCompressPlan(
        path: widget.path,
        encoders: enc,
        request: _request,
        region: widget.selection.compressionRegion(widget.facts),
      );
      if (mounted && seq == _planSeq) {
        setState(() {
          _plan = plan;
          _planning = false;
        });
      }
    } catch (error) {
      if (seq == _planSeq) _showFailure(error);
    }
  }

  void _showFailure(Object error) {
    final failure = VideoFailure.from(error, VideoFailure.compressionSettings);
    failure.record(MediaOperation.probe);
    if (!mounted) return;
    setState(() {
      _error = failure;
      _planning = false;
    });
  }

  void _set(VoidCallback change, {bool defer = false}) {
    _bitrateUpdate?.cancel();
    _planSeq++;
    setState(() {
      change();
      _error = null;
      _planning = true;
    });
    if (defer) {
      _bitrateUpdate = Timer(const Duration(milliseconds: 140), _replan);
    } else {
      unawaited(_replan());
    }
  }

  @override
  void dispose() {
    _bitrateUpdate?.cancel();
    super.dispose();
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

  void _apply() {
    Navigator.of(context).pop(_request);
  }

  String _bitrateLabel(AppLocalizations l, BigInt bitrate) => l.taskVideoKbps(
    NumberFormat('#,##0', l.localeName).format(bitrate.toDouble() / 1000),
  );

  String _bytes(AppLocalizations l, int bytes) {
    final number = NumberFormat('#,##0.##', l.localeName);
    if (bytes < 1024) return '${number.format(bytes)} B';
    if (bytes < 1024 * 1024) return '${number.format(bytes / 1024)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${number.format(bytes / (1024 * 1024))} MB';
    }
    return '${number.format(bytes / (1024 * 1024 * 1024))} GB';
  }

  String _codecLabel(rust.VideoCodec codec) =>
      codec == rust.VideoCodec.avc ? 'H.264' : 'HEVC';

  Future<void> _choose<T>({
    required String label,
    required T value,
    required Map<T, String> choices,
    required ValueChanged<T> onChanged,
  }) async {
    final selected = await showHaynSheet<T>(
      context: context,
      builder: (sheet) => SafeArea(
        top: false,
        child: Material(
          type: MaterialType.transparency,
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: AppSpacing.s2),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                HaynSheetHeader(title: label),
                for (final entry in choices.entries)
                  ListTile(
                    selected: entry.key == value,
                    title: Text(entry.value),
                    trailing: entry.key == value
                        ? const Icon(Icons.check_rounded)
                        : null,
                    onTap: () => Navigator.of(sheet).pop(entry.key),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (mounted && selected != null && selected != value) {
      _set(() => onChanged(selected));
    }
  }

  Widget _choiceRow<T>({
    required String label,
    required T value,
    required Map<T, String> choices,
    required ValueChanged<T> onChanged,
  }) {
    final largeText = MediaQuery.textScalerOf(context).scale(16) > 21;
    return HaynListCell(
      label: label,
      value: largeText ? null : choices[value],
      description: largeText ? choices[value] : null,
      onTap: choices.length <= 1
          ? null
          : () => _choose(
              label: label,
              value: value,
              choices: choices,
              onChanged: onChanged,
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final options = _options;
    final plan = _plan;
    final error = _error;
    if (options == null || plan == null) {
      return HaynScaffold(
        appBar: HaynModalAppBar(title: l.videoCompressionSettings),
        body: error == null
            ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4))
            : HaynErrorState(
                icon: Icons.videocam_off_outlined,
                title: l.videoCompressUnavailable,
                message: error.message(l),
                retryLabel: l.commonRetry,
                onRetry: error == VideoFailure.noEncoder ? null : _load,
              ),
      );
    }

    final fpsChoices = options.advancedFrameRates.toSet()
      ..addAll(options.frameRates);
    final originalFps = NumberFormat(
      '0.##',
      l.localeName,
    ).format(widget.facts.fps);
    final bitrate = _planning
        ? (_bitrate ?? plan.videoBitrate)
        : plan.videoBitrate;
    final qualityLabels = {
      rust.VideoQuality.high: l.videoQualityHigh,
      rust.VideoQuality.medium: l.videoQualityMedium,
      rust.VideoQuality.low: l.videoQualityLow,
    };

    final estimate = _CompressionEstimate(
      preview: _preview,
      target: _bytes(l, plan.estimatedBytes.toInt()),
      source: _bytes(l, _sourceBytes!),
      resolution: '${plan.width} × ${plan.height}',
      codec: _codecLabel(_codec),
      fps: l.taskVideoFps(NumberFormat('0.##', l.localeName).format(plan.fps)),
      updating: _planning,
    );

    return HaynScaffold(
      appBar: HaynModalAppBar(title: l.videoCompressionSettings),
      bottomNavigationBar: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.s2,
          AppSpacing.md,
          AppSpacing.s2,
        ),
        child: HaynPrimaryButton(
          label: l.videoCompressionApply,
          onPressed: !_planning && error == null ? _apply : null,
        ),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          // On short screens or with large accessibility text, let the
          // summary scroll with the controls so every setting fits.
          final pinnedEstimate =
              constraints.maxHeight >= 430 &&
              MediaQuery.textScalerOf(context).scale(16) <= 24;
          final settings = ListView(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.s2,
              AppSpacing.md,
              AppSpacing.md,
            ),
            children: [
              if (!pinnedEstimate) ...[
                estimate,
                const SizedBox(height: AppSpacing.lg),
              ],
              Text(l.compressQuality, style: theme.textTheme.titleMedium),
              const SizedBox(height: AppSpacing.s2),
              Wrap(
                spacing: AppSpacing.s2,
                children: [
                  for (final choice in qualityLabels.entries)
                    ChoiceChip(
                      label: Text(choice.value),
                      selected: _bitrate == null && _quality == choice.key,
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                      onSelected: (_) => _pickQuality(choice.key),
                    ),
                ],
              ),
              const SizedBox(height: AppSpacing.s2),
              _SettingsCard(
                child: _choiceRow(
                  label: l.videoResolution,
                  value: _shortSide,
                  choices: {
                    0: l.videoCompressionKeep,
                    for (final side in options.shortSides) side: '${side}p',
                  },
                  onChanged: (side) => _shortSide = side,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              _SettingsCard(
                child: Column(
                  children: [
                    Semantics(
                      expanded: _advanced,
                      child: HaynListCell(
                        label: l.videoCompressionAdvanced,
                        description: _bitrate == null
                            ? null
                            : l.videoCompressionCustomBitrate,
                        onTap: () => setState(() => _advanced = !_advanced),
                        trailing: Icon(
                          _advanced
                              ? Icons.keyboard_arrow_up_rounded
                              : Icons.keyboard_arrow_down_rounded,
                        ),
                      ),
                    ),
                    if (_advanced) ...[
                      const Divider(height: 1),
                      _choiceRow(
                        label: l.videoEditorCodec,
                        value: _codec,
                        choices: {
                          for (final c in options.codecs) c: _codecLabel(c),
                        },
                        onChanged: (codec) => _codec = codec,
                      ),
                      if (fpsChoices.isNotEmpty)
                        _choiceRow(
                          label: l.videoFrameRate,
                          value: _fps,
                          choices: {
                            0: l.videoCompressionKeepWithValue(
                              l.taskVideoFps(originalFps),
                            ),
                            for (final f in fpsChoices.toList()..sort())
                              f: l.taskVideoFps('$f'),
                          },
                          onChanged: (fps) => _fps = fps,
                        ),
                      if (options.audioBitrates.isNotEmpty)
                        _choiceRow(
                          label: l.videoAudio,
                          value: _audioBitrate,
                          choices: {
                            BigInt.zero: l.videoCompressionKeep,
                            for (final b in options.audioBitrates)
                              b: 'AAC · ${_bitrateLabel(l, b)}',
                          },
                          onChanged: (audio) => _audioBitrate = audio,
                        ),
                      if (plan.maxBitrate > plan.minBitrate)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                            AppSpacing.md,
                            AppSpacing.s2,
                            AppSpacing.md,
                            AppSpacing.s2,
                          ),
                          child: HaynValueSlider(
                            label: l.videoBitrate,
                            valueLabel: _bitrateLabel(l, bitrate),
                            value: _toSlider(plan, bitrate),
                            min: 0,
                            max: 1,
                            onChanged: (t) => _set(
                              () => _bitrate = _fromSlider(plan, t),
                              defer: true,
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              if (error != null)
                HaynListCell(
                  label: l.commonRetry,
                  description: error.message(l),
                  onTap: () => _set(() {}),
                ),
            ],
          );
          if (!pinnedEstimate) return settings;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.md,
                  AppSpacing.s2,
                  AppSpacing.md,
                  AppSpacing.s2,
                ),
                child: estimate,
              ),
              Expanded(child: settings),
            ],
          );
        },
      ),
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: context.hc.surface,
    borderRadius: BorderRadius.circular(AppRadius.lg),
    clipBehavior: Clip.antiAlias,
    child: child,
  );
}

class _CompressionEstimate extends StatelessWidget {
  const _CompressionEstimate({
    required this.preview,
    required this.target,
    required this.source,
    required this.resolution,
    required this.codec,
    required this.fps,
    required this.updating,
  });

  final String target;
  final Future<Uint8List?> preview;
  final String source;
  final String resolution;
  final String codec;
  final String fps;
  final bool updating;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final hc = context.hc;
    return _SettingsCard(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: ColoredBox(
                    color: hc.surfaceSunken,
                    child: SizedBox(
                      width: 56,
                      height: 56,
                      child: FutureBuilder<Uint8List?>(
                        future: preview,
                        builder: (context, snapshot) {
                          final bytes = snapshot.data;
                          return bytes == null
                              ? Icon(Icons.movie_outlined, color: hc.text2)
                              : Image.memory(
                                  bytes,
                                  fit: BoxFit.contain,
                                  semanticLabel: l.videoCompressionPreview,
                                );
                        },
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.s3),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l.compressEstimatedSize,
                        style: theme.textTheme.bodyMedium,
                      ),
                      Text(
                        target,
                        textDirection: TextDirection.ltr,
                        style: theme.textTheme.headlineSmall?.copyWith(
                          color: hc.accent,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.s2),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        l.videoCompressionSourceSize,
                        style: theme.textTheme.bodyMedium,
                      ),
                      Text(
                        source,
                        textDirection: TextDirection.ltr,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: hc.text2,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.s2),
            Wrap(
              spacing: AppSpacing.s3,
              runSpacing: AppSpacing.s1,
              children: [
                Text(resolution, textDirection: TextDirection.ltr),
                Text(codec),
                Text(fps),
              ],
            ),
            const SizedBox(height: AppSpacing.s2),
            SizedBox(
              height: 2,
              child: updating ? const LinearProgressIndicator() : null,
            ),
          ],
        ),
      ),
    );
  }
}
