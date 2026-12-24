import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/data/library_access.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../library/presentation/widgets/id_thumbnail.dart';

Future<List<String>?> pickAnimationPhotos(
  BuildContext context, {
  Set<String> existing = const {},
}) => Navigator.of(context).push<List<String>>(
  MaterialPageRoute(
    builder: (_) => _PhotoPicker(existing: existing),
    fullscreenDialog: true,
  ),
);

/// The same picker over the library's videos (VID-33); [existing] are shown
/// chosen and cannot be picked again.
Future<List<String>?> pickLibraryVideos(
  BuildContext context, {
  required String title,
  Set<String> existing = const {},
}) => Navigator.of(context).push<List<String>>(
  MaterialPageRoute(
    builder: (_) =>
        _PhotoPicker(existing: existing, type: RequestType.video, title: title),
    fullscreenDialog: true,
  ),
);

class _PhotoPicker extends StatefulWidget {
  const _PhotoPicker({
    required this.existing,
    this.type = RequestType.image,
    this.title,
  });
  final Set<String> existing;
  final RequestType type;
  final String? title;
  @override
  State<_PhotoPicker> createState() => _PhotoPickerState();
}

class _PhotoPickerState extends State<_PhotoPicker> {
  final photos = <AssetEntity>[];
  final selected = <String>{};
  AssetPathEntity? album;
  bool busy = false, more = true, denied = false, failed = false;
  int page = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (busy || !more) return;
    setState(() {
      busy = true;
      failed = false;
    });
    try {
      if (album == null) {
        final permission = await requestLibraryAccess();
        if (!mounted) return;
        denied = !permission.hasAccess;
        if (denied) return;
        final paths = await PhotoManager.getAssetPathList(
          type: widget.type,
          onlyAll: true,
        );
        if (paths.isEmpty) {
          more = false;
          return;
        }
        album = paths.first;
      }
      final next = await album!.getAssetListPaged(page: page, size: 80);
      if (!mounted) return;
      page++;
      more = next.length == 80;
      for (final asset in next) {
        AssetEntityCache.put(asset.id, asset);
      }
      photos.addAll(next);
    } catch (_) {
      failed = true;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Scaffold(
      appBar: HaynModalAppBar(
        title: widget.title ?? l.photoChoose,
        doneLabel: '${l.commonDone} (${selected.length})',
        onDone: selected.isEmpty
            ? null
            : () => Navigator.pop(context, selected.toList()),
      ),
      body: SafeArea(
        child: denied
            ? Center(
                child: TextButton(
                  onPressed: () async {
                    await PhotoManager.openSetting();
                    if (mounted) await _load();
                  },
                  child: Text(l.libraryPermissionButton),
                ),
              )
            : failed
            ? Center(
                child: TextButton(onPressed: _load, child: Text(l.commonRetry)),
              )
            : photos.isEmpty
            ? Center(
                child: busy
                    ? const CircularProgressIndicator()
                    : Text(l.photoAlbumEmpty),
              )
            : GridView.builder(
                padding: const EdgeInsets.all(4),
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 128,
                  mainAxisSpacing: 3,
                  crossAxisSpacing: 3,
                ),
                itemCount: photos.length + (more ? 1 : 0),
                itemBuilder: (context, index) {
                  if (index == photos.length) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) _load();
                    });
                    return const Center(child: CircularProgressIndicator());
                  }
                  final id = photos[index].id;
                  final existing = widget.existing.contains(id);
                  final chosen = selected.contains(id);
                  return Semantics(
                    label: widget.type == RequestType.image
                        ? l.photoNumber(index + 1)
                        : null,
                    selected: existing || chosen,
                    button: true,
                    child: InkWell(
                      onTap: existing
                          ? null
                          : () => setState(() {
                              if (!selected.remove(id)) selected.add(id);
                            }),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          IdThumbnail(id: id),
                          if (existing || chosen)
                            ColoredBox(
                              color: Theme.of(
                                context,
                              ).colorScheme.scrim.withValues(alpha: .38),
                            ),
                          if (existing || chosen)
                            Align(
                              alignment: AlignmentDirectional.topEnd,
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: CircleAvatar(
                                  radius: 14,
                                  child: existing
                                      ? const Icon(Icons.check, size: 18)
                                      : Text(
                                          '${selected.toList().indexOf(id) + 1}',
                                        ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
      ),
    );
  }
}
