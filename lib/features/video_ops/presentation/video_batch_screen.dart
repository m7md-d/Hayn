import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../animated/presentation/photo_picker.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../library/presentation/widgets/id_thumbnail.dart';
import '../../library/presentation/widgets/media_thumbnail.dart'
    show libraryBytesLabel;
import '../data/video_batch.dart';

// ─────────────────────────────────────────────────────────────────────────────
// VideoBatchScreen — several videos at once (VID-33). A tab per operation;
// in each, a tap marks the videos it applies to, and every video shows the
// operations chosen for it. «Start» runs all of them, one task per video.
// Compression keeps each video's size and frame rate: only the format and a
// quality are chosen, and each row shows what DarkVid expects.
// ─────────────────────────────────────────────────────────────────────────────

enum VideoBatchTool { compress, removeMusic, removeSound }

class VideoBatchScreen extends ConsumerStatefulWidget {
  const VideoBatchScreen({
    required this.assetIds,
    this.initialTool = VideoBatchTool.compress,
    super.key,
  });

  final List<String> assetIds;

  /// The tool the screen was opened from: its tab opens with every video.
  final VideoBatchTool initialTool;

  @override
  ConsumerState<VideoBatchScreen> createState() => _VideoBatchScreenState();
}

class _VideoBatchScreenState extends ConsumerState<VideoBatchScreen> {
  late final List<String> _ids = [...widget.assetIds];
  late VideoBatchTool _tab = widget.initialTool;
  late final _marks = <VideoBatchTool, Set<String>>{
    for (final tool in VideoBatchTool.values)
      tool: tool == widget.initialTool ? {..._ids} : <String>{},
  };
  rust.VideoCodec? _codec;
  var _quality = rust.VideoQuality.medium;

  final _estimates = <String, VideoBatchEstimate?>{};
  final _queued = <String>[];
  bool _estimating = false;

  @override
  void initState() {
    super.initState();
    _estimate(_ids);
  }

  /// Reads the videos one at a time, so the rows fill in without holding
  /// several videos open at once.
  void _estimate(Iterable<String> ids) {
    _queued.addAll(ids);
    if (_estimating) return;
    _estimating = true;
    unawaited(() async {
      final estimator = ref.read(videoBatchEstimatorProvider);
      while (_queued.isNotEmpty && mounted) {
        final id = _queued.removeAt(0);
        final estimate = await estimator.estimate(id);
        if (!mounted) return;
        setState(() {
          _estimates[id] = estimate;
          final codecs = estimate?.outcomes.keys;
          if (_codec == null && codecs != null && codecs.isNotEmpty) {
            _codec = codecs.contains(rust.VideoCodec.hevc)
                ? rust.VideoCodec.hevc
                : codecs.first;
          }
        });
      }
      _estimating = false;
    }());
  }

  bool _removesSound(String id) =>
      _marks[VideoBatchTool.removeSound]!.contains(id);

  /// A music choice under a removed sound waits there: it comes back if the
  /// sound is kept again.
  bool _removesMusic(String id) =>
      _marks[VideoBatchTool.removeMusic]!.contains(id) && !_removesSound(id);

  bool _compresses(String id) => _marks[VideoBatchTool.compress]!.contains(id);

  VideoBatchOutcome? _outcome(String id, [rust.VideoQuality? quality]) {
    final codec = _codec;
    final list = codec == null ? null : _estimates[id]?.outcomes[codec];
    if (list == null) return null;
    return list[videoBatchQualities.indexOf(quality ?? _quality)];
  }

  bool _hasWork(String id) =>
      _compresses(id) || _removesMusic(id) || _removesSound(id);

  bool _willCompress(String id) =>
      _compresses(id) && _outcome(id)?.alreadyCompressed != true;

  /// Bytes after the chosen work, or the source's when it is not compressed.
  int? _bytesAfter(String id, rust.VideoQuality quality) {
    final estimate = _estimates[id];
    if (estimate == null) return null;
    final outcome = _outcome(id, quality);
    if (!_compresses(id) || outcome == null || outcome.alreadyCompressed) {
      return estimate.bytes;
    }
    return outcome.bytes;
  }

  List<String> get _working => [
    for (final id in _ids)
      if (_hasWork(id)) id,
  ];

  /// Whether every video with work has been read, so totals are whole. One
  /// that could not be read is left out of them (AUD-40).
  bool get _estimated => _working.every(_estimates.containsKey);

  Iterable<String> get _read => _working.where((id) => _estimates[id] != null);

  /// Whether DarkVid planned every video being compressed. Without a
  /// hardware encoder (the simulator) it plans none, and no size is shown
  /// rather than the source's passed off as an estimate.
  bool get _sized =>
      _estimated &&
      _read.every((id) => !_compresses(id) || _outcome(id) != null);

  int _totalAfter(rust.VideoQuality quality) =>
      _working.fold(0, (sum, id) => sum + (_bytesAfter(id, quality) ?? 0));

  Duration get _eta {
    var pixels = 0.0;
    var musicSeconds = 0.0;
    var musicVideos = 0;
    var muted = 0;
    for (final id in _working) {
      final estimate = _estimates[id];
      if (estimate == null) continue;
      final seconds = estimate.duration.inMicroseconds / 1e6;
      final outcome = _outcome(id);
      if (_compresses(id) && outcome != null && !outcome.alreadyCompressed) {
        pixels += estimate.width * estimate.height * estimate.fps * seconds;
      }
      if (_removesMusic(id)) {
        musicSeconds += seconds;
        musicVideos++;
      }
      if (_removesSound(id)) muted++;
    }
    return VideoBatchWork(
      encodedPixels: pixels,
      musicSeconds: musicSeconds,
      musicVideos: musicVideos,
      mutedVideos: muted,
    ).estimate(defaultTargetPlatform);
  }

  void _toggle(String id) {
    HapticFeedback.selectionClick();
    setState(() {
      final marks = _marks[_tab]!;
      if (!marks.remove(id)) marks.add(id);
    });
  }

  void _remove(String id) {
    HapticFeedback.selectionClick();
    setState(() {
      _ids.remove(id);
      for (final marks in _marks.values) {
        marks.remove(id);
      }
    });
  }

  Future<void> _add() async {
    final l = AppLocalizations.of(context);
    final picked = await pickLibraryVideos(
      context,
      title: l.videoBatchAdd,
      existing: _ids.toSet(),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    final fresh = [
      for (final id in picked)
        if (!_ids.contains(id)) id,
    ];
    setState(() {
      _ids.addAll(fresh);
      _marks[_tab]!.addAll(fresh);
    });
    _estimate(fresh);
  }

  void _play(String id) {
    HapticFeedback.lightImpact();
    context.push('/asset/${Uri.encodeComponent(id)}?bare=video');
  }

  Future<void> _start() async {
    HapticFeedback.lightImpact();
    final codec = _codec;
    final choices = [
      for (final id in _ids)
        (
          assetId: id,
          // Unread videos are compressed all the same: the task plans them.
          compress: _willCompress(id)
              ? videoBatchRequest(codec ?? rust.VideoCodec.hevc, _quality)
              : null,
          sound: _removesSound(id)
              ? VideoSoundEdit.remove
              : _removesMusic(id)
              ? VideoSoundEdit.removeMusic
              : VideoSoundEdit.keep,
        ),
    ];
    final task = videoBatchTask(choices);
    if (task != null) {
      unawaited(ref.read(taskRunnerProvider.notifier).enqueue(task));
    }
    if (mounted) context.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final anyWork = _ids.any(
      (id) => _willCompress(id) || _removesMusic(id) || _removesSound(id),
    );
    return Scaffold(
      appBar: HaynDetailAppBar(
        titleWidget: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l.videoBatchTitle),
            Text(
              l.videoBatchCount(_ids.length),
              style: theme.textTheme.bodySmall?.copyWith(color: hc.text2),
            ),
          ],
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s4,
              AppSpacing.s1,
              AppSpacing.s4,
              AppSpacing.s3,
            ),
            child: _Tabs(
              value: _tab,
              counts: {
                VideoBatchTool.compress: _ids.where(_compresses).length,
                VideoBatchTool.removeMusic: _ids.where(_removesMusic).length,
                VideoBatchTool.removeSound: _ids.where(_removesSound).length,
              },
              onChanged: (tool) {
                HapticFeedback.selectionClick();
                setState(() => _tab = tool);
              },
            ),
          ),
          Expanded(
            // Lazy: a selection can hold hundreds of videos, and each estimate
            // and tap rebuilds what is shown (AUD-51).
            child: CustomScrollView(
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.s4,
                  ),
                  sliver: DecoratedSliver(
                    decoration: BoxDecoration(
                      color: hc.surface2,
                      borderRadius: BorderRadius.circular(AppRadius.lg),
                    ),
                    sliver: SliverList.builder(
                      itemCount: _ids.length + 1,
                      findChildIndexCallback: (key) {
                        final i = _ids.indexOf((key as ValueKey<String>).value);
                        return i < 0 ? null : i;
                      },
                      itemBuilder: (_, i) => i == _ids.length
                          ? _AddRow(label: l.videoBatchAdd, onTap: _add)
                          : _row(_ids[i]),
                    ),
                  ),
                ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.s4,
                    0,
                    AppSpacing.s4,
                    AppSpacing.s4,
                  ),
                  sliver: SliverList.list(
                    children: [
                      if (_tab == VideoBatchTool.compress) ...[
                        const SizedBox(height: AppSpacing.s4),
                        if (_codec != null && _codecs.length > 1) ...[
                          _Label(l.compressFormat),
                          Padding(
                            padding: const EdgeInsets.only(
                              bottom: AppSpacing.s4,
                            ),
                            child: HaynSegmentedPill<rust.VideoCodec>(
                              value: _codec!,
                              onChanged: (codec) =>
                                  setState(() => _codec = codec),
                              items: [
                                for (final codec in _codecs)
                                  HaynSegmentItem(
                                    value: codec,
                                    label: codec == rust.VideoCodec.hevc
                                        ? 'HEVC'
                                        : 'H.264',
                                  ),
                              ],
                            ),
                          ),
                        ],
                        _Label(l.compressQuality),
                        Row(
                          children: [
                            for (final (i, quality)
                                in videoBatchQualities.reversed.indexed) ...[
                              if (i > 0) const SizedBox(width: AppSpacing.s2),
                              Expanded(
                                child: _QualityButton(
                                  label: switch (quality) {
                                    rust.VideoQuality.low => l.videoQualityLow,
                                    rust.VideoQuality.medium =>
                                      l.videoQualityMedium,
                                    rust.VideoQuality.high =>
                                      l.videoQualityHigh,
                                  },
                                  estimate: _sized && _read.any(_compresses)
                                      ? '≈ ${libraryBytesLabel(_totalAfter(quality))}'
                                      : null,
                                  selected: quality == _quality,
                                  onTap: () {
                                    HapticFeedback.selectionClick();
                                    setState(() => _quality = quality);
                                  },
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          _Footer(
            summary: !anyWork || (_estimated && _read.isEmpty)
                ? null
                : !_estimated
                ? const _Pending()
                : _Summary(
                    // Sizes change only when something is compressed.
                    sized: _sized && _read.any(_compresses),
                    before: libraryBytesLabel(
                      _working.fold(
                        0,
                        (sum, id) => sum + (_estimates[id]?.bytes ?? 0),
                      ),
                    ),
                    after: libraryBytesLabel(_totalAfter(_quality)),
                    eta: _eta.inSeconds < 60
                        ? l.videoBatchEtaUnderMinute
                        : l.videoBatchEtaMinutes((_eta.inSeconds / 60).ceil()),
                  ),
            label: l.commonStart,
            onStart: anyWork ? _start : null,
          ),
        ],
      ),
    );
  }

  Widget _row(String id) => _VideoRow(
    key: ValueKey(id),
    id: id,
    estimate: _estimates[id],
    chosen: _marks[_tab]!.contains(id),
    // A music choice kept under a removed sound.
    covered:
        _tab == VideoBatchTool.removeMusic &&
        _marks[_tab]!.contains(id) &&
        _removesSound(id),
    compress: _compresses(id),
    removeMusic: _removesMusic(id),
    removeSound: _removesSound(id),
    outcome: _compresses(id) ? _outcome(id) : null,
    onToggle: () => _toggle(id),
    onPlay: () => _play(id),
    onRemove: () => _remove(id),
  );

  List<rust.VideoCodec> get _codecs => [
    for (final codec in rust.VideoCodec.values)
      if (_estimates.values.any((e) => e?.outcomes.containsKey(codec) ?? false))
        codec,
  ];
}

class _Tabs extends StatelessWidget {
  const _Tabs({
    required this.value,
    required this.counts,
    required this.onChanged,
  });

  final VideoBatchTool value;
  final Map<VideoBatchTool, int> counts;
  final ValueChanged<VideoBatchTool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(AppSpacing.s1),
      decoration: BoxDecoration(
        color: hc.surface2,
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: Row(
        children: [
          for (final tool in VideoBatchTool.values)
            Expanded(
              child: Semantics(
                selected: tool == value,
                button: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onChanged(tool),
                  child: AnimatedContainer(
                    duration: AppDuration.fast,
                    height: 40,
                    decoration: BoxDecoration(
                      color: tool == value ? hc.surface : Colors.transparent,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(
                            switch (tool) {
                              VideoBatchTool.compress => l.selectionCompress,
                              VideoBatchTool.removeMusic => l.toolSeparateMusic,
                              VideoBatchTool.removeSound => l.toolRemoveAudio,
                            },
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: tool == value ? null : hc.text2,
                              fontWeight: tool == value
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                            ),
                          ),
                        ),
                        if ((counts[tool] ?? 0) > 0) ...[
                          const SizedBox(width: AppSpacing.s1),
                          Container(
                            constraints: const BoxConstraints(minWidth: 18),
                            height: 18,
                            padding: const EdgeInsets.symmetric(horizontal: 5),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: tool == value ? hc.accent : hc.border,
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: Text(
                              '${counts[tool]}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: hc.onAccent,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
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
}

class _VideoRow extends StatelessWidget {
  const _VideoRow({
    required this.id,
    required this.estimate,
    required this.chosen,
    required this.covered,
    required this.compress,
    required this.removeMusic,
    required this.removeSound,
    required this.outcome,
    required this.onToggle,
    required this.onPlay,
    required this.onRemove,
    super.key,
  });

  final String id;
  final VideoBatchEstimate? estimate;
  final bool chosen;
  final bool covered;
  final bool compress;
  final bool removeMusic;
  final bool removeSound;
  final VideoBatchOutcome? outcome;
  final VoidCallback onToggle;
  final VoidCallback onPlay;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    final estimate = this.estimate;
    final asset = AssetEntityCache.get(id);
    final width = estimate?.width ?? asset?.orientatedWidth;
    final height = estimate?.height ?? asset?.orientatedHeight;
    final seconds =
        estimate?.duration.inSeconds ?? asset?.videoDuration.inSeconds ?? 0;
    final small = theme.textTheme.bodySmall?.copyWith(color: hc.text2);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: hc.border, width: AppHairline.thickness),
        ),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 4, 8),
        child: Row(
          children: [
            Semantics(
              button: true,
              label: l.stillPlayVideo,
              child: GestureDetector(
                onTap: onPlay,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: SizedBox.square(
                    dimension: 48,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        IdThumbnail(id: id),
                        const Center(
                          child: Icon(
                            Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 22,
                          ),
                        ),
                        PositionedDirectional(
                          bottom: 3,
                          end: 3,
                          child: HaynVideoDurationBadge(duration: seconds),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: Semantics(
                button: true,
                selected: chosen,
                child: InkWell(
                  onTap: onToggle,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 52),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.s3,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  children: [
                                    if (width != null && height != null)
                                      Text(
                                        '$width×$height',
                                        textDirection: TextDirection.ltr,
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(
                                              fontWeight: FontWeight.w500,
                                            ),
                                      ),
                                    if (compress)
                                      _OpMark(
                                        icon: Icons.compress_rounded,
                                        color: hc.accent,
                                      ),
                                    if (removeMusic)
                                      _OpMark(
                                        icon: Icons.music_off_rounded,
                                        color: hc.warningColor,
                                      ),
                                    if (removeSound)
                                      _OpMark(
                                        icon: Icons.volume_off_rounded,
                                        color: hc.dangerColor,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                if (estimate != null)
                                  Row(
                                    children: [
                                      Text(
                                        libraryBytesLabel(estimate.bytes),
                                        textDirection: TextDirection.ltr,
                                        style: small,
                                      ),
                                      if (outcome case final o?
                                          when !o.alreadyCompressed) ...[
                                        Icon(
                                          Directionality.of(context) ==
                                                  TextDirection.rtl
                                              ? Icons.arrow_back_rounded
                                              : Icons.arrow_forward_rounded,
                                          size: 12,
                                          color: hc.text3,
                                        ),
                                        Text(
                                          '≈ ${libraryBytesLabel(o.bytes)}',
                                          textDirection: TextDirection.ltr,
                                          style: small?.copyWith(
                                            color: hc.successColor,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                      if (outcome?.alreadyCompressed ??
                                          false) ...[
                                        const SizedBox(width: AppSpacing.s2),
                                        HaynTagChip(
                                          label: l.videoBatchAlreadyCompressed,
                                        ),
                                      ],
                                    ],
                                  ),
                              ],
                            ),
                          ),
                          _Check(chosen: chosen, covered: covered),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: l.taskRemove,
              onPressed: onRemove,
              icon: Icon(Icons.close_rounded, size: 18, color: hc.text3),
            ),
          ],
        ),
      ),
    );
  }
}

class _OpMark extends StatelessWidget {
  const _OpMark({required this.icon, required this.color});
  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsetsDirectional.only(start: 6),
    child: Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Icon(icon, size: 13, color: color),
    ),
  );
}

class _Check extends StatelessWidget {
  const _Check({required this.chosen, required this.covered});
  final bool chosen;
  final bool covered;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    return AnimatedContainer(
      duration: AppDuration.fast,
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: !chosen
            ? Colors.transparent
            : covered
            ? hc.border
            : hc.accent,
        border: chosen ? null : Border.all(color: hc.text3, width: 1.5),
      ),
      child: chosen
          ? Icon(Icons.check_rounded, size: 16, color: hc.onAccent)
          : null,
    );
  }
}

class _AddRow extends StatelessWidget {
  const _AddRow({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    return InkWell(
      onTap: onTap,
      child: SizedBox(
        height: 48,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.add_rounded, size: 18, color: hc.accent),
            const SizedBox(width: AppSpacing.s2),
            Text(
              label,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: hc.accent,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsetsDirectional.only(
      start: AppSpacing.s1,
      bottom: AppSpacing.s2,
    ),
    child: Text(
      text,
      style: Theme.of(
        context,
      ).textTheme.bodySmall?.copyWith(color: context.hc.text2),
    ),
  );
}

class _QualityButton extends StatelessWidget {
  const _QualityButton({
    required this.label,
    required this.estimate,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String? estimate;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: AppDuration.fast,
          height: 60,
          decoration: BoxDecoration(
            color: selected ? hc.accentSoft : hc.surface2,
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(
              color: selected ? hc.accent : Colors.transparent,
              width: 1.5,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                label,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: selected ? null : hc.text2,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (estimate != null)
                Text(
                  estimate!,
                  textDirection: TextDirection.ltr,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: selected ? hc.successColor : hc.text3,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Footer extends StatelessWidget {
  const _Footer({
    required this.summary,
    required this.label,
    required this.onStart,
  });

  final Widget? summary;
  final String label;
  final VoidCallback? onStart;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      border: Border(
        top: BorderSide(color: context.hc.border, width: AppHairline.thickness),
      ),
    ),
    child: SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.s4,
          AppSpacing.s3,
          AppSpacing.s4,
          AppSpacing.s3,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (summary != null) ...[
              summary!,
              const SizedBox(height: AppSpacing.s2),
            ],
            HaynPrimaryButton(label: label, onPressed: onStart, expanded: true),
          ],
        ),
      ),
    ),
  );
}

class _Summary extends StatelessWidget {
  const _Summary({
    required this.sized,
    required this.before,
    required this.after,
    required this.eta,
  });
  final bool sized;
  final String before;
  final String after;
  final String eta;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final style = Theme.of(
      context,
    ).textTheme.bodySmall?.copyWith(color: hc.text2);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (sized) ...[
          Text(
            before,
            textDirection: TextDirection.ltr,
            style: style?.copyWith(
              color: hc.text3,
              decoration: TextDecoration.lineThrough,
            ),
          ),
          const SizedBox(width: 6),
          Icon(
            Directionality.of(context) == TextDirection.rtl
                ? Icons.arrow_back_rounded
                : Icons.arrow_forward_rounded,
            size: 12,
            color: hc.text3,
          ),
          const SizedBox(width: 6),
          Text(
            '≈ $after',
            textDirection: TextDirection.ltr,
            style: style?.copyWith(
              color: hc.successColor,
              fontWeight: FontWeight.w600,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s2),
            child: Container(width: 1, height: 12, color: hc.border),
          ),
        ],
        Icon(Icons.schedule_rounded, size: 14, color: hc.text2),
        const SizedBox(width: 4),
        Text(eta, style: style),
      ],
    );
  }
}

class _Pending extends StatelessWidget {
  const _Pending();

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 16,
    child: Center(
      child: SizedBox.square(
        dimension: 12,
        child: CircularProgressIndicator(
          strokeWidth: 1.6,
          color: context.hc.text3,
        ),
      ),
    ),
  );
}
