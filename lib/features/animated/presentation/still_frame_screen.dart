import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../settings/providers/preferences_providers.dart';
import '../data/export_still_frame_task.dart';
import '../data/still_frame_source.dart';
import 'photo_timing.dart';
import '../../video_ops/data/video_source.dart';

class StillFrameScreen extends ConsumerStatefulWidget {
  const StillFrameScreen({required this.assetId, super.key});
  final String assetId;

  @override
  ConsumerState<StillFrameScreen> createState() => _StillFrameScreenState();
}

class _StillFrameScreenState extends ConsumerState<StillFrameScreen> {
  static const _previewEdge = 720;
  StillFrameSource? _source;
  Uint8List? _preview;
  final _recent = <int, Uint8List>{};
  int _index = 0;
  int? _readyIndex;
  int? _videoRevision;
  bool _busy = false;
  bool _failed = false;
  bool _hdr = false;
  double _drag = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final asset = await AssetEntityCache.load(widget.assetId);
      if (asset == null) throw StillFrameFailure.source;
      final revision = asset.type == AssetType.video
          ? await VideoSource.revision(asset)
          : null;
      final source = await StillFrameSource.open(
        asset,
        previewEdge: _previewEdge,
        videoRevision: revision,
      );
      if (!mounted) {
        await source.close();
        return;
      }
      setState(() {
        _source = source;
        _videoRevision = revision;
      });
      await _read();
    } catch (error) {
      if (mounted)
        setState(() {
          _failed = true;
          _hdr = error is UnsupportedError;
        });
    }
  }

  void _select(int index) {
    final source = _source;
    if (source == null || index == _index || index < 0 || index >= source.count)
      return;
    setState(() {
      _index = index;
      _failed = false;
    });
    unawaited(_read());
  }

  Future<void> _read() async {
    final source = _source;
    if (source == null || _busy) return;
    _busy = true;
    final requested = _index;
    try {
      final bytes =
          _recent.remove(requested) ??
          await source.read(requested, previewEdge: _previewEdge);
      _recent[requested] = bytes;
      if (_recent.length > 6) _recent.remove(_recent.keys.first);
      if (mounted && _index == requested) {
        setState(() {
          _preview = bytes;
          _readyIndex = requested;
          _failed = false;
        });
      }
    } catch (_) {
      if (mounted && _index == requested) setState(() => _failed = true);
    } finally {
      _busy = false;
      if (!mounted) {
        await source.close();
      } else if (_index != requested) {
        await _read();
      }
    }
  }

  @override
  void dispose() {
    final source = _source;
    if (source != null) {
      unawaited(_busy ? source.cancel() : source.close());
    }
    super.dispose();
  }

  void _export({
    DefaultFormat format = DefaultFormat.png,
    int quality = 85,
    int? maxEdge,
  }) {
    final index = _readyIndex;
    if (index == null || index != _index) return;
    unawaited(
      ref
          .read(taskRunnerProvider.notifier)
          .enqueue(
            ExportStillFrameTask(
              sourceAssetId: widget.assetId,
              index: index,
              videoTimestampUs: _source!.times.isEmpty
                  ? null
                  : _source!.times[index],
              videoRevision: _videoRevision,
              format: format,
              quality: quality,
              maxEdge: maxEdge,
            ),
          ),
    );
    HaynSnack.success(
      context,
      AppLocalizations.of(context).framesSavingCount(1),
    );
    Navigator.pop(context);
  }

  Future<void> _customize() async {
    final l = AppLocalizations.of(context);
    final caps = ref.read(formatCapabilitiesProvider);
    var format = DefaultFormat.png;
    double quality = 85;
    var maxEdge = 0;
    final result =
        await showDialog<({DefaultFormat format, int quality, int maxEdge})>(
          context: context,
          builder: (_) => StatefulBuilder(
            builder: (context, update) => AlertDialog(
              title: Text(l.stillCustomize),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButtonFormField<DefaultFormat>(
                    initialValue: format,
                    decoration: InputDecoration(labelText: l.animatedFormat),
                    items: [
                      for (final item in [
                        DefaultFormat.png,
                        DefaultFormat.jpeg,
                        DefaultFormat.webp,
                        DefaultFormat.avif,
                        if (caps.supportsHeic) DefaultFormat.heic,
                      ])
                        DropdownMenuItem(
                          value: item,
                          child: Text(item.techName),
                        ),
                    ],
                    onChanged: (item) {
                      if (item != null) update(() => format = item);
                    },
                  ),
                  DropdownButtonFormField<int>(
                    initialValue: maxEdge,
                    decoration: InputDecoration(labelText: l.photoResolution),
                    items: [
                      DropdownMenuItem(
                        value: 0,
                        child: Text(l.stillOriginalSize),
                      ),
                      for (final edge in [480, 720, 1080, 2160])
                        DropdownMenuItem(value: edge, child: Text('$edge')),
                    ],
                    onChanged: (value) {
                      if (value != null) update(() => maxEdge = value);
                    },
                  ),
                  if (format != DefaultFormat.png)
                    HaynValueSlider(
                      label: l.compressQuality,
                      value: quality,
                      min: 1,
                      max: 100,
                      valueLabel: '${quality.round()}%',
                      onChanged: (q) => update(() => quality = q),
                    ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(l.commonCancel),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, (
                    format: format,
                    quality: quality.round(),
                    maxEdge: maxEdge,
                  )),
                  child: Text(l.commonExport),
                ),
              ],
            ),
          ),
        );
    if (mounted && result != null)
      _export(
        format: result.format,
        quality: result.quality,
        maxEdge: result.maxEdge == 0 ? null : result.maxEdge,
      );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final source = _source;
    final ready = _readyIndex == _index && !_failed;
    final times = source?.times;
    final time = times != null && times.isNotEmpty
        ? photoSeconds(context, (times[_index] / 1000).round())
        : null;
    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.stillExtract,
        onDone: ready ? _export : null,
        doneLabel: l.commonSave,
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Expanded(
                child: GestureDetector(
                  onHorizontalDragStart: (_) => _drag = 0,
                  onHorizontalDragUpdate: (event) => _drag += event.delta.dx,
                  onHorizontalDragEnd: (_) {
                    if (_drag.abs() > 20) {
                      final forward =
                          Directionality.of(context) == TextDirection.ltr
                          ? _drag < 0
                          : _drag > 0;
                      _select(_index + (forward ? 1 : -1));
                    }
                  },
                  child: ColoredBox(
                    color: context.hc.surfaceSunken,
                    child: Center(
                      child: _failed
                          ? Text(
                              _hdr
                                  ? l.stillHdrUnsupported
                                  : l.stillFrameReadFailed,
                            )
                          : _preview == null
                          ? const CircularProgressIndicator()
                          : Stack(
                              alignment: Alignment.center,
                              children: [
                                Image.memory(
                                  _preview!,
                                  fit: BoxFit.contain,
                                  gaplessPlayback: true,
                                ),
                                if (!ready) const CircularProgressIndicator(),
                              ],
                            ),
                    ),
                  ),
                ),
              ),
              if (source != null) ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(
                      tooltip: l.stillPrevious,
                      onPressed: _index > 0 ? () => _select(_index - 1) : null,
                      icon: const Icon(Icons.arrow_back_ios_new_rounded),
                    ),
                    Flexible(
                      child: Text(
                        [
                          l.stillFramePosition(_index + 1, source.count),
                          if (time != null) time,
                        ].join(' · '),
                        textAlign: TextAlign.center,
                      ),
                    ),
                    IconButton(
                      tooltip: l.stillNext,
                      onPressed: _index + 1 < source.count
                          ? () => _select(_index + 1)
                          : null,
                      icon: const Icon(Icons.arrow_forward_ios_rounded),
                    ),
                  ],
                ),
                Slider(
                  value: _index.toDouble(),
                  max: (source.count - 1).clamp(1, source.count).toDouble(),
                  onChanged: source.count > 1
                      ? (value) => _select(value.round())
                      : null,
                ),
                TextButton.icon(
                  onPressed: ready ? _customize : null,
                  icon: const Icon(Icons.tune_rounded),
                  label: Text(l.stillCustomize),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
