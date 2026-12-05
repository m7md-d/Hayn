import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../shared/widgets/widgets.dart';
import '../../../src/rust/api/video.dart' as rust;
import '../../library/presentation/widgets/asset_video_player.dart';
import '../data/video_compress_task.dart';
import '../data/video_edit_task.dart';
import '../data/video_failure.dart';
import '../data/video_selection.dart';
import '../data/video_source.dart';
import 'compress_video_screen.dart';
import 'crop_video_screen.dart';
import 'trim_video_screen.dart';
import 'video_failure_text.dart';

enum VideoEditorTool { trim, crop, compress }

class VideoEditorScreen extends ConsumerStatefulWidget {
  const VideoEditorScreen({required this.assetId, this.initialTool, super.key});

  final String assetId;
  final VideoEditorTool? initialTool;

  @override
  ConsumerState<VideoEditorScreen> createState() => _VideoEditorScreenState();
}

class _VideoEditorScreenState extends ConsumerState<VideoEditorScreen> {
  AssetEntity? _asset;
  File? _file;
  rust.VideoFacts? _facts;
  int? _revision;
  bool _canSave = false;
  VideoFailure? _failure;
  bool _downloading = false;

  VideoTrim? _trim;
  Rect? _crop;
  rust.VideoCompressRequest? _compress;

  bool get _hasChanges => _trim != null || _crop != null || _compress != null;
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
        _facts = facts;
        _canSave = canSave;
      });
      staged = null;
      final initialTool = widget.initialTool;
      if (initialTool != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_open(initialTool));
        });
      }
    } catch (error) {
      final failure = VideoFailure.from(error, stage);
      failure.record(MediaOperation.read);
      if (mounted) setState(() => _failure = failure);
    } finally {
      await VideoSource.release(staged);
    }
  }

  @override
  void dispose() {
    unawaited(VideoSource.release(_file));
    super.dispose();
  }

  Future<T?> _push<T>(Widget child) =>
      Navigator.of(context).push<T>(MaterialPageRoute(builder: (_) => child));

  Future<void> _open(VideoEditorTool tool) async {
    final asset = _asset!;
    final facts = _facts!;
    final path = _file!.path;
    switch (tool) {
      case VideoEditorTool.trim:
        final duration = Duration(microseconds: facts.durationUs);
        final trim = await _push<VideoTrim>(
          TrimVideoScreen(
            asset: asset,
            path: path,
            duration: duration,
            frameDuration: Duration(
              microseconds: facts.frameUs > 0 ? facts.frameUs : 40000,
            ),
            initialTrim: _trim,
            crop: _crop,
          ),
        );
        if (!mounted || trim == null) return;
        setState(
          () => _trim = trim.start == Duration.zero && trim.end == duration
              ? null
              : trim,
        );
      case VideoEditorTool.crop:
        final crop = await _push<Rect>(
          CropVideoScreen(
            asset: asset,
            path: path,
            width: facts.width,
            height: facts.height,
            initialCrop: _crop,
          ),
        );
        if (!mounted || crop == null) return;
        setState(() => _crop = crop == VideoSelection.fullFrame ? null : crop);
      case VideoEditorTool.compress:
        final request = await _push<rust.VideoCompressRequest>(
          CompressVideoScreen(
            asset: asset,
            path: path,
            facts: facts,
            selection: _selection,
            initialRequest: _compress,
          ),
        );
        if (!mounted || request == null) return;
        setState(() => _compress = request);
    }
  }

  bool get _canSaveHere => _canSave && _compress == null;

  Future<void> _save({required bool saveOriginal}) async {
    final input = _file;
    if (input == null || !_hasChanges || (saveOriginal && !_canSaveHere)) {
      return;
    }
    final l = AppLocalizations.of(context);
    final compression = _compress;
    final selection = _selection;
    final task = compression != null
        ? VideoCompressTask(
            assetId: widget.assetId,
            request: compression,
            selection: selection,
            sourceRevision: _revision,
            stagedInput: input,
          )
        : selection.crop == null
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
          );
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
    HaynSnack.success(context, l.videoEditQueued);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final asset = _asset;
    final facts = _facts;
    final failure = _failure;
    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: l.videoEditorTitle,
        actions: [
          if (facts != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: AppSpacing.s2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: _hasChanges && _file != null
                        ? () => _save(saveOriginal: _canSaveHere)
                        : null,
                    child: Text(
                      _canSaveHere ? l.commonSave : l.cropSaveModeCopy,
                    ),
                  ),
                  if (_canSaveHere)
                    PopupMenuButton<bool>(
                      tooltip: l.videoSaveOptions,
                      enabled: _hasChanges && _file != null,
                      position: PopupMenuPosition.under,
                      icon: const Icon(Icons.keyboard_arrow_down_rounded),
                      onSelected: (_) => _save(saveOriginal: false),
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: false,
                          child: Text(l.cropSaveModeCopy),
                        ),
                      ],
                    ),
                ],
              ),
            ),
        ],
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
          : Column(
              children: [
                Expanded(
                  child: ColoredBox(
                    color: Colors.black,
                    child: AssetVideoPlayer(
                      asset: asset,
                      path: _file?.path,
                      crop: _crop,
                      start: _trim?.start ?? Duration.zero,
                      end:
                          _trim?.end ??
                          Duration(microseconds: facts.durationUs),
                    ),
                  ),
                ),
                SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _tool(
                        VideoEditorTool.trim,
                        l.toolTrim,
                        Icons.content_cut_rounded,
                        active: _trim != null,
                        clear: () => setState(() => _trim = null),
                      ),
                      _tool(
                        VideoEditorTool.crop,
                        l.toolCropVideo,
                        Icons.crop_rounded,
                        active: _crop != null,
                        clear: () => setState(() => _crop = null),
                      ),
                      _tool(
                        VideoEditorTool.compress,
                        l.toolCompressVideo,
                        Icons.compress_rounded,
                        active: _compress != null,
                        clear: () => setState(() => _compress = null),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }

  Widget _tool(
    VideoEditorTool tool,
    String label,
    IconData icon, {
    required bool active,
    required VoidCallback clear,
  }) {
    return ListTile(
      leading: Icon(icon),
      selected: active,
      title: Text(label),
      trailing: active
          ? IconButton(
              tooltip: AppLocalizations.of(context).videoEditClear(label),
              onPressed: clear,
              icon: const Icon(Icons.close_rounded),
            )
          : const Icon(Icons.chevron_right_rounded),
      onTap: _file == null ? null : () => _open(tool),
    );
  }
}
