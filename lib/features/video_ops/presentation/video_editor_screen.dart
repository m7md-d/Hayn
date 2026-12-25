import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/media_task.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../animated/data/image_sequence.dart';
import '../../animated/data/photo_animation.dart';
import '../../animated/data/photo_animation_task.dart';
import '../../image_ops/presentation/widgets/aspect_ratio_chips.dart';
import '../../image_ops/presentation/widgets/crop_canvas.dart';
import '../../library/presentation/widgets/asset_video_player.dart';
import '../../settings/providers/advanced_preferences.dart';
import '../../settings/providers/preferences_providers.dart';
import '../data/video_compress_task.dart';
import '../data/video_edit_task.dart';
import '../data/video_failure.dart';
import '../data/video_selection.dart';
import '../data/video_source.dart';
import 'video_failure_text.dart';
import 'widgets/video_compress_settings.dart';
import 'widgets/video_preparation_panel.dart';
import 'widgets/video_review_panel.dart';
import 'widgets/video_sample_picker.dart';
import 'widgets/video_trim_controls.dart';

/// The setting the editor opens on: crop opens the crop canvas, compress
/// turns compression on. Every setting stays on the one screen.
enum VideoEditorTool { trim, crop, compress, upscale }

class VideoEditorScreen extends ConsumerStatefulWidget {
  const VideoEditorScreen({
    required this.assetId,
    this.initialTool,
    this.animation = false,
    super.key,
  });

  final String assetId;
  final VideoEditorTool? initialTool;

  /// Exports the trimmed and cropped video as an animated image instead of
  /// a video. Compression gives way to the animation's format and size.
  final bool animation;

  @override
  ConsumerState<VideoEditorScreen> createState() => _VideoEditorScreenState();
}

class _VideoEditorScreenState extends ConsumerState<VideoEditorScreen> {
  AssetEntity? _asset;
  File? _file;

  /// The fragmented source re-wrapped once for every preview and export of
  /// this session, deleted when it closes (V3).
  NormalizedSource? _normalized;
  rust.VideoFacts? _facts;
  int? _revision;
  bool _canSave = false;
  VideoFailure? _failure;
  bool _downloading = false;

  /// The staged file's path; stays known while the file is handed to a task.
  String? _path;

  VideoTrim? _trim;
  Duration? _previewPosition;
  Rect? _crop;
  bool _cropping = false;
  CropAspectRatio _ratio = CropAspectRatio.free;
  Uint8List? _frame;
  bool _frameFailed = false;

  bool _compressing = false;
  bool _upscale = false;

  /// The settled compression request; null while it is planned or failed.
  rust.VideoCompressRequest? _compress;
  bool _replace = true;
  String? _reviewId;
  VideoTrim? _sampleRange;
  bool _reviewZoomed = false;

  // Animation output.
  static const _animationFps = [10, 15, 20, 25];
  static const _animationEdges = [360, 480, 720, 1080];
  PhotoFormat _format = PhotoFormat.webp;
  int _fps = 15;
  int? _edge;
  double _quality = 80;

  bool get _hasChanges =>
      _trim != null || _crop != null || _compressing || _upscaleActive;
  VideoSelection get _selection => VideoSelection(trim: _trim, crop: _crop);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load({bool download = false}) async {
    setState(() {
      _failure = null;
      _downloading = download;
    });
    File? staged;
    var stage = VideoFailure.missing;
    try {
      final asset = await AssetEntity.fromId(widget.assetId);
      if (asset == null) {
        final permission = await PhotoManager.getPermissionState(
          requestOption: const PermissionRequestOption(),
        );
        throw permission == PermissionState.authorized
            ? VideoFailure.missing
            : VideoFailure.access;
      }
      stage = VideoFailure.engineUnavailable;
      if (!await DarkLibCore.ensureReady()) throw stage;
      stage = VideoFailure.fileRead;
      final revision = await VideoSource.revision(asset);
      staged = await VideoSource.current(
        asset,
        revision: revision,
        allowDownload: download,
      );
      stage = VideoFailure.unsupportedFile;
      final facts = await rust.videoFacts(path: staged.path);
      if (facts.durationUs <= 0 || facts.width <= 0 || facts.height <= 0) {
        throw stage;
      }
      final canSave = revision != null && await VideoSource.canSave(asset);
      if (!mounted) return;
      setState(() {
        _asset = asset;
        _revision = revision;
        _file = staged;
        _path = staged!.path;
        _facts = facts;
        _canSave = canSave;
        unawaited(_normalized?.release());
        _normalized = facts.fragmented ? NormalizedSource() : null;
        if (widget.animation) _animationDefaults(facts);
      });
      staged = null;
      switch (widget.initialTool) {
        case VideoEditorTool.crop:
          _setCropping(true);
        case VideoEditorTool.compress:
          setState(() => _compressing = !widget.animation);
        case VideoEditorTool.upscale:
          setState(() => _upscale = !widget.animation);
        case VideoEditorTool.trim || null:
          break;
      }
    } catch (error) {
      final failure = VideoFailure.from(error, stage);
      failure.record(MediaOperation.read);
      if (mounted) setState(() => _failure = failure);
    } finally {
      await VideoSource.release(staged);
    }
  }

  /// Ten seconds at most, at no more frames than the source has, and no
  /// longer than 720 pixels to start with.
  void _animationDefaults(rust.VideoFacts facts) {
    const limit = Duration(seconds: 10);
    if (facts.durationUs > limit.inMicroseconds) {
      _trim = (start: Duration.zero, end: limit);
    }
    _fps = _animationFps.lastWhere(
      (fps) => fps <= facts.fps.round(),
      orElse: () => _animationFps.first,
    );
    _edge = math.max(facts.width, facts.height) > 720 ? 720 : null;
  }

  @override
  void dispose() {
    unawaited(VideoSource.release(_file));
    unawaited(_normalized?.release());
    super.dispose();
  }

  /// Shows the crop canvas in place of the player; the frame it crops is
  /// read once.
  Future<void> _setCropping(bool on) async {
    setState(() => _cropping = on);
    if (!on || _frame != null) return;
    final facts = _facts!;
    setState(() => _frameFailed = false);
    try {
      final data = await VideoSource.previewFrame(
        _asset!,
        path: _path!,
        width: facts.width,
        height: facts.height,
      );
      if (data == null || data.isEmpty) throw VideoFailure.preview;
      if (mounted) setState(() => _frame = data);
    } catch (error) {
      VideoFailure.from(
        error,
        VideoFailure.preview,
      ).record(MediaOperation.thumbnail);
      if (mounted) setState(() => _frameFailed = true);
    }
  }

  bool get _canShowUpscale {
    final facts = _facts;
    return facts != null &&
        showVideoUpscale(
          facts.width,
          facts.height,
          allowLarge: ref.read(largeVideoUpscaleProvider).valueOrNull ?? false,
        );
  }

  bool get _upscaleActive => _upscale && _canShowUpscale;

  bool get _canSaveHere => _canSave && !_compressing && !_upscaleActive;

  (int, int) _selectedSize(rust.VideoFacts facts) {
    final crop = _selection.cropPixels(facts);
    return (
      crop?.width.toInt() ?? facts.width,
      crop?.height.toInt() ?? facts.height,
    );
  }

  bool get _upscaleFits {
    final facts = _facts;
    if (facts == null) return false;
    final (width, height) = _selectedSize(facts);
    return canUpscaleVideo(width, height);
  }

  bool get _ready =>
      _file != null &&
      (widget.animation ||
          (_hasChanges &&
              (!_compressing || _compress != null) &&
              (!_upscaleActive || _upscaleFits)));

  bool get _needsReview =>
      !widget.animation && (_compressing || _upscaleActive);

  void _act() {
    if (widget.animation) {
      _exportAnimation();
    } else if (_needsReview) {
      _prepareReview();
    } else {
      _save(saveOriginal: _canSaveHere && _replace);
    }
  }

  Future<void> _chooseSample() async {
    final facts = _facts;
    final path = _path;
    if (facts == null || path == null || !_ready) return;
    final duration = Duration(microseconds: facts.durationUs);
    final sample = await pickVideoSample(
      context,
      path: path,
      duration: duration,
      bounds: _selection.timeRange(duration),
      initial: _sampleRange,
      frame: Duration(microseconds: facts.frameUs > 0 ? facts.frameUs : 40000),
    );
    if (mounted && sample != null) await _prepareReview(sample: sample);
  }

  Future<void> _prepareReview({VideoTrim? sample}) async {
    final input = _file;
    final compression = _compressing ? _compress : null;
    if (input == null || _reviewId != null || !_ready || !_needsReview) {
      return;
    }
    final task = _upscaleActive
        ? VideoCompressTask.upscale(
            assetId: widget.assetId,
            request: compression,
            photoModel: ref.read(advancedSettingsProvider).photoModelVideo,
            selection: _selection,
            sourceRevision: _revision,
            stagedInput: input,
            reviewBeforeSave: true,
            sample: sample,
            normalized: _normalized,
          )
        : VideoCompressTask(
            assetId: widget.assetId,
            request: compression!,
            selection: _selection,
            sourceRevision: _revision,
            stagedInput: input,
            reviewBeforeSave: true,
            sample: sample,
            normalized: _normalized,
          );
    _showReview(task);
    try {
      await enqueueVideoReview(ref.read(taskRunnerProvider.notifier), task);
    } catch (_) {
      if (!mounted) return;
      setState(() => _reviewId = null);
      HaynSnack.error(
        context,
        AppLocalizations.of(context).videoEditQueueFailed,
      );
    }
  }

  void _showReview(VideoCompressTask task) => setState(() {
    _reviewId = task.id;
    _sampleRange = task.sample ?? _sampleRange;
    _reviewZoomed = false;
  });

  Future<void> _save({required bool saveOriginal}) async {
    final input = _file;
    if (input == null || !_hasChanges || (saveOriginal && !_canSaveHere)) {
      return;
    }
    final l = AppLocalizations.of(context);
    final selection = _selection;
    // Past the editor's row limit, a trim without re-encoding cannot be made:
    // said before anything is queued (VID-48, the user's wording).
    final facts = _facts;
    var reencode = false;
    if (selection.crop == null &&
        facts != null &&
        !facts.losslessEdit &&
        !facts.losslessTooLong) {
      // A file the editor cannot rewrite: the user may trim it re-encoded
      // (VID-50, the user's decision).
      reencode = await showHaynConfirm(
        context: context,
        title: l.videoLosslessTooLong,
        message: '',
        confirmLabel: l.commonContinue,
        cancelLabel: l.commonClose,
      );
      if (!reencode || !mounted) return;
    } else if (selection.crop == null && facts != null && !facts.losslessEdit) {
      final d = Duration(microseconds: facts.durationUs);
      final clock = [
        '${d.inHours}',
        for (final part in [d.inMinutes % 60, d.inSeconds % 60])
          part.toString().padLeft(2, '0'),
      ].join(':');
      await showHaynNotice(
        context: context,
        title: l.videoLosslessTooLong,
        message: l.videoLosslessTooLongNote('\u2066$clock\u2069'),
        closeLabel: l.commonClose,
      );
      return;
    }
    final task = selection.crop == null && !reencode
        ? VideoEditTask(
            assetId: widget.assetId,
            trim: selection.trim!,
            saveOriginal: saveOriginal,
            sourceRevision: _revision,
            stagedInput: input,
          )
        : VideoCompressTask.crop(
            assetId: widget.assetId,
            selection: selection,
            saveOriginal: saveOriginal,
            sourceRevision: _revision,
            stagedInput: input,
            normalized: _normalized,
          );
    await _enqueue(task, input, l.videoEditQueued);
  }

  Future<void> _exportAnimation() async {
    final input = _file;
    if (input == null) return;
    final l = AppLocalizations.of(context);
    await _enqueue(
      PhotoAnimationTask.fromVideo(
        sourceAssetId: widget.assetId,
        stagedInput: input,
        selection: _selection,
        fps: _fps,
        format: _format,
        maxEdge: _edge,
        quality: _quality.round(),
        smallAvif: ref.read(advancedSettingsProvider).smallAvif,
      ),
      input,
      l.animatedExportQueued,
    );
  }

  /// Hands the staged file to [task]; it comes back here if queueing fails.
  Future<void> _enqueue(MediaTask task, File input, String queued) async {
    final l = AppLocalizations.of(context);
    setState(() => _file = null);
    try {
      await ref.read(taskRunnerProvider.notifier).enqueue(task);
    } catch (_) {
      if (!mounted) {
        await VideoSource.release(input);
        return;
      }
      setState(() => _file = input);
      HaynSnack.error(context, l.videoEditQueueFailed);
      return;
    }
    if (!mounted) return;
    HaynSnack.success(context, queued);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(largeVideoUpscaleProvider);
    final l = AppLocalizations.of(context);
    if (_reviewId case final id?) return _review(id, l);
    final asset = _asset;
    final facts = _facts;
    final failure = _failure;
    final actionLabel = widget.animation
        ? l.animatedExport
        : _needsReview
        ? l.videoReviewAction
        : l.commonSave;
    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: widget.animation ? l.toolAnimateFromVideo : l.videoEditorTitle,
        onDone: facts != null && _ready ? _act : null,
        doneLabel: actionLabel,
      ),
      body: failure != null
          ? HaynErrorState(
              title: l.videoOpenFailed,
              message: failure.message(l),
              retryLabel:
                  failure == VideoFailure.downloadRequired ||
                      failure == VideoFailure.downloadFailed
                  ? l.videoDownloadAction
                  : l.commonRetry,
              onRetry: () => _load(
                download:
                    failure == VideoFailure.downloadRequired ||
                    failure == VideoFailure.downloadFailed,
              ),
            )
          : asset == null || facts == null
          ? HaynLoadingState(message: _downloading ? l.videoDownloading : null)
          // As in image compression: the preview and the trim stay fixed at
          // the top; the settings and the save choice scroll below.
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md,
                    AppSpacing.s2,
                    AppSpacing.md,
                    0,
                  ),
                  child: AspectRatio(
                    aspectRatio: 4 / 3,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.lg),
                      child: ColoredBox(
                        color: Colors.black,
                        child: _cropping
                            ? _cropCanvas(facts)
                            : AssetVideoPlayer(
                                asset: asset,
                                path: _path,
                                crop: _crop,
                                start: _trim?.start ?? Duration.zero,
                                end:
                                    _trim?.end ??
                                    Duration(microseconds: facts.durationUs),
                                previewPosition: _previewPosition,
                              ),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md,
                    AppSpacing.s3,
                    AppSpacing.md,
                    AppSpacing.s2,
                  ),
                  child: _trimControls(facts),
                ),
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.fromLTRB(
                      AppSpacing.md,
                      AppSpacing.s2,
                      AppSpacing.md,
                      AppSpacing.lg + MediaQuery.paddingOf(context).bottom,
                    ),
                    children: [
                      if (_needsReview) ...[
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: TextButton.icon(
                            onPressed: _ready ? _chooseSample : null,
                            icon: const Icon(Icons.movie_outlined),
                            label: Text(l.videoReviewSample),
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s2),
                      ],
                      _cropSection(facts),
                      const SizedBox(height: AppSpacing.md),
                      if (widget.animation)
                        _animationOptions(facts)
                      else ...[
                        if (_canShowUpscale) ...[
                          _upscaleSection(facts),
                          const SizedBox(height: AppSpacing.md),
                        ],
                        ..._compressSection(asset, facts),
                      ],
                      if (!widget.animation && _canSaveHere) ...[
                        Padding(
                          padding: const EdgeInsets.only(top: AppSpacing.md),
                          child: HaynSegmentedPill<bool>(
                            value: _replace,
                            onChanged: (v) => setState(() => _replace = v),
                            items: [
                              HaynSegmentItem(
                                value: true,
                                label: l.cropSaveModeOriginal,
                              ),
                              HaynSegmentItem(
                                value: false,
                                label: l.cropSaveModeCopy,
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: AppSpacing.lg),
                      HaynPrimaryButton(
                        label: actionLabel,
                        icon: _needsReview
                            ? Icons.compare_rounded
                            : Icons.check_rounded,
                        onPressed: _ready ? _act : null,
                        size: HaynButtonSize.large,
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }

  Widget _review(String id, AppLocalizations l) {
    final state = ref.watch(
      taskRunnerProvider.select(
        (tasks) => tasks.where((s) => s.task.id == id).firstOrNull,
      ),
    );
    final task = state?.task;
    final running = state?.status == TaskStatus.running;
    return HaynScaffold(
      appBar: HaynModalAppBar(title: l.videoReviewAction),
      body: ListView(
        physics: _reviewZoomed ? const NeverScrollableScrollPhysics() : null,
        padding: EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.s2,
          AppSpacing.md,
          AppSpacing.lg + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          if (running && state != null && task is VideoCompressTask) ...[
            VideoPreparationPanel(key: ValueKey(id), task: task, state: state),
            const SizedBox(height: AppSpacing.s2),
            TextButton(
              onPressed: () => ref.read(taskRunnerProvider.notifier).cancel(id),
              child: Text(l.taskCancelButton),
            ),
          ] else ...[
            if (task is VideoCompressTask && task.review != null)
              VideoReviewPanel(
                key: ValueKey(id),
                task: task,
                onReviewQueued: _showReview,
                onZoomStateChanged: (zoomed) {
                  if (mounted) setState(() => _reviewZoomed = zoomed);
                },
              )
            else
              Text(
                state?.videoFailureMessage(l) ??
                    (state?.status == TaskStatus.cancelled
                        ? l.taskStatusCancelled
                        : l.videoPlaybackReadFailed),
              ),
            const SizedBox(height: AppSpacing.s2),
            TextButton(
              onPressed: () => setState(() {
                _reviewId = null;
                _reviewZoomed = false;
              }),
              child: Text(l.videoReviewEditSettings),
            ),
          ],
        ],
      ),
    );
  }

  Widget _trimControls(rust.VideoFacts facts) {
    double seconds(Duration d) =>
        d.inMicroseconds / Duration.microsecondsPerSecond;
    Duration at(double s) =>
        Duration(microseconds: (s * Duration.microsecondsPerSecond).round());
    final duration = Duration(microseconds: facts.durationUs);
    return VideoTrimControls(
      path: _path!,
      duration: seconds(duration),
      minimumLength: seconds(
        Duration(microseconds: facts.frameUs > 0 ? facts.frameUs : 40000),
      ),
      start: seconds(_trim?.start ?? Duration.zero),
      end: seconds(_trim?.end ?? duration),
      onChanged: (start, end, moved) => setState(() {
        final trim = (start: at(start), end: at(end));
        final next = trim.start == Duration.zero && trim.end == duration
            ? null
            : trim;
        if (_trim != next) _compress = null;
        _trim = next;
        _previewPosition = at(moved);
      }),
    );
  }

  Widget _cropCanvas(rust.VideoFacts facts) {
    final l = AppLocalizations.of(context);
    final frame = _frame;
    if (_frameFailed) {
      return HaynErrorState(
        title: l.toolCropVideo,
        message: l.videoPreviewFailed,
        retryLabel: l.commonRetry,
        onRetry: () => _setCropping(true),
      );
    }
    if (frame == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2.4));
    }
    return CropCanvas(
      imageBytes: frame,
      imageWidth: facts.width,
      imageHeight: facts.height,
      rotationQuarters: 0,
      flipH: false,
      flipV: false,
      aspectRatio: aspectRatioValue(
        _ratio,
        imageWidth: facts.width,
        imageHeight: facts.height,
        rotationQuarters: 0,
      ),
      initialFraction: _crop,
      onChange: (r) => setState(() {
        final next = r == VideoSelection.fullFrame ? null : r;
        if (_crop != next) _compress = null;
        _crop = next;
      }),
    );
  }

  Widget _cropSection(rust.VideoFacts facts) {
    final l = AppLocalizations.of(context);
    final crop = _crop;
    final pixels = crop == null
        ? Rect.fromLTWH(0, 0, facts.width.toDouble(), facts.height.toDouble())
        : VideoSelection.encoderCrop(crop, facts.width, facts.height);
    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          HaynListCell(
            leadingIcon: Icons.crop_rounded,
            label: l.toolCropVideo,
            value: '${pixels.width.toInt()} × ${pixels.height.toInt()}',
            onTap: () => _setCropping(!_cropping),
            trailing: crop != null
                ? IconButton(
                    tooltip: l.videoEditClear(l.toolCropVideo),
                    onPressed: () => setState(() {
                      _crop = null;
                      _compress = null;
                      _ratio = CropAspectRatio.free;
                      _cropping = false;
                    }),
                    icon: const Icon(Icons.close_rounded),
                  )
                : Icon(
                    _cropping
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                  ),
          ),
          if (_cropping)
            AspectRatioChips(
              value: _ratio,
              onChanged: (v) => setState(() => _ratio = v),
            ),
        ],
      ),
    );
  }

  Widget _upscaleSection(rust.VideoFacts facts) {
    final l = AppLocalizations.of(context);
    final (width, height) = _selectedSize(facts);
    void setUpscale(bool value) => setState(() {
      _upscale = value;
      _compress = null;
    });
    final hdr =
        facts.transfer == 16 || facts.transfer == 18 || facts.dolbyVision;
    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          HaynListCell(
            leadingIcon: Icons.high_quality_outlined,
            label: l.toolUpscaleVideo,
            onTap: () => setUpscale(!_upscale),
            trailing: Switch.adaptive(value: _upscale, onChanged: setUpscale),
          ),
          if (_upscale)
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(
                AppSpacing.md,
                0,
                AppSpacing.md,
                AppSpacing.md,
              ),
              child: Text(
                _upscaleFits
                    ? l.videoUpscaleDimensions(
                        '\u2066$width × $height\u2069',
                        '\u2066${width * 2} × ${height * 2}\u2069',
                        hdr ? l.videoUpscaleSdr : '',
                      )
                    : l.videoUpscaleLimit,
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _compressSection(AssetEntity asset, rust.VideoFacts facts) {
    final l = AppLocalizations.of(context);
    void setCompressing(bool value) => setState(() {
      _compressing = value;
      _compress = null;
    });
    return [
      _SectionCard(
        child: HaynListCell(
          leadingIcon: Icons.compress_rounded,
          label: l.toolCompressVideo,
          onTap: () => setCompressing(!_compressing),
          trailing: Switch.adaptive(
            value: _compressing,
            onChanged: setCompressing,
          ),
        ),
      ),
      if (_compressing) ...[
        const SizedBox(height: AppSpacing.md),
        VideoCompressSettings(
          asset: asset,
          path: _path!,
          facts: facts,
          selection: _selection,
          upscale: _upscaleActive,
          initialRequest: _compress,
          onChanged: (request) {
            if (mounted) setState(() => _compress = request);
          },
        ),
      ],
    ];
  }

  Widget _animationOptions(rust.VideoFacts facts) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final crop = _crop ?? VideoSelection.fullFrame;
    final source = Size(facts.width * crop.width, facts.height * crop.height);
    final output = fitAnimationSize(source, _edge);
    Widget chips(String title, List<Widget> children) => Padding(
      padding: const EdgeInsets.only(top: AppSpacing.s2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: theme.textTheme.titleSmall),
          Wrap(spacing: AppSpacing.s2, children: children),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        0,
        AppSpacing.md,
        AppSpacing.s2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          chips(l.animatedFormat, [
            for (final format in PhotoFormat.values)
              ChoiceChip(
                label: Text(
                  format == PhotoFormat.webp
                      ? 'WebP'
                      : format.name.toUpperCase(),
                ),
                selected: format == _format,
                onSelected: (_) => setState(() => _format = format),
              ),
          ]),
          chips(l.animatedFrameRate, [
            for (final fps in _animationFps)
              ChoiceChip(
                label: Text('$fps ${l.animatedFpsUnit}'),
                selected: fps == _fps,
                onSelected: (_) => setState(() => _fps = fps),
              ),
          ]),
          chips(
            '${l.photoResolution} · ${output.width.round()} × '
            '${output.height.round()}',
            [
              ChoiceChip(
                label: Text(l.stillOriginalSize),
                selected: _edge == null,
                onSelected: (_) => setState(() => _edge = null),
              ),
              for (final edge in _animationEdges)
                if (edge < source.longestSide)
                  ChoiceChip(
                    label: Text('$edge'),
                    selected: edge == _edge,
                    onSelected: (_) => setState(() => _edge = edge),
                  ),
            ],
          ),
          if (_format != PhotoFormat.gif)
            HaynValueSlider(
              value: _quality,
              min: 1,
              max: 100,
              label: l.compressQuality,
              valueLabel: '${_quality.round()}%',
              onChanged: (value) => setState(() => _quality = value),
            ),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: context.hc.surface,
    borderRadius: BorderRadius.circular(AppRadius.lg),
    clipBehavior: Clip.antiAlias,
    child: child,
  );
}
