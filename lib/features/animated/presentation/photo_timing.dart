import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../library/presentation/widgets/id_thumbnail.dart';
import '../data/photo_animation.dart';
import 'photo_picker.dart';
import 'photo_framing_screen.dart';
import 'package:flutter/services.dart';

String photoSeconds(BuildContext context, int ms) {
  final locale = Localizations.localeOf(context).toString();
  return AppLocalizations.of(
    context,
  ).photoSeconds(NumberFormat('0.###', locale).format(ms / 1000));
}

// A null dialog result is dismissal. A null duration in the result inherits
// the default; the two actions must remain distinguishable.
Future<({int? ms})?> editPhotoSeconds(
  BuildContext context,
  int ms, {
  required bool inherit,
  required PhotoFormat format,
}) => showDialog(
  context: context,
  builder: (_) => _SecondsDialog(ms: ms, inherit: inherit, format: format),
);

class _SecondsDialog extends StatefulWidget {
  const _SecondsDialog({
    required this.ms,
    required this.inherit,
    required this.format,
  });
  final int ms;
  final bool inherit;
  final PhotoFormat format;
  @override
  State<_SecondsDialog> createState() => _SecondsDialogState();
}

class _SecondsDialogState extends State<_SecondsDialog> {
  late final input = TextEditingController(
    text: NumberFormat('0.###', 'en').format(widget.ms / 1000),
  );
  late int? value = widget.ms;
  @override
  void initState() {
    super.initState();
    input.selection = TextSelection(
      baseOffset: 0,
      extentOffset: input.text.length,
    );
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final invalid =
        value == null || (widget.format == PhotoFormat.gif && value! % 10 != 0);
    return AlertDialog(
      scrollable: true,
      title: Text(l.photoSecondsField),
      content: TextField(
        autofocus: true,
        controller: input,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(
          errorText: invalid
              ? (value == null ? l.photoTimeRange : l.photoGifStep)
              : null,
          helperText: widget.format == PhotoFormat.gif ? l.photoGifStep : null,
          helperMaxLines: 2,
          errorMaxLines: 2,
        ),
        onChanged: (s) => setState(() => value = parsePhotoSeconds(s)),
        onSubmitted: (_) {
          if (!invalid) Navigator.pop(context, (ms: value));
        },
      ),
      actions: [
        if (widget.inherit)
          TextButton(
            onPressed: () => Navigator.pop(context, (ms: null)),
            child: Text(l.photoUseDefault),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.commonCancel),
        ),
        FilledButton(
          onPressed: invalid ? null : () => Navigator.pop(context, (ms: value)),
          child: Text(l.commonDone),
        ),
      ],
    );
  }
}

class PhotoTimingScreen extends StatefulWidget {
  const PhotoTimingScreen({
    super.key,
    required this.frames,
    required this.defaultMs,
    required this.format,
    required this.onChange,
    this.loadPhoto,
    this.canvasAspect = 1,
  });
  final List<PhotoFrame> frames;
  final int defaultMs;
  final PhotoFormat format;
  final ValueChanged<List<PhotoFrame>> onChange;
  final double canvasAspect;
  final Future<({Uint8List bytes, Size size})?> Function(String id)? loadPhoto;
  @override
  State<PhotoTimingScreen> createState() => _PhotoTimingScreenState();
}

class _PhotoTimingScreenState extends State<PhotoTimingScreen> {
  late final frames = List.of(widget.frames);
  void change(VoidCallback edit) {
    setState(edit);
    widget.onChange(List.of(frames));
  }

  Future<void> add() async {
    final ids = await pickAnimationPhotos(
      context,
      existing: frames.map((f) => f.id).toSet(),
    );
    if (mounted && ids != null) {
      change(() => frames.addAll(ids.map((id) => PhotoFrame(id))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final plan = PhotoAnimation(
      frames: frames,
      defaultMs: widget.defaultMs,
      format: widget.format,
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(l.photoTiming),
        actions: [
          IconButton(
            onPressed: add,
            icon: const Icon(Icons.add_photo_alternate_outlined),
            tooltip: l.photoAdd,
          ),
        ],
      ),
      body: SafeArea(
        child: ReorderableListView.builder(
          buildDefaultDragHandles: false,
          itemCount: frames.length,
          onReorderItem: (old, next) =>
              change(() => frames.insert(next, frames.removeAt(old))),
          itemBuilder: (context, i) {
            final frame = frames[i];
            return ListTile(
              key: ValueKey(frame.id),
              isThreeLine: false,
              leading: SizedBox.square(
                dimension: 48,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: IdThumbnail(id: frame.id),
                ),
              ),
              title: Text(l.photoNumber(i + 1)),
              subtitle: Text(
                frame.durationMs == null
                    ? l.photoDefaultValue(
                        photoSeconds(context, plan.delay(frame)),
                      )
                    : photoSeconds(context, plan.delay(frame)),
              ),
              onTap: () async {
                final result = await editPhotoSeconds(
                  context,
                  plan.delay(frame),
                  inherit: true,
                  format: widget.format,
                );
                if (mounted && result != null) {
                  change(() => frames[i] = frame.withDuration(result.ms));
                }
              },
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.loadPhoto case final load?)
                    IconButton(
                      tooltip: l.photoFraming,
                      icon: const Icon(Icons.crop_rounded),
                      onPressed: () async {
                        final photo = load(frame.id);
                        final framing = await Navigator.push<PhotoFraming>(
                          context,
                          MaterialPageRoute(
                            builder: (_) => PhotoFramingScreen(
                              photo: photo,
                              framing: frame.framing,
                              canvasAspect: widget.canvasAspect,
                            ),
                          ),
                        );
                        if (mounted && framing != null) {
                          change(() => frames[i] = frame.withFraming(framing));
                        }
                      },
                    ),
                  IconButton(
                    onPressed: () => change(() => frames.removeAt(i)),
                    icon: const Icon(Icons.remove_circle_outline),
                    tooltip: l.taskRemove,
                  ),
                  ReorderableDragStartListener(
                    index: i,
                    child: SizedBox.square(
                      dimension: 48,
                      child: Center(
                        child: Icon(
                          Icons.drag_handle,
                          semanticLabel: l.animatedReorderHint,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
