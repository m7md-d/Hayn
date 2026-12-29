import 'package:photo_manager/photo_manager.dart';

/// Asks for the photo library. On Android the places too: without them the
/// system blanks a photo's GPS as it is read, and an edit of the original
/// then erases it for good (AUD-01).
Future<PermissionState> requestLibraryAccess() =>
    PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        androidPermission: AndroidPermission(
          type: RequestType.common,
          mediaLocation: true,
        ),
      ),
    );
