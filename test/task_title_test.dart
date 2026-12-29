import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/features/animated/data/export_still_frame_task.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/tasks/presentation/tasks_screen.dart';
import 'package:hayn/features/video_ops/data/remove_audio_task.dart';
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
    final batch = VideoBatchTask(
      choices: [
        for (final id in ['a', 'b'])
          (assetId: id, compress: null, sound: VideoSoundEdit.remove),
      ],
    );
    expect(taskTitleFor(batch, l), l.videoBatchTitle);
    expect(batch.itemCountLabel(l), l.taskVideoItemsCount(2));
  });

  test('every phase a task reports is shown in the user language (UI-46)', () {
    // The phases written in the source, so a new one cannot slip through.
    final phases = <String>{};
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      for (final m in RegExp(
        r"phase: '([^']+)'",
      ).allMatches(file.readAsStringSync())) {
        phases.add(m[1]!.contains(r'$') ? '3/10' : m[1]!);
      }
    }
    expect(phases, containsAll(['prepare', 'process', 'save', 'done']));
    final latin = RegExp('[A-Za-z]');
    for (final phase in phases) {
      expect(latin.hasMatch(taskPhaseLabel(phase, l)), isFalse, reason: phase);
    }
    expect(taskPhaseLabel('process', l), l.taskPhaseProcess);
    expect(taskPhaseLabel('save', l), l.taskPhaseSave);
    expect(taskPhaseLabel('3/10', l), l.taskPhaseItems(3, 10));
  });

  test('video tasks count videos (UI-24)', () {
    // As the batch screen says it (AUD-30).
    expect(l.taskVideoItemsCount(5), '5 فيديوهات');
    expect(l.taskVideoItemsCount(20), '20 فيديو');
    final video = l.taskVideoItemsCount(1);
    expect(RemoveAudioTask(assetId: 'a').itemCountLabel(l), video);
    expect(
      MusicRemovalTask(
        input: const MusicRemovalInput.video(assetId: 'a'),
      ).itemCountLabel(l),
      video,
    );
    final frames = [
      (index: 2, timestampUs: 2000),
      (index: 3, timestampUs: 3000),
    ];
    expect(
      ExportStillFrameTask(
        sourceAssetId: 'a',
        index: 1,
        videoTimestampUs: 1000,
        additionalFrames: frames,
      ).itemCountLabel(l),
      video,
      reason: 'three frames of one video',
    );
    expect(
      ExportStillFrameTask(sourceAssetId: 'gif', index: 1).itemCountLabel(l),
      l.taskItemsCount(1),
      reason: 'an animated photo',
    );
  });
}
