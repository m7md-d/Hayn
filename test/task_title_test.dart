import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/tasks/presentation/tasks_screen.dart';
import 'package:hayn/features/video_ops/data/video_batch.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/presentation/video_failure_text.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;

void main() {
  final l = lookupAppLocalizations(const Locale('ar'));

  test('animation tasks are named after their source', () {
    final video = PhotoAnimationTask.fromVideo(
      sourceAssetId: 'video',
      stagedInput: File('clip.mov'),
      selection: const VideoSelection(),
      fps: 15,
      format: PhotoFormat.webp,
      maxEdge: 720,
      quality: 80,
    );
    final photos = PhotoAnimationTask(
      PhotoAnimation(frames: const [PhotoFrame('a'), PhotoFrame('b')]),
    );
    final recompress = PhotoAnimationTask.recompress(
      sourceAssetId: 'gif',
      format: PhotoFormat.webp,
      maxEdge: null,
      quality: 80,
    );
    expect(taskTitleFor(video, l), l.toolAnimateFromVideo);
    expect(taskTitleFor(photos, l), l.toolAnimateFromPhotos);
    expect(taskTitleFor(recompress, l), l.toolCompress);
    expect(video.itemCountLabel(l), l.taskVideoItemsCount(1));
    expect(photos.itemCountLabel(l), l.taskItemsCount(2));
  });

  test('batch video tasks are named and counted as videos (VID-33)', () {
    final music = MusicRemovalTask(
      input: const MusicRemovalInput.video(assetId: 'a'),
    );
    final job = VideoJobTask(
      assetId: 'a',
      compress: videoBatchRequest(rust.VideoCodec.hevc, rust.VideoQuality.low),
      sound: VideoSoundEdit.removeMusic,
    );
    expect(taskTitleFor(music, l), l.toolSeparateMusic);
    expect(taskTitleFor(job, l), l.toolCompress);
    expect(job.itemCountLabel(l), l.taskVideoItemsCount(1));
  });
}
