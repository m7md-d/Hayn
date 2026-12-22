import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../settings/providers/advanced_preferences.dart';
import '../data/photo_animation.dart';
import '../data/photo_animation_task.dart';
import '../data/photo_frame_render.dart';
import 'photo_picker.dart';
import 'photo_timing.dart';

class AnimateFromPhotosScreen extends ConsumerStatefulWidget {
  const AnimateFromPhotosScreen({required this.assetIds, super.key});
  final List<String> assetIds;
  @override
  ConsumerState<AnimateFromPhotosScreen> createState() => _EditorState();
}

class _EditorState extends ConsumerState<AnimateFromPhotosScreen> {
  late var frames = widget.assetIds
      .toSet()
      .map((id) => PhotoFrame(id))
      .toList();
  var format = PhotoFormat.webp;
  var duration = 500, edge = 720, index = 0;
  var aspect = (1, 1);
  var looping = true;
  Timer? timer;
  final thumbnails = <String, Future<({Uint8List bytes, Size size})?>>{};
  final rendered = <(PhotoFrame, int, int), Future<Uint8List?>>{};
  PhotoAnimation get plan => PhotoAnimation(
    frames: frames,
    format: format,
    defaultMs: duration,
    looping: looping,
    width: (edge * aspect.$1 / math.max(aspect.$1, aspect.$2)).round(),
    height: (edge * aspect.$2 / math.max(aspect.$1, aspect.$2)).round(),
  );

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  void update(VoidCallback action) {
    timer?.cancel();
    timer = null;
    setState(() {
      action();
      index = index.clamp(0, math.max(0, frames.length - 1));
    });
  }

  void play() {
    if (timer != null) {
      update(() {});
      return;
    }
    if (frames.length < 2) return;
    if (index == frames.length - 1) index = 0;
    final timeline = plan;
    void schedule() {
      timer = Timer(Duration(milliseconds: timeline.delays[index]), () {
        if (!mounted) return;
        if (index == frames.length - 1 && !looping) {
          update(() {});
          return;
        }
        setState(() => index = (index + 1) % frames.length);
        schedule();
      });
    }

    schedule();
    setState(() {});
  }

  Future<({Uint8List bytes, Size size})?> loadPhoto(String id) =>
      thumbnails[id] ??= (() async {
        final entity = await AssetEntityCache.load(id);
        if (entity == null) return null;
        final scale =
            480 /
            math.max(
              1,
              math.max(entity.orientatedWidth, entity.orientatedHeight),
            );
        final size = ThumbnailSize(
          math.max(1, (entity.orientatedWidth * scale).round()),
          math.max(1, (entity.orientatedHeight * scale).round()),
        );
        final bytes = await entity.thumbnailDataWithOption(
          defaultTargetPlatform == TargetPlatform.iOS
              ? ThumbnailOption.ios(
                  size: size,
                  format: ThumbnailFormat.png,
                  deliveryMode: DeliveryMode.highQualityFormat,
                )
              : ThumbnailOption(size: size, format: ThumbnailFormat.png),
        );
        if (bytes == null || bytes.isEmpty) return null;
        return (bytes: bytes, size: entity.orientatedSize);
      })();

  Future<Uint8List?> preview(PhotoFrame frame, PhotoAnimation plan) {
    final width = (plan.width * 480 / edge).round();
    final height = (plan.height * 480 / edge).round();
    return rendered[(frame, width, height)] ??= (() async {
      final photo = await loadPhoto(frame.id);
      if (photo == null) return null;
      return renderPhotoFrame(photo.bytes, frame, width, height);
    })();
  }

  Future<void> add() async {
    update(() {});
    final ids = await pickAnimationPhotos(
      context,
      existing: frames.map((f) => f.id).toSet(),
    );
    if (mounted && ids != null) {
      update(() => frames = [...frames, ...ids.map((id) => PhotoFrame(id))]);
    }
  }

  void editFrames() {
    update(() {});
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => PhotoTimingScreen(
          frames: frames,
          defaultMs: duration,
          format: format,
          loadPhoto: loadPhoto,
          canvasAspect: aspect.$1 / aspect.$2,
          onChange: (newFrames) => update(() => frames = newFrames),
        ),
      ),
    );
  }

  Future<void> exact() async {
    update(() {});
    final result = await editPhotoSeconds(
      context,
      plan.delay(const PhotoFrame('')),
      inherit: false,
      format: format,
    );
    if (mounted && result?.ms != null) update(() => duration = result!.ms!);
  }

  void export() {
    final task = PhotoAnimationTask(
      plan,
      smallAvif: ref.read(advancedSettingsProvider).smallAvif,
    );
    unawaited(ref.read(taskRunnerProvider.notifier).enqueue(task));
    final l = AppLocalizations.of(context);
    HaynSnack.success(context, l.animatedPhotosExportQueued);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final timeline = plan;
    if (thumbnails.length > 12) {
      thumbnails.remove(thumbnails.keys.first);
    }
    if (rendered.length > 12) rendered.remove(rendered.keys.first);
    final hasFrames = frames.isNotEmpty;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: HaynModalAppBar(
        title: l.toolAnimateFromPhotos,
        onDone: frames.length >= 2 ? export : null,
        doneLabel: l.commonExport,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: [
            Container(
              height: 205,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: context.hc.surfaceSunken,
                borderRadius: BorderRadius.circular(16),
              ),
              alignment: Alignment.center,
              child: hasFrames
                  ? AspectRatio(
                      aspectRatio: aspect.$1 / aspect.$2,
                      child: ColoredBox(
                        color: theme.colorScheme.scrim,
                        child: FutureBuilder<Uint8List?>(
                          key: ValueKey(frames[index].id),
                          future: preview(frames[index], timeline),
                          builder: (_, snap) {
                            if (snap.data case final data?) {
                              return Image.memory(data, fit: BoxFit.contain);
                            }
                            if (snap.connectionState == ConnectionState.done) {
                              return const Icon(
                                Icons.image_not_supported_outlined,
                              );
                            }
                            return const Center(
                              child: CircularProgressIndicator(),
                            );
                          },
                        ),
                      ),
                    )
                  : TextButton.icon(
                      onPressed: add,
                      icon: const Icon(Icons.add_photo_alternate_outlined),
                      label: Text(l.photoChoose),
                    ),
            ),
            if (hasFrames)
              Row(
                children: [
                  IconButton(
                    onPressed: frames.length >= 2 ? play : null,
                    tooltip: timer == null ? l.photoPlay : l.photoPause,
                    icon: Icon(
                      timer == null
                          ? Icons.play_arrow_rounded
                          : Icons.pause_rounded,
                    ),
                  ),
                  Expanded(
                    child: Text(l.photoPosition(index + 1, frames.length)),
                  ),
                  Text(
                    photoSeconds(context, timeline.totalMs),
                    style: theme.textTheme.titleMedium,
                  ),
                ],
              ),
            const SizedBox(height: 16),
            Text(l.photoHold, style: theme.textTheme.titleMedium),
            Wrap(
              spacing: 6,
              children: [
                for (final ms in [250, 500, 1000])
                  ChoiceChip(
                    label: Text(photoSeconds(context, ms)),
                    selected: duration == ms,
                    onSelected: (_) => update(() => duration = ms),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.edit_outlined, size: 16),
                  label: Text(
                    [250, 500, 1000].contains(duration)
                        ? l.photoCustom
                        : photoSeconds(
                            context,
                            timeline.delay(const PhotoFrame('')),
                          ),
                  ),
                  onPressed: exact,
                ),
              ],
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.reorder_rounded),
              title: Text(l.photoTiming),
              subtitle: Text(l.animatedFramesCount(frames.length)),
              trailing: const Icon(Icons.arrow_forward_ios_rounded, size: 16),
              onTap: editFrames,
            ),
            const Divider(),
            _Options(
              title: l.animatedFormat,
              children: [
                for (final item in PhotoFormat.values)
                  ChoiceChip(
                    label: Text(
                      item == PhotoFormat.webp
                          ? 'WebP'
                          : item.name.toUpperCase(),
                    ),
                    selected: item == format,
                    onSelected: (_) => update(() => format = item),
                  ),
              ],
            ),
            if (format == PhotoFormat.gif)
              Text(l.photoGifStep, style: theme.textTheme.bodySmall),
            _Options(
              title: l.photoCanvas,
              children: [
                for (final ratio in [(1, 1), (4, 3), (3, 4), (16, 9), (9, 16)])
                  ChoiceChip(
                    label: Text(
                      '${ratio.$1}:${ratio.$2}',
                      textDirection: TextDirection.ltr,
                    ),
                    selected: aspect == ratio,
                    onSelected: (_) => update(() => aspect = ratio),
                  ),
              ],
            ),
            _Options(
              title:
                  '${l.photoResolution} · ${timeline.width} × ${timeline.height}',
              children: [
                for (final size in [480, 720, 1080])
                  ChoiceChip(
                    label: Text('$size'),
                    selected: edge == size,
                    onSelected: (_) => update(() => edge = size),
                  ),
              ],
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(l.animatedLoop),
              value: looping,
              onChanged: (v) => update(() => looping = v),
            ),
            if (frames.length < 2) Text(l.animatedSelectAtLeast2),
          ],
        ),
      ),
    );
  }
}

class _Options extends StatelessWidget {
  const _Options({required this.title, required this.children});
  final String title;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        Wrap(spacing: 6, children: children),
      ],
    ),
  );
}
