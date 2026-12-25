// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get appName => 'Hayn';

  @override
  String get commonCancel => 'Cancel';

  @override
  String get commonDone => 'Done';

  @override
  String get commonContinue => 'Continue';

  @override
  String get commonRetry => 'Retry';

  @override
  String get commonClose => 'Close';

  @override
  String get commonDelete => 'Delete';

  @override
  String get commonSave => 'Save';

  @override
  String get commonExport => 'Export';

  @override
  String get commonStart => 'Start';

  @override
  String get tabLibrary => 'Library';

  @override
  String get tabTasks => 'Tasks';

  @override
  String get tabSettings => 'Settings';

  @override
  String get libraryTitle => 'Library';

  @override
  String get filterAll => 'All';

  @override
  String get filterPhotos => 'Photos';

  @override
  String get filterVideos => 'Videos';

  @override
  String get libraryRecents => 'Recents';

  @override
  String get libraryAlbumsTitle => 'Albums';

  @override
  String get librarySearchAlbums => 'Search albums';

  @override
  String get librarySelectAll => 'Select all';

  @override
  String get librarySelectMode => 'Select';

  @override
  String get librarySelectionClearAll => 'Clear all';

  @override
  String get libraryPermissionTitle => 'Photo access not granted';

  @override
  String get libraryPermissionMessage =>
      'Grant access to browse and process your photos and videos.';

  @override
  String get libraryPermissionButton => 'Grant access';

  @override
  String get libraryEmptyTitle => 'No media found';

  @override
  String get libraryEmptyMessage =>
      'There are no photos or videos in your library.';

  @override
  String librarySelectedCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count selected',
      one: '1 selected',
    );
    return '$_temp0';
  }

  @override
  String get librarySortAndFilter => 'Sort & filter';

  @override
  String get librarySortBy => 'Sort by';

  @override
  String get librarySortNewest => 'Newest first';

  @override
  String get librarySortOldest => 'Oldest first';

  @override
  String get librarySortLargest => 'Largest first';

  @override
  String get librarySortSmallest => 'Smallest first';

  @override
  String get libraryFilterBySize => 'Size';

  @override
  String get libraryFilterAnySize => 'Any size';

  @override
  String get libraryFilterSmall => 'Under 1 MB';

  @override
  String get libraryFilterMedium => '1 – 10 MB';

  @override
  String get libraryFilterLarge => 'Over 10 MB';

  @override
  String get libraryFilterByFormat => 'Format';

  @override
  String get libraryFilterAnyFormat => 'Any format';

  @override
  String get libraryApplyFilters => 'Apply';

  @override
  String get libraryClearFilters => 'Clear';

  @override
  String get selectionCompress => 'Compress';

  @override
  String get selectionConvert => 'Convert';

  @override
  String get selectionInfo => 'Info';

  @override
  String get selectionStripMetadata => 'Clean data';

  @override
  String get selectionSurgical => 'Surgical';

  @override
  String get selectionMore => 'More';

  @override
  String get selectionDelete => 'Delete';

  @override
  String get selectionCancel => 'Cancel';

  @override
  String get toolsSearch => 'Search tools';

  @override
  String get toolsComingSoon => 'Coming soon';

  @override
  String get toolsCompressGroup => 'Compress & convert';

  @override
  String get toolsEditGroup => 'Edit & cut';

  @override
  String get toolsAudioGroup => 'Audio';

  @override
  String get toolsAnimatedGroup => 'Animated & frames';

  @override
  String get toolsPrivacyGroup => 'Privacy & cleanup';

  @override
  String get toolCompressMedia => 'Compress media';

  @override
  String get toolCompressMediaDesc => 'Image, video, audio — any format';

  @override
  String get toolCompress => 'Compress';

  @override
  String get toolCompressDesc => 'Reduce file size';

  @override
  String get toolCrop => 'Crop';

  @override
  String get toolCropDesc => 'Crop & rotate';

  @override
  String get toolStripMetadata => 'Clean image data';

  @override
  String get toolStripDesc => 'Remove camera info & location';

  @override
  String get toolSurgicalReplace => 'Surgical replace';

  @override
  String get toolSurgicalDesc => 'Replace originals safely';

  @override
  String get toolTrim => 'Trim';

  @override
  String get toolTrimDesc => 'Lossless or smart cut';

  @override
  String get toolCropVideo => 'Crop';

  @override
  String get toolCropVideoDesc => 'Trim edges';

  @override
  String get toolCompressVideo => 'Compress';

  @override
  String get toolCompressVideoDesc => 'Reduce video size';

  @override
  String get toolRemoveAudio => 'Remove sound';

  @override
  String get removeAudioConfirmMessage =>
      'The video will be saved without sound.';

  @override
  String get removeAudioConfirmAction => 'Save without sound';

  @override
  String get videoMute => 'Mute';

  @override
  String get videoUnmute => 'Unmute';

  @override
  String get playbackPlay => 'Play';

  @override
  String get playbackPause => 'Pause';

  @override
  String get playbackPosition => 'Current position';

  @override
  String get trashPreview => 'Preview';

  @override
  String get toolSeparateMusic => 'Remove music';

  @override
  String get toolSeparateDesc => 'Remove music, keep voices';

  @override
  String get toolAnimateFromVideo => 'Video → animated';

  @override
  String get toolAnimateFromVideoDesc => 'Loop a clip as GIF / WebP';

  @override
  String get toolAnimateFromPhotos => 'Photos → animated';

  @override
  String get toolAnimateFromPhotosDesc => 'Stitch frames into a loop';

  @override
  String get tasksTitle => 'Tasks';

  @override
  String get tasksEmptyTitle => 'No active tasks';

  @override
  String get tasksEmptyMessage => 'Start a task from the Library or Tools.';

  @override
  String get tasksFilterAll => 'All';

  @override
  String get tasksFilterRunning => 'Running';

  @override
  String get tasksFilterDone => 'Done';

  @override
  String get tasksFilterFailed => 'Failed';

  @override
  String get tasksClearCompleted => 'Clear history';

  @override
  String get tasksClearAll => 'Clear All';

  @override
  String get discardChanges => 'Discard Changes';

  @override
  String get discardChangesMessage => 'Any unsaved changes will be lost.';

  @override
  String get taskCancelButton => 'Cancel';

  @override
  String get taskRetryButton => 'Retry';

  @override
  String get taskPauseButton => 'Pause';

  @override
  String get taskResumeButton => 'Resume';

  @override
  String get taskStatusPaused => 'Paused';

  @override
  String get taskPausedNoSpace => 'Paused: not enough space';

  @override
  String get taskEmptyRecentlyDeleted => 'Empty Recently Deleted in Photos';

  @override
  String taskNotFound(int count) {
    return '$count not found';
  }

  @override
  String get taskViewOutputButton => 'View';

  @override
  String taskItemsCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count images',
      one: '1 image',
    );
    return '$_temp0';
  }

  @override
  String get taskOpenError => 'Couldn\'t open the result';

  @override
  String get taskRemove => 'Remove';

  @override
  String get taskTimeTaken => 'Time taken';

  @override
  String get taskQueuedLabel => 'Queued';

  @override
  String get taskOutputDeleted => 'The result is no longer on the device';

  @override
  String get timeJustNow => 'just now';

  @override
  String timeMinutesAgo(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count min ago',
      one: '1 min ago',
    );
    return '$_temp0';
  }

  @override
  String timeHoursAgo(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count hr ago',
      one: '1 hr ago',
    );
    return '$_temp0';
  }

  @override
  String timeDaysAgo(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count days ago',
      one: '1 day ago',
    );
    return '$_temp0';
  }

  @override
  String elapsedSeconds(String seconds) {
    return '${seconds}s';
  }

  @override
  String elapsedMinutes(String minutes, String seconds) {
    return '${minutes}m ${seconds}s';
  }

  @override
  String elapsedHours(String hours, String minutes) {
    return '${hours}h ${minutes}m';
  }

  @override
  String get taskDoneLabel => 'Done';

  @override
  String get taskStatusPending => 'Pending';

  @override
  String get taskStatusRunning => 'Running';

  @override
  String get taskStatusCompleted => 'Done';

  @override
  String get taskStatusCancelled => 'Cancelled';

  @override
  String get taskStatusFailed => 'Failed';

  @override
  String get taskRemaining => 'remaining';

  @override
  String get taskPhasePrepare => 'Preparing';

  @override
  String get taskPhaseProcess => 'Processing';

  @override
  String get taskPhaseVerify => 'Checking';

  @override
  String get taskPhaseSave => 'Saving';

  @override
  String get taskPhaseDone => 'Done';

  @override
  String taskPhaseItems(int done, int total) {
    return '$done of $total';
  }

  @override
  String taskProgressLabel(String phase, int percent) {
    return '$phase — $percent%';
  }

  @override
  String taskSavedBytes(String bytes) {
    return 'Saved $bytes';
  }

  @override
  String get settingsTitle => 'Settings';

  @override
  String get settingsSectionAppearance => 'Appearance';

  @override
  String get settingsSectionLanguage => 'Language & region';

  @override
  String get settingsSectionDefaults => 'Defaults';

  @override
  String get settingsSectionSafety => 'Safety';

  @override
  String get settingsSectionAdvanced => 'Advanced settings';

  @override
  String get advancedToolbar => 'Toolbar';

  @override
  String advancedToolbarHint(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Tools and their order for each kind · $count cells',
    );
    return '$_temp0';
  }

  @override
  String get advancedSectionPhotos => 'Photos';

  @override
  String get advancedLowQuality => 'Quality down to 1%';

  @override
  String get advancedLowQualityHint => 'The default minimum is 30%';

  @override
  String get advancedSmallDimensions => 'Dimensions down to 1%';

  @override
  String get advancedSmallDimensionsHint => 'The default minimum is 10%';

  @override
  String get advancedLargeUpscale => 'Upscale large photos';

  @override
  String get advancedLargeUpscaleHint =>
      'Photos above 24 megapixels take longer.';

  @override
  String get advancedSmallAvif => 'Animated AVIF compression strength';

  @override
  String advancedSmallAvifHint(String time, String size) {
    return 'Example, 20 frames at 720p: $time s, $size';
  }

  @override
  String get advancedAvifDefault => 'default';

  @override
  String get advancedAvifFastest => 'fastest';

  @override
  String get advancedAvifStrongest => 'strongest';

  @override
  String get advancedSectionVideo => 'Video';

  @override
  String get advancedPhotoModelVideo => 'Upscale videos with the photo model';

  @override
  String get advancedPhotoModelVideoCost => '6 to 15 times slower';

  @override
  String get advancedSectionInterface => 'Interface';

  @override
  String get advancedHaptics => 'Haptics';

  @override
  String get toolbarKindPhoto => 'Photo';

  @override
  String get toolbarKindVideo => 'Video';

  @override
  String get toolbarKindAnimated => 'Animated';

  @override
  String get toolbarPreview => 'The bar in the viewer';

  @override
  String get toolbarSlots => 'Bar cells';

  @override
  String get toolbarShown => 'Shown, in order';

  @override
  String get toolbarHidden => 'Hidden';

  @override
  String get toolbarOnBar => 'Bar';

  @override
  String get toolbarReset => 'Default order';

  @override
  String toolbarHide(String tool) {
    return 'Hide $tool';
  }

  @override
  String toolbarShow(String tool) {
    return 'Show $tool';
  }

  @override
  String toolbarEarlier(String tool) {
    return 'Move $tool earlier';
  }

  @override
  String toolbarLater(String tool) {
    return 'Move $tool later';
  }

  @override
  String get settingsLargeVideoUpscale => 'Upscale large videos';

  @override
  String get settingsLargeVideoUpscaleHint =>
      'Upscaling videos above 720p takes longer and usually adds little detail.';

  @override
  String get settingsSectionAbout => 'About';

  @override
  String get settingsLanguage => 'Language';

  @override
  String get settingsLanguageSystem => 'System';

  @override
  String get settingsTheme => 'Appearance';

  @override
  String get settingsThemeSystem => 'System';

  @override
  String get settingsThemeLight => 'Light';

  @override
  String get settingsThemeDark => 'Dark';

  @override
  String get settingsLangArabic => 'Arabic';

  @override
  String get settingsLangEnglish => 'English';

  @override
  String get settingsDefaultFormat => 'Default format';

  @override
  String get settingsDefaultQuality => 'Default quality';

  @override
  String get settingsTrashRetention => 'Trash retention';

  @override
  String settingsTrashDays(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: '$days days',
      one: '1 day',
    );
    return '$_temp0';
  }

  @override
  String get settingsTrashCell => 'Trash';

  @override
  String get settingsTrashCellDesc => 'Recently replaced items';

  @override
  String get settingsAbout => 'About';

  @override
  String get settingsLicenses => 'Open-source licenses';

  @override
  String get settingsVersion => 'Version';

  @override
  String get qualityLightning => 'Lightning';

  @override
  String get qualityLightningDesc => 'Fastest, lowest quality';

  @override
  String get qualityBalanced => 'Balanced';

  @override
  String get qualityBalancedDesc => 'Recommended';

  @override
  String get qualityHighest => 'Highest';

  @override
  String get qualityHighestDesc => 'Slowest, best quality';

  @override
  String get formatAuto => 'Auto';

  @override
  String get formatAutoDesc => 'Best for your device';

  @override
  String formatAutoResolved(String format) {
    return 'Auto · $format';
  }

  @override
  String get formatAvifDesc => 'Smallest, modern format';

  @override
  String get formatHeicDesc => 'Similar quality, smaller size';

  @override
  String get formatWebpDesc => 'Smaller than JPEG, broadly supported';

  @override
  String get formatJpegDesc => 'Works on every device';

  @override
  String get formatPngDesc => 'Lossless — keeps transparency, larger files';

  @override
  String get aboutTitle => 'About Hayn';

  @override
  String get aboutTagline =>
      'Photo and video tools are basics of any device. They shouldn\'t sit behind a subscription or an ad. Hayn is completely free: every feature, for everyone, with no ads, subscriptions or limits. It runs on your device without internet, so its work never depends on someone else\'s server.';

  @override
  String get aboutSourceCode => 'Source code';

  @override
  String get aboutSourceCodeDesc => 'Open to read, modify, and build';

  @override
  String get aboutLicenseLine => 'Licensed under GPL-3.0';

  @override
  String get aboutPrivacyPolicy => 'Privacy policy';

  @override
  String get onboardingWelcomeTitle => 'Welcome to Hayn';

  @override
  String get onboardingWelcomeMessage =>
      'An app to compress and edit photos and videos.';

  @override
  String get onboardingPrivacyTitle => 'Works offline';

  @override
  String get onboardingPrivacyMessage =>
      'All processing happens on your device.';

  @override
  String get onboardingPermissionTitle => 'Access to your photos';

  @override
  String get onboardingPermissionMessage =>
      'Browse and edit your photos and videos.';

  @override
  String get onboardingContinue => 'Continue';

  @override
  String get onboardingGetStarted => 'Get started';

  @override
  String get errorUnknown => 'Something went wrong.';

  @override
  String get errorFileAccess => 'Could not access file.';

  @override
  String get errorPermission => 'Permission denied.';

  @override
  String get errorEncoding => 'Encoding failed.';

  @override
  String get errorCancelled => 'Cancelled.';

  @override
  String get metaDimensions => 'Dimensions';

  @override
  String get metaSize => 'Size';

  @override
  String get metaDuration => 'Duration';

  @override
  String get metaLocation => 'Location';

  @override
  String get metaFormat => 'Format';

  @override
  String get metaMegapixels => 'Resolution';

  @override
  String get metaTechnical => 'Technical details';

  @override
  String get metaCamera => 'Camera';

  @override
  String get metaLens => 'Lens';

  @override
  String get metaExposure => 'Exposure';

  @override
  String get metaIso => 'ISO';

  @override
  String get metaBitrate => 'Bit rate';

  @override
  String get metaFrames => 'Frames';

  @override
  String get metaCodec => 'Codec';

  @override
  String get metaFrameRate => 'Frame rate';

  @override
  String get metaOpenInMaps => 'Open in Maps';

  @override
  String get metaBitDepth => 'Bit depth';

  @override
  String get metaTransparency => 'Transparency';

  @override
  String get metaDynamicRange => 'Dynamic range';

  @override
  String bitDepthBits(int n) {
    return '$n-bit';
  }

  @override
  String get commonYes => 'Yes';

  @override
  String get commonNo => 'No';

  @override
  String get assetDetailDone => 'Done';

  @override
  String assetDetailComingSoon(String name) {
    return '$name — coming in next phase';
  }

  @override
  String get actionShare => 'Share';

  @override
  String get actionDuplicate => 'Duplicate';

  @override
  String get actionMoreTitle => 'Options';

  @override
  String get deleteConfirmTitle => 'Delete from device?';

  @override
  String get deleteConfirmMessage =>
      'This removes it from your gallery. Your device may keep it in Recently Deleted for 30 days.';

  @override
  String get deleteDone => 'Deleted';

  @override
  String get duplicateDone => 'Duplicated';

  @override
  String get actionFailed => 'The action couldn\'t be completed';

  @override
  String get shareLimitTitle => 'Share fewer at once';

  @override
  String shareLimitMessage(int count, int cap) {
    return 'You selected $count items, but only $cap can be shared at a time. Share the first $cap?';
  }

  @override
  String shareLimitConfirm(int cap) {
    return 'Share $cap';
  }

  @override
  String get sharePreparing => 'Preparing to share…';

  @override
  String get compressTitle => 'Compress';

  @override
  String get compressMode => 'Compression';

  @override
  String get compressModeAuto => 'Auto';

  @override
  String get compressModeAdvanced => 'Advanced';

  @override
  String get compressSaveModeCopy => 'Save as copy';

  @override
  String get compressSaveModeReplace => 'Replace original';

  @override
  String get compressReplaceAndroidHint =>
      'Frees the space — the original moves to Trash';

  @override
  String get compressReplaceIosHint =>
      'Frees the space — the original moves to Recently Deleted';

  @override
  String get compressFormat => 'Format';

  @override
  String get compressQuality => 'Quality';

  @override
  String get compressEstimatedSize => 'Estimated size';

  @override
  String get compressEtaLabel => 'Est. time';

  @override
  String get compressKeepMeta => 'Keep photo info';

  @override
  String get compressKeepMetaDesc => 'Camera details and location (GPS)';

  @override
  String get compressKeepTime => 'Keep original time';

  @override
  String get compressKeepTimeDesc =>
      'Off: the copy takes the current time and appears at the top of the library';

  @override
  String get compressBitDepth => 'Bit depth';

  @override
  String get compressBitDepthDesc => 'Colour precision per channel';

  @override
  String get compressBitDepthMatch => 'Match';

  @override
  String compressBitDepthHigher(int n) {
    return 'Higher than the original ($n-bit)';
  }

  @override
  String get compressLowQ => 'Lower quality — smaller file';

  @override
  String get compressMidQ => 'Balanced';

  @override
  String get compressHighQ => 'Near-original — larger file';

  @override
  String compressQueued(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count compression tasks queued',
      one: 'Compression task queued',
    );
    return '$_temp0';
  }

  @override
  String get surgicalBefore => 'Original';

  @override
  String get surgicalAfter => 'Replacement';

  @override
  String get surgicalSaved => 'Saved';

  @override
  String get surgicalConfirm => 'Confirm replace';

  @override
  String get surgicalPreserved => 'Preserved';

  @override
  String get surgicalPreservedFilename => 'Filename';

  @override
  String get surgicalPreservedCaptureDate => 'Capture date';

  @override
  String get surgicalPreservedGps => 'Location (GPS)';

  @override
  String get surgicalPreservedAllMeta => 'All image data';

  @override
  String get surgicalPreservedOrder => 'Library order';

  @override
  String get surgicalPreservedAlbumsTags => 'Albums, folder & tags';

  @override
  String get surgicalIosBadge => 'Delete & create';

  @override
  String get surgicalIosHint =>
      'May appear in \"Recently Added\" — timeline order preserved.';

  @override
  String get surgicalAndroidBadge => 'In place';

  @override
  String get surgicalAndroidHint =>
      'Stays in place — same album, folder, tags and order are kept, and the space is freed.';

  @override
  String get surgicalPreviewOnly =>
      'Preview ready — replacement turns on in the next update.';

  @override
  String get surgicalReplacing => 'Replacing…';

  @override
  String surgicalReplacedSaved(String size) {
    return 'Replaced · saved $size';
  }

  @override
  String get surgicalCancelled => 'Replacement cancelled — original untouched';

  @override
  String get surgicalVerifyFailed =>
      'Couldn\'t verify the new image — original kept';

  @override
  String surgicalReversible(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: 'Reversible from Trash for $days days',
      one: 'Reversible from Trash for 1 day',
    );
    return '$_temp0';
  }

  @override
  String get surgicalCompleted => 'Replacement complete';

  @override
  String get surgicalModeAuto => 'Auto';

  @override
  String get surgicalModeAdvanced => 'Advanced';

  @override
  String get surgicalKeepBackup => 'Keep original in trash';

  @override
  String get surgicalKeepBackupDesc => 'Restore any time before retention ends';

  @override
  String get surgicalSettingsAuto => 'Auto — best balance for your device';

  @override
  String get surgicalConfirmTitle => 'Replace original?';

  @override
  String get surgicalConfirmMessage =>
      'The original is moved to trash and reversible for the configured retention period.';

  @override
  String get compressOriginalLabel => 'Original';

  @override
  String get compressPreviewLabel => 'Compressed';

  @override
  String get compressOriginalFileSize => 'Original file size';

  @override
  String get compressResultFileSize => 'Compressed file size';

  @override
  String get compressOpenComparison => 'Open comparison';

  @override
  String get compressComputing => 'Compressing…';

  @override
  String get compressPreviewFailed => 'Couldn\'t compress this image';

  @override
  String get viewerUnshowable => 'Couldn\'t show this image';

  @override
  String get formatNoteNoAlpha => 'Without transparency';

  @override
  String get formatNoteNoHdr => 'Without HDR';

  @override
  String get formatNoteNoAlphaNoHdr => 'Without transparency or HDR';

  @override
  String stripMetadataQueued(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count metadata removals queued',
      one: 'Metadata removal queued',
    );
    return '$_temp0';
  }

  @override
  String get stripNothingFound => 'No removable metadata in this image';

  @override
  String get stripHeicUnsupported =>
      'This format can\'t be cleaned without re-encoding.';

  @override
  String get playbackUnavailable => 'Playback unavailable';

  @override
  String get cropApplied => 'Saving the crop';

  @override
  String get cropExportTitle => 'Save options';

  @override
  String get cropSaveModeOriginal => 'Edit original';

  @override
  String get cropSaveModeCopy => 'Save as copy';

  @override
  String get cropReplaceOriginalIosHint =>
      'Updates in place for JPEG & HEIC — reversible in Photos';

  @override
  String get cropReplaceOriginalAndroidHint =>
      'Updates the original in place — a backup is kept in Trash';

  @override
  String get cropRotateCw => 'Rotate right';

  @override
  String get cropRotateCcw => 'Rotate left';

  @override
  String get cropFlipH => 'Flip horizontal';

  @override
  String get cropFlipV => 'Flip vertical';

  @override
  String get cropReset => 'Reset';

  @override
  String get cropHandleRight => 'Right crop handle';

  @override
  String get cropHandleLeft => 'Left crop handle';

  @override
  String get cropHandleTop => 'Top crop handle';

  @override
  String get cropHandleBottom => 'Bottom crop handle';

  @override
  String get cropRatioFree => 'Free';

  @override
  String get cropRatioOriginal => 'Original';

  @override
  String get removeAudioQueued => 'Saving without sound';

  @override
  String get trimActionLabel => 'Save trimmed clip';

  @override
  String get trimQueued => 'Saving trimmed clip';

  @override
  String get cropVideoQueued => 'Saving cropped video';

  @override
  String get trashTitle => 'Trash';

  @override
  String get trashEmptyAction => 'Empty';

  @override
  String get trashEmptyStateTitle => 'Trash is empty';

  @override
  String trashEmptyStateMessage(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other:
          'Backed-up originals stay here for $days days. Restore any time before they vanish.',
      one:
          'Backed-up originals stay here for 1 day. Restore any time before they vanish.',
    );
    return '$_temp0';
  }

  @override
  String trashRetentionBanner(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other:
          'Items in trash are gone after $days days. Restore brings them back.',
      one: 'Items in trash are gone after 1 day. Restore brings them back.',
    );
    return '$_temp0';
  }

  @override
  String get trashConfirmEmpty => 'Empty trash?';

  @override
  String get trashConfirmEmptyMsg =>
      'This permanently deletes all items in the trash. The current library is unaffected.';

  @override
  String get trashConfirmEmptyAll => 'Empty all';

  @override
  String get trashConfirmDelete => 'Delete permanently?';

  @override
  String trashConfirmDeleteMsg(String filename) {
    return '$filename will be erased forever.';
  }

  @override
  String trashRestored(String filename) {
    return 'Restored $filename';
  }

  @override
  String trashDaysLeft(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: '$days days left',
      one: '1 day left',
      zero: 'Expires today',
    );
    return '$_temp0';
  }

  @override
  String get trashRestoreTooltip => 'Restore';

  @override
  String get trashDeleteForeverTooltip => 'Delete forever';

  @override
  String get audioStartSeparation => 'Remove music';

  @override
  String get audioCompareResult => 'Compare result';

  @override
  String get audioOriginalLabel => 'Original';

  @override
  String get audioOriginalDesc => 'Music + speech & SFX';

  @override
  String get audioVocalsOnly => 'Without music';

  @override
  String get audioVocalsOnlyDesc => 'Speech, SFX & ambient kept';

  @override
  String get audioNewBadge => 'NEW';

  @override
  String get audioDiscardRedo => 'Discard and start over';

  @override
  String get audioPickFile => 'Choose audio file';

  @override
  String get audioProcessing => 'Removing music…';

  @override
  String get audioShareResult => 'Share';

  @override
  String get audioSavedToLibrary => 'Saved to library';

  @override
  String get audioFailed => 'Could not remove music from this file';

  @override
  String get animatedRange => 'Range';

  @override
  String get animatedLength => 'Length';

  @override
  String get animatedFormat => 'Format';

  @override
  String get animatedFrameRate => 'Frame rate';

  @override
  String get animatedFpsUnit => 'fps';

  @override
  String get animatedSize => 'Size';

  @override
  String get animatedEstimatedSize => 'Estimated size';

  @override
  String get animatedExport => 'Export';

  @override
  String get animatedExportQueued => 'Animated export queued';

  @override
  String get photoFraming => 'Crop and position';

  @override
  String get photoHorizontalPosition => 'Horizontal position';

  @override
  String get photoVerticalPosition => 'Vertical position';

  @override
  String get photoTiming => 'Timing and order';

  @override
  String get photoHold => 'Duration per photo';

  @override
  String get photoSecondsField => 'Duration in seconds';

  @override
  String photoSeconds(String value) {
    return '$value s';
  }

  @override
  String photoPosition(int index, int count) {
    return 'Photo $index of $count';
  }

  @override
  String photoNumber(int index) {
    return 'Photo $index';
  }

  @override
  String get photoCustom => 'Custom…';

  @override
  String get photoUseDefault => 'Use default duration';

  @override
  String photoDefaultValue(String value) {
    return 'Default · $value';
  }

  @override
  String get photoAdd => 'Add photos';

  @override
  String get photoChoose => 'Choose photos';

  @override
  String get photoPlay => 'Play preview';

  @override
  String get photoPause => 'Pause preview';

  @override
  String get photoCanvas => 'Canvas';

  @override
  String get photoResolution => 'Long edge';

  @override
  String get photoGifStep => 'GIF timing uses 0.01-second steps.';

  @override
  String get photoTimeRange => 'Enter 0.01–655.35 seconds.';

  @override
  String photoInputFailed(int index) {
    return 'Could not read photo $index for this animation.';
  }

  @override
  String photoEncodeFailed(String format) {
    return 'Could not encode the $format animation.';
  }

  @override
  String get photoVerifyFailed =>
      'The exported dimensions or frame timing did not match your settings.';

  @override
  String get photoSaveFailed => 'Could not save the animation to your library.';

  @override
  String get photoMemoryFailed =>
      'This animation exceeds available memory. Choose a smaller size or fewer photos.';

  @override
  String get photoAlbumEmpty => 'No photos available';

  @override
  String get animatedPhotosExportQueued => 'Animated photo export queued';

  @override
  String get animatedReorderHint => 'Hold & drag to reorder';

  @override
  String animatedFramesCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count frames',
      one: '1 frame',
    );
    return '$_temp0';
  }

  @override
  String get animatedLoop => 'Loop';

  @override
  String get animatedLoopDesc => 'Plays continuously when supported';

  @override
  String get animatedSelectAtLeast2 =>
      'Select at least 2 photos to create an animation.';

  @override
  String get animatedSlideshow => 'Slideshow pace';

  @override
  String get animatedSmooth => 'Smooth motion';

  @override
  String get animatedStandard => 'Standard';

  @override
  String get stillOriginalSize => 'Original size';

  @override
  String get stillExtract => 'Extract image';

  @override
  String stillSaveCount(int count) {
    return 'Save ($count)';
  }

  @override
  String get stillPlayVideo => 'Play video';

  @override
  String audioRemainingSeconds(int seconds) {
    return 'About $seconds s remaining';
  }

  @override
  String get stillCustomize => 'Customize export';

  @override
  String stillFramePosition(int index, int count) {
    return 'Image $index of $count';
  }

  @override
  String get stillFrameReadFailed => 'Could not read the selected image.';

  @override
  String get stillFrameEncodeFailed =>
      'Could not encode the image in the selected format.';

  @override
  String get stillFrameSaveFailed => 'Could not save the image to the library.';

  @override
  String get stillHdrUnsupported =>
      'Image extraction from HDR media is unavailable.';

  @override
  String framesSavingCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Saving $count images…',
      one: 'Saving 1 image…',
    );
    return '$_temp0';
  }

  @override
  String get videoEditQueued => 'Saving video';

  @override
  String videoEditClear(String tool) {
    return 'Clear $tool';
  }

  @override
  String get videoOpenFailed => 'Could not open video';

  @override
  String get videoSourceMissing =>
      'This video is missing from the photo library.';

  @override
  String get videoSourceAccess =>
      'Hayn cannot access this video. Check its Photos access in Settings.';

  @override
  String get videoSourceCloud =>
      'Download this video from iCloud before editing.';

  @override
  String get videoSourceDownloadFailed =>
      'The iCloud download failed. Check your connection and try again.';

  @override
  String get videoSourcePhotosUnavailable =>
      'Photos could not provide the current version of this video.';

  @override
  String get videoSourceComposition =>
      'Photos needs to export this edited video before Hayn can open it as a file.';

  @override
  String get videoSourceReadFailed => 'The video file could not be read.';

  @override
  String get videoSourceChanged =>
      'This video changed in the library. Reopen it to edit the current version.';

  @override
  String get videoSourceUnsupported =>
      'Hayn cannot read this video’s structure for editing.';

  @override
  String get videoEditorEngineUnavailable =>
      'The video editor could not start.';

  @override
  String get videoReviewAction => 'Compare video';

  @override
  String get videoReviewPreparing => 'Preparing video preview';

  @override
  String get videoReviewElapsed => 'Elapsed';

  @override
  String get videoReviewRemaining => 'Estimated time left';

  @override
  String get videoReviewEstimating => 'Estimating…';

  @override
  String get videoReviewSample => 'Preview a section';

  @override
  String get videoReviewChangeRange => 'Change preview range';

  @override
  String get videoReviewFull => 'Process full video';

  @override
  String get videoReviewReady => 'Ready to review';

  @override
  String get videoReviewResult => 'Result';

  @override
  String get videoReviewEditSettings => 'Edit settings';

  @override
  String get videoReviewMismatchSave =>
      'Saving a copy requires a result that matches the settings.';

  @override
  String get videoReviewRetry => 'Prepare again';

  @override
  String get videoReviewSeek => 'Video position';

  @override
  String get videoCompressionNoEncoder =>
      'This device did not provide a hardware video encoder.';

  @override
  String get videoCompressionSettingsFailed =>
      'Compression settings could not be prepared for this video.';

  @override
  String get videoDownloadAction => 'Download video';

  @override
  String get videoDownloading => 'Downloading video from iCloud…';

  @override
  String get videoEditQueueFailed => 'Could not start saving the video.';

  @override
  String get videoLosslessTooLong => 'This can\'t be done without re-encoding';

  @override
  String videoLosslessTooLongNote(String duration) {
    return 'Seriously? A $duration video on a phone?!';
  }

  @override
  String get videoFullscreen => 'Fullscreen';

  @override
  String get videoExitFullscreen => 'Exit fullscreen';

  @override
  String get videoPlaybackReadFailed =>
      'The video file could not be read for playback.';

  @override
  String get videoPlaybackDecodeFailed =>
      'The device player could not open this video file.';

  @override
  String get videoTrimOrCropFailed =>
      'The selected trim or crop could not be applied to this video.';

  @override
  String get videoEncodingFailed =>
      'The device encoder could not produce the video with the selected compression settings.';

  @override
  String taskVideoItemsCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count videos',
      one: '1 video',
    );
    return '$_temp0';
  }

  @override
  String get taskVideoSource => 'Source video';

  @override
  String get taskVideoTarget => 'Target settings';

  @override
  String get taskVideoOutput => 'Produced file';

  @override
  String get taskVideoFormat => 'File extension';

  @override
  String get taskVideoDuration => 'Video duration';

  @override
  String get taskVideoFileSize => 'File size';

  @override
  String get taskVideoEstimatedSize => 'Estimated file size';

  @override
  String get taskVideoSizeChange => 'File size change';

  @override
  String taskVideoSeconds(String value) {
    return '$value s';
  }

  @override
  String taskVideoFps(String value) {
    return '$value fps';
  }

  @override
  String taskVideoKbps(String value) {
    return '$value kbps';
  }

  @override
  String get videoOutputUnreadable =>
      'Hayn could not read the generated file to verify it. The file was not saved.';

  @override
  String videoOutputDimensionsMismatch(String expected, String actual) {
    return 'Target dimensions were $expected. The file came out at $actual.';
  }

  @override
  String videoOutputDurationMismatch(String expected, String actual) {
    return 'Target duration was $expected. The file came out at $actual.';
  }

  @override
  String videoOutputCodecMismatch(String expected, String actual) {
    return 'Target codec was $expected. The file used $actual.';
  }

  @override
  String get videoOutputNotSaved => 'The file was not saved.';

  @override
  String videoEncoderErrorCode(String code) {
    return 'Encoder error $code';
  }

  @override
  String get videoLibrarySaveFailed =>
      'The resulting video could not be saved to the library.';

  @override
  String get videoEditorTitle => 'Edit video';

  @override
  String get videoEditorExport => 'Export';

  @override
  String get videoEditorExporting => 'Exporting…';

  @override
  String get videoEditorStart => 'Start';

  @override
  String get videoEditorEnd => 'End';

  @override
  String get videoEditorAspectRatio => 'Aspect ratio';

  @override
  String get videoEditorAspectFree => 'Free';

  @override
  String get videoEditorRemoveLossless =>
      'Removing sound is lossless — the video stream is copied untouched.';

  @override
  String get videoEditorCodec => 'Codec';

  @override
  String get videoEditorResolution => 'Resolution';

  @override
  String get videoEditorResolutionOriginal => 'Original';

  @override
  String taskIncompleteBatch(int saved, int total) {
    return 'Saved $saved of $total. Some items could not be completed; saved results are still available.';
  }

  @override
  String get videoQualityHigh => 'High';

  @override
  String get videoQualityMedium => 'Medium';

  @override
  String get videoQualityLow => 'Low';

  @override
  String get videoBatchTitle => 'Process videos';

  @override
  String videoBatchCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count videos',
      one: '1 video',
    );
    return '$_temp0';
  }

  @override
  String get videoBatchAdd => 'Add videos';

  @override
  String get videoBatchAlreadyCompressed => 'Already compressed';

  @override
  String get videoBatchEtaUnderMinute => 'Under a minute';

  @override
  String videoBatchEtaMinutes(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count minutes',
      one: '1 minute',
    );
    return '$_temp0';
  }

  @override
  String get videoCompressionAdvanced => 'Advanced settings';

  @override
  String get videoCompressionKeep => 'Keep original';

  @override
  String videoCompressionKeepWithValue(String value) {
    return 'Original · $value';
  }

  @override
  String get videoCompressionSourceSize => 'Original size';

  @override
  String get videoCompressionCustomBitrate => 'Custom bit rate';

  @override
  String get videoBitrate => 'Bit rate';

  @override
  String get videoResolution => 'Resolution';

  @override
  String get videoFrameRate => 'Frame rate';

  @override
  String get videoCompressUnavailable => 'This video can\'t be compressed here';

  @override
  String get videoCompressUnavailableDesc =>
      'This phone has no hardware encoder for it, or the file couldn\'t be read.';

  @override
  String get videoAudio => 'Audio';

  @override
  String get toolUpscaleVideo => 'Upscale video';

  @override
  String videoUpscaleDimensions(String source, String target, String color) {
    return '$source → $target$color';
  }

  @override
  String get videoUpscaleSdr => ' · Converted to SDR';

  @override
  String get videoUpscaleLimit => 'Maximum 1920 pixels and 2.07 megapixels.';

  @override
  String get videoUpscaleFailed =>
      'The device couldn\'t upscale and export this video.';

  @override
  String get toolUpscale => 'Upscale photo';

  @override
  String get upscaleReadFailed => 'Could not read the current photo.';

  @override
  String get upscaleUnsupported =>
      'This image format is unsupported for upscaling.';

  @override
  String get upscaleAnimated => 'Upscaling supports still photos only.';

  @override
  String get upscaleTooLarge =>
      'The upscaled photo would exceed the pixel limit.';

  @override
  String get upscaleLimit => 'Upscaling is for photos under 24 megapixels.';

  @override
  String get upscaleEncodeFailed =>
      'Could not encode the upscaled photo as PNG.';

  @override
  String get upscaleSaveFailed =>
      'Could not save the upscaled copy to your library.';

  @override
  String get upscaleEngineFailed =>
      'The upscaling engine could not process the photo.';

  @override
  String get upscaleQueued => 'Upscale task queued';

  @override
  String get upscaleComputing => 'Upscaling…';

  @override
  String get upscaleAfterLabel => 'Upscaled';
}
