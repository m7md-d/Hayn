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
import '../../library/presentation/widgets/asset_video_player.dart';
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
  AssetEntity? _videoAsset;
  StillFrameSource? _source;
  Uint8List? _preview;
  final _selected = <int>{};
  final _thumbnails = <int, Future<Uint8List?>>{};
  Future<void> _decoding = Future.value();
  int _index = 0;
  int? _readyIndex;
  int? _videoRevision;
  bool _indexing = false;
  bool _showVideo = true;
  bool _failed = false;
  bool _hdr = false;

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
        deferVideoIndex: true,
      );
      if (!mounted) {
        await source.close();
        return;
      }
      setState(() {
        _source = source;
        _videoAsset = source.video == null ? null : asset;
        _indexing = _videoAsset != null;
        _videoRevision = revision;
      });
      if (source.video != null) {
        await source.indexVideo();
        if (!mounted) return;
        setState(() => _indexing = false);
      } else {
        await _readPreview(0);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _failed = true;
          _indexing = false;
          _hdr = error is UnsupportedError;
        });
      }
    }
  }

  void _select(int index) {
    setState(() {
      _index = index;
      _showVideo = false;
      if (!_selected.remove(index)) _selected.add(index);
    });
    unawaited(_readPreview(index));
  }

  Future<Uint8List?> _queueRead(int index, {required bool thumbnail}) {
    final source = _source;
    if (source == null) return Future.value(null);
    final read = _decoding.then((_) async {
      if (!mounted ||
          (thumbnail ? !_thumbnails.containsKey(index) : _index != index)) {
        return null;
      }
      try {
        return await source.read(
          index,
          previewEdge: thumbnail ? 160 : _previewEdge,
        );
      } catch (_) {
        return null;
      }
    });
    _decoding = read.then<void>((_) {});
    return read;
  }

  Future<Uint8List?> _thumbnail(int index) {
    final cached = _thumbnails.remove(index);
    final future = cached ?? _queueRead(index, thumbnail: true);
    _thumbnails[index] = future;
    if (_thumbnails.length > 28) _thumbnails.remove(_thumbnails.keys.first);
    return future;
  }

  Future<void> _readPreview(int index) async {
    if (_readyIndex == index) return;
    final bytes = await _queueRead(index, thumbnail: false);
    if (!mounted || _index != index) return;
    setState(() {
      _preview = bytes;
      _readyIndex = index;
    });
  }

  @override
  void dispose() {
    final source = _source;
    if (source != null) {
      unawaited(
        source
            .cancel()
            .whenComplete(() => _decoding)
            .whenComplete(source.close),
      );
    }
    super.dispose();
  }

  void _export({
    DefaultFormat format = DefaultFormat.png,
    int quality = 85,
    int? maxEdge,
  }) {
    if (_selected.isEmpty || _failed) return;
    final selected = _selected.toList()..sort();
    final times = _source!.times;
    int? timestamp(int index) => times.isEmpty ? null : times[index];
    unawaited(
      ref
          .read(taskRunnerProvider.notifier)
          .enqueue(
            ExportStillFrameTask(
              sourceAssetId: widget.assetId,
              index: selected.first,
              videoTimestampUs: timestamp(selected.first),
              additionalFrames: [
                for (final index in selected.skip(1))
                  (index: index, timestampUs: timestamp(index)),
              ],
              videoRevision: _videoRevision,
              format: format,
              quality: quality,
              maxEdge: maxEdge,
            ),
          ),
    );
    HaynSnack.success(
      context,
      AppLocalizations.of(context).framesSavingCount(selected.length),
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
                      semanticFormatter: (v) => '${v.round()}%',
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
    if (mounted && result != null) {
      _export(
        format: result.format,
        quality: result.quality,
        maxEdge: result.maxEdge == 0 ? null : result.maxEdge,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final source = _source;
    final hasSelection = _selected.isNotEmpty && !_failed;
    final times = source?.times;
    final time = times != null && times.isNotEmpty
        ? photoSeconds(context, (times[_index] / 1000).round())
        : null;
    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.stillExtract,
        onDone: hasSelection ? _export : null,
        doneLabel: hasSelection
            ? l.stillSaveCount(_selected.length)
            : l.commonSave,
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Expanded(child: _buildPreview(context, l)),
              if (_indexing) const LinearProgressIndicator(),
              if (_failed && _videoAsset != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    _hdr ? l.stillHdrUnsupported : l.stillFrameReadFailed,
                  ),
                ),
              if (source != null && source.count > 0 && !_failed) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    [
                      l.stillFramePosition(_index + 1, source.count),
                      if (time != null) time,
                    ].join(' · '),
                  ),
                ),
                SizedBox(
                  height: 58,
                  child: ListView.builder(
                    scrollDirection: Axis.horizontal,
                    itemCount: source.count,
                    itemExtent: 64,
                    scrollCacheExtent: const ScrollCacheExtent.pixels(128),
                    itemBuilder: (context, index) =>
                        _buildThumbnail(context, l, index, source.count),
                  ),
                ),
                TextButton.icon(
                  onPressed: hasSelection ? _customize : null,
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

  Widget _buildPreview(BuildContext context, AppLocalizations l) {
    final video = _videoAsset;
    final times = _source?.times ?? const [];
    return ColoredBox(
      color: context.hc.surfaceSunken,
      child: Stack(
        alignment: Alignment.center,
        fit: StackFit.expand,
        children: [
          if (_showVideo && video != null)
            AssetVideoPlayer(
              asset: video,
              path: _source!.video!.path,
              start: times.isEmpty
                  ? Duration.zero
                  : Duration(microseconds: times[_index]),
            )
          else if (_failed || (_readyIndex == _index && _preview == null))
            Center(
              child: Text(
                _hdr ? l.stillHdrUnsupported : l.stillFrameReadFailed,
              ),
            )
          else ...[
            if (_preview != null)
              Image.memory(
                _preview!,
                fit: BoxFit.contain,
                gaplessPlayback: true,
              ),
            if (_readyIndex != _index)
              const Center(child: CircularProgressIndicator()),
          ],
          if (!_showVideo && video != null)
            PositionedDirectional(
              top: 8,
              end: 8,
              child: IconButton.filledTonal(
                tooltip: l.stillPlayVideo,
                onPressed: () => setState(() => _showVideo = true),
                icon: const Icon(Icons.play_arrow_rounded),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildThumbnail(
    BuildContext context,
    AppLocalizations l,
    int index,
    int count,
  ) {
    final selected = _selected.contains(index);
    final hc = context.hc;
    return Semantics(
      button: true,
      selected: selected,
      label: l.stillFramePosition(index + 1, count),
      child: Padding(
        padding: const EdgeInsetsDirectional.only(end: 4),
        child: GestureDetector(
          key: ValueKey('still-image-$index'),
          onTap: () => _select(index),
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              border: Border.all(
                color: selected ? hc.accent : hc.border,
                width: selected ? 2 : 1,
              ),
              borderRadius: BorderRadius.circular(8),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(color: hc.surface),
                  FutureBuilder<Uint8List?>(
                    future: _thumbnail(index),
                    builder: (context, state) => state.data == null
                        ? const Icon(Icons.image_outlined, size: 18)
                        : Image.memory(
                            state.data!,
                            fit: BoxFit.cover,
                            cacheWidth: 144,
                          ),
                  ),
                  if (selected)
                    Align(
                      alignment: AlignmentDirectional.bottomEnd,
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(
                          Icons.check_circle,
                          color: hc.accent,
                          size: 18,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
