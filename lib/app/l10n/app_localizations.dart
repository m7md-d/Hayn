import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_ar.dart';
import 'app_localizations_en.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations)!;
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('ar'),
    Locale('en'),
  ];

  /// No description provided for @appName.
  ///
  /// In en, this message translates to:
  /// **'Hayn'**
  String get appName;

  /// No description provided for @commonCancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get commonCancel;

  /// No description provided for @commonDone.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get commonDone;

  /// No description provided for @commonContinue.
  ///
  /// In en, this message translates to:
  /// **'Continue'**
  String get commonContinue;

  /// No description provided for @commonRetry.
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get commonRetry;

  /// No description provided for @commonClose.
  ///
  /// In en, this message translates to:
  /// **'Close'**
  String get commonClose;

  /// No description provided for @commonDelete.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get commonDelete;

  /// No description provided for @commonSave.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get commonSave;

  /// No description provided for @commonExport.
  ///
  /// In en, this message translates to:
  /// **'Export'**
  String get commonExport;

  /// No description provided for @commonStart.
  ///
  /// In en, this message translates to:
  /// **'Start'**
  String get commonStart;

  /// No description provided for @tabLibrary.
  ///
  /// In en, this message translates to:
  /// **'Library'**
  String get tabLibrary;

  /// No description provided for @tabTasks.
  ///
  /// In en, this message translates to:
  /// **'Tasks'**
  String get tabTasks;

  /// No description provided for @tabSettings.
  ///
  /// In en, this message translates to:
  /// **'Settings'**
  String get tabSettings;

  /// No description provided for @libraryTitle.
  ///
  /// In en, this message translates to:
  /// **'Library'**
  String get libraryTitle;

  /// No description provided for @filterAll.
  ///
  /// In en, this message translates to:
  /// **'All'**
  String get filterAll;

  /// No description provided for @filterPhotos.
  ///
  /// In en, this message translates to:
  /// **'Photos'**
  String get filterPhotos;

  /// No description provided for @filterVideos.
  ///
  /// In en, this message translates to:
  /// **'Videos'**
  String get filterVideos;

  /// No description provided for @libraryRecents.
  ///
  /// In en, this message translates to:
  /// **'Recents'**
  String get libraryRecents;

  /// No description provided for @libraryAlbumsTitle.
  ///
  /// In en, this message translates to:
  /// **'Albums'**
  String get libraryAlbumsTitle;

  /// No description provided for @librarySearchAlbums.
  ///
  /// In en, this message translates to:
  /// **'Search albums'**
  String get librarySearchAlbums;

  /// No description provided for @librarySelectAll.
  ///
  /// In en, this message translates to:
  /// **'Select all'**
  String get librarySelectAll;

  /// No description provided for @librarySelectMode.
  ///
  /// In en, this message translates to:
  /// **'Select'**
  String get librarySelectMode;

  /// No description provided for @librarySelectionClearAll.
  ///
  /// In en, this message translates to:
  /// **'Clear all'**
  String get librarySelectionClearAll;

  /// No description provided for @libraryPermissionTitle.
  ///
  /// In en, this message translates to:
  /// **'Photo access not granted'**
  String get libraryPermissionTitle;

  /// No description provided for @libraryPermissionMessage.
  ///
  /// In en, this message translates to:
  /// **'Grant access to browse and process your photos and videos.'**
  String get libraryPermissionMessage;

  /// No description provided for @libraryPermissionButton.
  ///
  /// In en, this message translates to:
  /// **'Grant access'**
  String get libraryPermissionButton;

  /// No description provided for @libraryEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'No media found'**
  String get libraryEmptyTitle;

  /// No description provided for @libraryEmptyMessage.
  ///
  /// In en, this message translates to:
  /// **'There are no photos or videos in your library.'**
  String get libraryEmptyMessage;

  /// No description provided for @librarySelectedCount.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{1 selected} other{{count} selected}}'**
  String librarySelectedCount(int count);

  /// No description provided for @librarySortAndFilter.
  ///
  /// In en, this message translates to:
  /// **'Sort & filter'**
  String get librarySortAndFilter;

  /// No description provided for @librarySortBy.
  ///
  /// In en, this message translates to:
  /// **'Sort by'**
  String get librarySortBy;

  /// No description provided for @librarySortNewest.
  ///
  /// In en, this message translates to:
  /// **'Newest first'**
  String get librarySortNewest;

  /// No description provided for @librarySortOldest.
  ///
  /// In en, this message translates to:
  /// **'Oldest first'**
  String get librarySortOldest;

  /// No description provided for @librarySortLargest.
  ///
  /// In en, this message translates to:
  /// **'Largest first'**
  String get librarySortLargest;

  /// No description provided for @librarySortSmallest.
  ///
  /// In en, this message translates to:
  /// **'Smallest first'**
  String get librarySortSmallest;

  /// No description provided for @libraryFilterBySize.
  ///
  /// In en, this message translates to:
  /// **'Size'**
  String get libraryFilterBySize;

  /// No description provided for @libraryFilterAnySize.
  ///
  /// In en, this message translates to:
  /// **'Any size'**
  String get libraryFilterAnySize;

  /// No description provided for @libraryFilterSmall.
  ///
  /// In en, this message translates to:
  /// **'Under 1 MB'**
  String get libraryFilterSmall;

  /// No description provided for @libraryFilterMedium.
  ///
  /// In en, this message translates to:
  /// **'1 – 10 MB'**
  String get libraryFilterMedium;

  /// No description provided for @libraryFilterLarge.
  ///
  /// In en, this message translates to:
  /// **'Over 10 MB'**
  String get libraryFilterLarge;

  /// No description provided for @libraryFilterByFormat.
  ///
  /// In en, this message translates to:
  /// **'Format'**
  String get libraryFilterByFormat;

  /// No description provided for @libraryFilterAnyFormat.
  ///
  /// In en, this message translates to:
  /// **'Any format'**
  String get libraryFilterAnyFormat;

  /// No description provided for @libraryApplyFilters.
  ///
  /// In en, this message translates to:
  /// **'Apply'**
  String get libraryApplyFilters;

  /// No description provided for @libraryClearFilters.
  ///
  /// In en, this message translates to:
  /// **'Clear'**
  String get libraryClearFilters;

  /// No description provided for @selectionCompress.
  ///
  /// In en, this message translates to:
  /// **'Compress'**
  String get selectionCompress;

  /// No description provided for @selectionConvert.
  ///
  /// In en, this message translates to:
  /// **'Convert'**
  String get selectionConvert;

  /// No description provided for @selectionInfo.
  ///
  /// In en, this message translates to:
  /// **'Info'**
  String get selectionInfo;

  /// No description provided for @selectionStripMetadata.
  ///
  /// In en, this message translates to:
  /// **'Clean data'**
  String get selectionStripMetadata;

  /// No description provided for @selectionSurgical.
  ///
  /// In en, this message translates to:
  /// **'Surgical'**
  String get selectionSurgical;

  /// No description provided for @selectionMore.
  ///
  /// In en, this message translates to:
  /// **'More'**
  String get selectionMore;

  /// No description provided for @selectionDelete.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get selectionDelete;

  /// No description provided for @selectionCancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get selectionCancel;

  /// No description provided for @toolsSearch.
  ///
  /// In en, this message translates to:
  /// **'Search tools'**
  String get toolsSearch;

  /// No description provided for @toolsComingSoon.
  ///
  /// In en, this message translates to:
  /// **'Coming soon'**
  String get toolsComingSoon;

  /// No description provided for @toolsCompressGroup.
  ///
  /// In en, this message translates to:
  /// **'Compress & convert'**
  String get toolsCompressGroup;

  /// No description provided for @toolsEditGroup.
  ///
  /// In en, this message translates to:
  /// **'Edit & cut'**
  String get toolsEditGroup;

  /// No description provided for @toolsAudioGroup.
  ///
  /// In en, this message translates to:
  /// **'Audio'**
  String get toolsAudioGroup;

  /// No description provided for @toolsAnimatedGroup.
  ///
  /// In en, this message translates to:
  /// **'Animated & frames'**
  String get toolsAnimatedGroup;

  /// No description provided for @toolsPrivacyGroup.
  ///
  /// In en, this message translates to:
  /// **'Privacy & cleanup'**
  String get toolsPrivacyGroup;

  /// No description provided for @toolCompressMedia.
  ///
  /// In en, this message translates to:
  /// **'Compress media'**
  String get toolCompressMedia;

  /// No description provided for @toolCompressMediaDesc.
  ///
  /// In en, this message translates to:
  /// **'Image, video, audio — any format'**
  String get toolCompressMediaDesc;

  /// No description provided for @toolCompress.
  ///
  /// In en, this message translates to:
  /// **'Compress'**
  String get toolCompress;

  /// No description provided for @toolCompressDesc.
  ///
  /// In en, this message translates to:
  /// **'Reduce file size'**
  String get toolCompressDesc;

  /// No description provided for @toolCrop.
  ///
  /// In en, this message translates to:
  /// **'Crop'**
  String get toolCrop;

  /// No description provided for @toolCropDesc.
  ///
  /// In en, this message translates to:
  /// **'Crop & rotate'**
  String get toolCropDesc;

  /// No description provided for @toolStripMetadata.
  ///
  /// In en, this message translates to:
  /// **'Clean image data'**
  String get toolStripMetadata;

  /// No description provided for @toolStripDesc.
  ///
  /// In en, this message translates to:
  /// **'Remove camera info & location'**
  String get toolStripDesc;

  /// No description provided for @toolSurgicalReplace.
  ///
  /// In en, this message translates to:
  /// **'Surgical replace'**
  String get toolSurgicalReplace;

  /// No description provided for @toolSurgicalDesc.
  ///
  /// In en, this message translates to:
  /// **'Replace originals safely'**
  String get toolSurgicalDesc;

  /// No description provided for @toolTrim.
  ///
  /// In en, this message translates to:
  /// **'Trim'**
  String get toolTrim;

  /// No description provided for @toolTrimDesc.
  ///
  /// In en, this message translates to:
  /// **'Lossless or smart cut'**
  String get toolTrimDesc;

  /// No description provided for @toolCropVideo.
  ///
  /// In en, this message translates to:
  /// **'Crop'**
  String get toolCropVideo;

  /// No description provided for @toolCropVideoDesc.
  ///
  /// In en, this message translates to:
  /// **'Trim edges'**
  String get toolCropVideoDesc;

  /// No description provided for @toolCompressVideo.
  ///
  /// In en, this message translates to:
  /// **'Compress'**
  String get toolCompressVideo;

  /// No description provided for @toolCompressVideoDesc.
  ///
  /// In en, this message translates to:
  /// **'Reduce video size'**
  String get toolCompressVideoDesc;

  /// No description provided for @toolRemoveAudio.
  ///
  /// In en, this message translates to:
  /// **'Remove sound'**
  String get toolRemoveAudio;

  /// No description provided for @removeAudioConfirmMessage.
  ///
  /// In en, this message translates to:
  /// **'The video will be saved without sound.'**
  String get removeAudioConfirmMessage;

  /// No description provided for @removeAudioConfirmAction.
  ///
  /// In en, this message translates to:
  /// **'Save without sound'**
  String get removeAudioConfirmAction;

  /// No description provided for @videoMute.
  ///
  /// In en, this message translates to:
  /// **'Mute'**
  String get videoMute;

  /// No description provided for @videoUnmute.
  ///
  /// In en, this message translates to:
  /// **'Unmute'**
  String get videoUnmute;

  /// No description provided for @playbackPlay.
  ///
  /// In en, this message translates to:
  /// **'Play'**
  String get playbackPlay;

  /// No description provided for @playbackPause.
  ///
  /// In en, this message translates to:
  /// **'Pause'**
  String get playbackPause;

  /// No description provided for @playbackPosition.
  ///
  /// In en, this message translates to:
  /// **'Current position'**
  String get playbackPosition;

  /// No description provided for @trashPreview.
  ///
  /// In en, this message translates to:
  /// **'Preview'**
  String get trashPreview;

  /// No description provided for @toolSeparateMusic.
  ///
  /// In en, this message translates to:
  /// **'Remove music'**
  String get toolSeparateMusic;

  /// No description provided for @toolSeparateDesc.
  ///
  /// In en, this message translates to:
  /// **'Remove music, keep voices'**
  String get toolSeparateDesc;

  /// No description provided for @toolAnimateFromVideo.
  ///
  /// In en, this message translates to:
  /// **'Video → animated'**
  String get toolAnimateFromVideo;

  /// No description provided for @toolAnimateFromVideoDesc.
  ///
  /// In en, this message translates to:
  /// **'Loop a clip as GIF / WebP'**
  String get toolAnimateFromVideoDesc;

  /// No description provided for @toolAnimateFromPhotos.
  ///
  /// In en, this message translates to:
  /// **'Photos → animated'**
  String get toolAnimateFromPhotos;

  /// No description provided for @toolAnimateFromPhotosDesc.
  ///
  /// In en, this message translates to:
  /// **'Stitch frames into a loop'**
  String get toolAnimateFromPhotosDesc;

  /// No description provided for @tasksTitle.
  ///
  /// In en, this message translates to:
  /// **'Tasks'**
  String get tasksTitle;

  /// No description provided for @tasksEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'No active tasks'**
  String get tasksEmptyTitle;

  /// No description provided for @tasksEmptyMessage.
  ///
  /// In en, this message translates to:
  /// **'Start a task from the Library or Tools.'**
  String get tasksEmptyMessage;

  /// No description provided for @tasksFilterAll.
  ///
  /// In en, this message translates to:
  /// **'All'**
  String get tasksFilterAll;

  /// No description provided for @tasksFilterRunning.
  ///
  /// In en, this message translates to:
  /// **'Running'**
  String get tasksFilterRunning;

  /// No description provided for @tasksFilterDone.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get tasksFilterDone;

  /// No description provided for @tasksFilterFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed'**
  String get tasksFilterFailed;

  /// No description provided for @tasksClearCompleted.
  ///
  /// In en, this message translates to:
  /// **'Clear history'**
  String get tasksClearCompleted;

  /// No description provided for @tasksClearAll.
  ///
  /// In en, this message translates to:
  /// **'Clear All'**
  String get tasksClearAll;

  /// No description provided for @discardChanges.
  ///
  /// In en, this message translates to:
  /// **'Discard Changes'**
  String get discardChanges;

  /// No description provided for @discardChangesMessage.
  ///
  /// In en, this message translates to:
  /// **'Any unsaved changes will be lost.'**
  String get discardChangesMessage;

  /// No description provided for @taskCancelButton.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get taskCancelButton;

  /// No description provided for @taskRetryButton.
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get taskRetryButton;

  /// No description provided for @taskPauseButton.
  ///
  /// In en, this message translates to:
  /// **'Pause'**
  String get taskPauseButton;

  /// No description provided for @taskResumeButton.
  ///
  /// In en, this message translates to:
  /// **'Resume'**
  String get taskResumeButton;

  /// No description provided for @taskStatusPaused.
  ///
  /// In en, this message translates to:
  /// **'Paused'**
  String get taskStatusPaused;

  /// No description provided for @taskPausedNoSpace.
  ///
  /// In en, this message translates to:
  /// **'Paused: not enough space'**
  String get taskPausedNoSpace;

  /// No description provided for @taskEmptyRecentlyDeleted.
  ///
  /// In en, this message translates to:
  /// **'Empty Recently Deleted in Photos'**
  String get taskEmptyRecentlyDeleted;

  /// No description provided for @taskNotFound.
  ///
  /// In en, this message translates to:
  /// **'{count} not found'**
  String taskNotFound(int count);

  /// No description provided for @taskViewOutputButton.
  ///
  /// In en, this message translates to:
  /// **'View'**
  String get taskViewOutputButton;

  /// No description provided for @taskItemsCount.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{1 image} other{{count} images}}'**
  String taskItemsCount(int count);

  /// No description provided for @taskOpenError.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t open the result'**
  String get taskOpenError;

  /// No description provided for @taskRemove.
  ///
  /// In en, this message translates to:
  /// **'Remove'**
  String get taskRemove;

  /// No description provided for @taskTimeTaken.
  ///
  /// In en, this message translates to:
  /// **'Time taken'**
  String get taskTimeTaken;

  /// No description provided for @taskQueuedLabel.
  ///
  /// In en, this message translates to:
  /// **'Queued'**
  String get taskQueuedLabel;

  /// No description provided for @taskOutputDeleted.
  ///
  /// In en, this message translates to:
  /// **'The result is no longer on the device'**
  String get taskOutputDeleted;

  /// No description provided for @timeJustNow.
  ///
  /// In en, this message translates to:
  /// **'just now'**
  String get timeJustNow;

  /// No description provided for @timeMinutesAgo.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{1 min ago} other{{count} min ago}}'**
  String timeMinutesAgo(int count);

  /// No description provided for @timeHoursAgo.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{1 hr ago} other{{count} hr ago}}'**
  String timeHoursAgo(int count);

  /// No description provided for @timeDaysAgo.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{1 day ago} other{{count} days ago}}'**
  String timeDaysAgo(int count);

  /// No description provided for @elapsedSeconds.
  ///
  /// In en, this message translates to:
  /// **'{seconds}s'**
  String elapsedSeconds(String seconds);

  /// No description provided for @elapsedMinutes.
  ///
  /// In en, this message translates to:
  /// **'{minutes}m {seconds}s'**
  String elapsedMinutes(String minutes, String seconds);

  /// No description provided for @elapsedHours.
  ///
  /// In en, this message translates to:
  /// **'{hours}h {minutes}m'**
  String elapsedHours(String hours, String minutes);

  /// No description provided for @taskDoneLabel.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get taskDoneLabel;

  /// No description provided for @taskStatusPending.
  ///
  /// In en, this message translates to:
  /// **'Pending'**
  String get taskStatusPending;

  /// No description provided for @taskStatusRunning.
  ///
  /// In en, this message translates to:
  /// **'Running'**
  String get taskStatusRunning;

  /// No description provided for @taskStatusCompleted.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get taskStatusCompleted;

  /// No description provided for @taskStatusCancelled.
  ///
  /// In en, this message translates to:
  /// **'Cancelled'**
  String get taskStatusCancelled;

  /// No description provided for @taskStatusFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed'**
  String get taskStatusFailed;

  /// No description provided for @taskRemaining.
  ///
  /// In en, this message translates to:
  /// **'remaining'**
  String get taskRemaining;

  /// No description provided for @taskPhasePrepare.
  ///
  /// In en, this message translates to:
  /// **'Preparing'**
  String get taskPhasePrepare;

  /// No description provided for @taskPhaseProcess.
  ///
  /// In en, this message translates to:
  /// **'Processing'**
  String get taskPhaseProcess;

  /// No description provided for @taskPhaseVerify.
  ///
  /// In en, this message translates to:
  /// **'Checking'**
  String get taskPhaseVerify;

  /// No description provided for @taskPhaseSave.
  ///
  /// In en, this message translates to:
  /// **'Saving'**
  String get taskPhaseSave;

  /// No description provided for @taskPhaseDone.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get taskPhaseDone;

  /// No description provided for @taskPhaseItems.
  ///
  /// In en, this message translates to:
  /// **'{done} of {total}'**
  String taskPhaseItems(int done, int total);

  /// No description provided for @taskProgressLabel.
  ///
  /// In en, this message translates to:
  /// **'{phase} — {percent}%'**
  String taskProgressLabel(String phase, int percent);

  /// No description provided for @taskSavedBytes.
  ///
  /// In en, this message translates to:
  /// **'Saved {bytes}'**
  String taskSavedBytes(String bytes);

  /// No description provided for @settingsTitle.
  ///
  /// In en, this message translates to:
  /// **'Settings'**
  String get settingsTitle;

  /// No description provided for @settingsSectionAppearance.
  ///
  /// In en, this message translates to:
  /// **'Appearance'**
  String get settingsSectionAppearance;

  /// No description provided for @settingsSectionLanguage.
  ///
  /// In en, this message translates to:
  /// **'Language & region'**
  String get settingsSectionLanguage;

  /// No description provided for @settingsSectionDefaults.
  ///
  /// In en, this message translates to:
  /// **'Defaults'**
  String get settingsSectionDefaults;

  /// No description provided for @settingsSectionSafety.
  ///
  /// In en, this message translates to:
  /// **'Safety'**
  String get settingsSectionSafety;

  /// No description provided for @settingsSectionAdvanced.
  ///
  /// In en, this message translates to:
  /// **'Advanced settings'**
  String get settingsSectionAdvanced;

  /// No description provided for @advancedToolbar.
  ///
  /// In en, this message translates to:
  /// **'Toolbar'**
  String get advancedToolbar;

  /// No description provided for @advancedToolbarHint.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, other{Tools and their order for each kind · {count} cells}}'**
  String advancedToolbarHint(int count);

  /// No description provided for @advancedSectionPhotos.
  ///
  /// In en, this message translates to:
  /// **'Photos'**
  String get advancedSectionPhotos;

  /// No description provided for @advancedLowQuality.
  ///
  /// In en, this message translates to:
  /// **'Quality down to 1%'**
  String get advancedLowQuality;

  /// No description provided for @advancedLowQualityHint.
  ///
  /// In en, this message translates to:
  /// **'The default minimum is 30%'**
  String get advancedLowQualityHint;

  /// No description provided for @advancedSmallDimensions.
  ///
  /// In en, this message translates to:
  /// **'Dimensions down to 1%'**
  String get advancedSmallDimensions;

  /// No description provided for @advancedSmallDimensionsHint.
  ///
  /// In en, this message translates to:
  /// **'The default minimum is 10%'**
  String get advancedSmallDimensionsHint;

  /// No description provided for @advancedLargeUpscale.
  ///
  /// In en, this message translates to:
  /// **'Upscale large photos'**
  String get advancedLargeUpscale;

  /// No description provided for @advancedLargeUpscaleHint.
  ///
  /// In en, this message translates to:
  /// **'Photos above 24 megapixels take longer.'**
  String get advancedLargeUpscaleHint;

  /// No description provided for @advancedSmallAvif.
  ///
  /// In en, this message translates to:
  /// **'Animated AVIF compression strength'**
  String get advancedSmallAvif;

  /// No description provided for @advancedSmallAvifHint.
  ///
  /// In en, this message translates to:
  /// **'Example, 20 frames at 720p: {time} s, {size}'**
  String advancedSmallAvifHint(String time, String size);

  /// No description provided for @advancedAvifDefault.
  ///
  /// In en, this message translates to:
  /// **'default'**
  String get advancedAvifDefault;

  /// No description provided for @advancedAvifFastest.
  ///
  /// In en, this message translates to:
  /// **'fastest'**
  String get advancedAvifFastest;

  /// No description provided for @advancedAvifStrongest.
  ///
  /// In en, this message translates to:
  /// **'strongest'**
  String get advancedAvifStrongest;

  /// No description provided for @advancedSectionVideo.
  ///
  /// In en, this message translates to:
  /// **'Video'**
  String get advancedSectionVideo;

  /// No description provided for @advancedPhotoModelVideo.
  ///
  /// In en, this message translates to:
  /// **'Upscale videos with the photo model'**
  String get advancedPhotoModelVideo;

  /// No description provided for @advancedPhotoModelVideoCost.
  ///
  /// In en, this message translates to:
  /// **'6 to 15 times slower'**
  String get advancedPhotoModelVideoCost;

  /// No description provided for @advancedSectionInterface.
  ///
  /// In en, this message translates to:
  /// **'Interface'**
  String get advancedSectionInterface;

  /// No description provided for @advancedHaptics.
  ///
  /// In en, this message translates to:
  /// **'Haptics'**
  String get advancedHaptics;

  /// No description provided for @toolbarKindPhoto.
  ///
  /// In en, this message translates to:
  /// **'Photo'**
  String get toolbarKindPhoto;

  /// No description provided for @toolbarKindVideo.
  ///
  /// In en, this message translates to:
  /// **'Video'**
  String get toolbarKindVideo;

  /// No description provided for @toolbarKindAnimated.
  ///
  /// In en, this message translates to:
  /// **'Animated'**
  String get toolbarKindAnimated;

  /// No description provided for @toolbarPreview.
  ///
  /// In en, this message translates to:
  /// **'The bar in the viewer'**
  String get toolbarPreview;

  /// No description provided for @toolbarSlots.
  ///
  /// In en, this message translates to:
  /// **'Bar cells'**
  String get toolbarSlots;

  /// No description provided for @toolbarShown.
  ///
  /// In en, this message translates to:
  /// **'Shown, in order'**
  String get toolbarShown;

  /// No description provided for @toolbarHidden.
  ///
  /// In en, this message translates to:
  /// **'Hidden'**
  String get toolbarHidden;

  /// No description provided for @toolbarOnBar.
  ///
  /// In en, this message translates to:
  /// **'Bar'**
  String get toolbarOnBar;

  /// No description provided for @toolbarReset.
  ///
  /// In en, this message translates to:
  /// **'Default order'**
  String get toolbarReset;

  /// No description provided for @toolbarHide.
  ///
  /// In en, this message translates to:
  /// **'Hide {tool}'**
  String toolbarHide(String tool);

  /// No description provided for @toolbarShow.
  ///
  /// In en, this message translates to:
  /// **'Show {tool}'**
  String toolbarShow(String tool);

  /// No description provided for @toolbarEarlier.
  ///
  /// In en, this message translates to:
  /// **'Move {tool} earlier'**
  String toolbarEarlier(String tool);

  /// No description provided for @toolbarLater.
  ///
  /// In en, this message translates to:
  /// **'Move {tool} later'**
  String toolbarLater(String tool);

  /// No description provided for @settingsLargeVideoUpscale.
  ///
  /// In en, this message translates to:
  /// **'Upscale large videos'**
  String get settingsLargeVideoUpscale;

  /// No description provided for @settingsLargeVideoUpscaleHint.
  ///
  /// In en, this message translates to:
  /// **'Upscaling videos above 720p takes longer and usually adds little detail.'**
  String get settingsLargeVideoUpscaleHint;

  /// No description provided for @settingsSectionAbout.
  ///
  /// In en, this message translates to:
  /// **'About'**
  String get settingsSectionAbout;

  /// No description provided for @settingsLanguage.
  ///
  /// In en, this message translates to:
  /// **'Language'**
  String get settingsLanguage;

  /// No description provided for @settingsLanguageSystem.
  ///
  /// In en, this message translates to:
  /// **'System'**
  String get settingsLanguageSystem;

  /// No description provided for @settingsTheme.
  ///
  /// In en, this message translates to:
  /// **'Appearance'**
  String get settingsTheme;

  /// No description provided for @settingsThemeSystem.
  ///
  /// In en, this message translates to:
  /// **'System'**
  String get settingsThemeSystem;

  /// No description provided for @settingsThemeLight.
  ///
  /// In en, this message translates to:
  /// **'Light'**
  String get settingsThemeLight;

  /// No description provided for @settingsThemeDark.
  ///
  /// In en, this message translates to:
  /// **'Dark'**
  String get settingsThemeDark;

  /// No description provided for @settingsLangArabic.
  ///
  /// In en, this message translates to:
  /// **'Arabic'**
  String get settingsLangArabic;

  /// No description provided for @settingsLangEnglish.
  ///
  /// In en, this message translates to:
  /// **'English'**
  String get settingsLangEnglish;

  /// No description provided for @settingsDefaultFormat.
  ///
  /// In en, this message translates to:
  /// **'Default format'**
  String get settingsDefaultFormat;

  /// No description provided for @settingsDefaultQuality.
  ///
  /// In en, this message translates to:
  /// **'Default quality'**
  String get settingsDefaultQuality;

  /// No description provided for @settingsTrashRetention.
  ///
  /// In en, this message translates to:
  /// **'Trash retention'**
  String get settingsTrashRetention;

  /// No description provided for @settingsTrashDays.
  ///
  /// In en, this message translates to:
  /// **'{days,plural, =1{1 day} other{{days} days}}'**
  String settingsTrashDays(int days);

  /// No description provided for @settingsTrashCell.
  ///
  /// In en, this message translates to:
  /// **'Trash'**
  String get settingsTrashCell;

  /// No description provided for @settingsTrashCellDesc.
  ///
  /// In en, this message translates to:
  /// **'Recently replaced items'**
  String get settingsTrashCellDesc;

  /// No description provided for @settingsAbout.
  ///
  /// In en, this message translates to:
  /// **'About'**
  String get settingsAbout;

  /// No description provided for @settingsLicenses.
  ///
  /// In en, this message translates to:
  /// **'Open-source licenses'**
  String get settingsLicenses;

  /// No description provided for @settingsVersion.
  ///
  /// In en, this message translates to:
  /// **'Version'**
  String get settingsVersion;

  /// No description provided for @qualityLightning.
  ///
  /// In en, this message translates to:
  /// **'Lightning'**
  String get qualityLightning;

  /// No description provided for @qualityLightningDesc.
  ///
  /// In en, this message translates to:
  /// **'Fastest, lowest quality'**
  String get qualityLightningDesc;

  /// No description provided for @qualityBalanced.
  ///
  /// In en, this message translates to:
  /// **'Balanced'**
  String get qualityBalanced;

  /// No description provided for @qualityBalancedDesc.
  ///
  /// In en, this message translates to:
  /// **'Recommended'**
  String get qualityBalancedDesc;

  /// No description provided for @qualityHighest.
  ///
  /// In en, this message translates to:
  /// **'Highest'**
  String get qualityHighest;

  /// No description provided for @qualityHighestDesc.
  ///
  /// In en, this message translates to:
  /// **'Slowest, best quality'**
  String get qualityHighestDesc;

  /// No description provided for @formatAuto.
  ///
  /// In en, this message translates to:
  /// **'Auto'**
  String get formatAuto;

  /// No description provided for @formatAutoDesc.
  ///
  /// In en, this message translates to:
  /// **'Best for your device'**
  String get formatAutoDesc;

  /// No description provided for @formatAutoResolved.
  ///
  /// In en, this message translates to:
  /// **'Auto · {format}'**
  String formatAutoResolved(String format);

  /// No description provided for @formatAvifDesc.
  ///
  /// In en, this message translates to:
  /// **'Smallest, modern format'**
  String get formatAvifDesc;

  /// No description provided for @formatHeicDesc.
  ///
  /// In en, this message translates to:
  /// **'Similar quality, smaller size'**
  String get formatHeicDesc;

  /// No description provided for @formatWebpDesc.
  ///
  /// In en, this message translates to:
  /// **'Smaller than JPEG, broadly supported'**
  String get formatWebpDesc;

  /// No description provided for @formatJpegDesc.
  ///
  /// In en, this message translates to:
  /// **'Works on every device'**
  String get formatJpegDesc;

  /// No description provided for @formatPngDesc.
  ///
  /// In en, this message translates to:
  /// **'Lossless — keeps transparency, larger files'**
  String get formatPngDesc;

  /// No description provided for @aboutTitle.
  ///
  /// In en, this message translates to:
  /// **'About Hayn'**
  String get aboutTitle;

  /// No description provided for @aboutTagline.
  ///
  /// In en, this message translates to:
  /// **'Photo and video tools are basics of any device. They shouldn\'t sit behind a subscription or an ad. Hayn is completely free: every feature, for everyone, with no ads, subscriptions or limits. It runs on your device without internet, so its work never depends on someone else\'s server.'**
  String get aboutTagline;

  /// No description provided for @aboutSourceCode.
  ///
  /// In en, this message translates to:
  /// **'Source code'**
  String get aboutSourceCode;

  /// No description provided for @aboutSourceCodeDesc.
  ///
  /// In en, this message translates to:
  /// **'Open to read, modify, and build'**
  String get aboutSourceCodeDesc;

  /// No description provided for @aboutLicenseLine.
  ///
  /// In en, this message translates to:
  /// **'Licensed under GPL-3.0'**
  String get aboutLicenseLine;

  /// No description provided for @aboutPrivacyPolicy.
  ///
  /// In en, this message translates to:
  /// **'Privacy policy'**
  String get aboutPrivacyPolicy;

  /// No description provided for @onboardingWelcomeTitle.
  ///
  /// In en, this message translates to:
  /// **'Welcome to Hayn'**
  String get onboardingWelcomeTitle;

  /// No description provided for @onboardingWelcomeMessage.
  ///
  /// In en, this message translates to:
  /// **'An app to compress and edit photos and videos.'**
  String get onboardingWelcomeMessage;

  /// No description provided for @onboardingPrivacyTitle.
  ///
  /// In en, this message translates to:
  /// **'Works offline'**
  String get onboardingPrivacyTitle;

  /// No description provided for @onboardingPrivacyMessage.
  ///
  /// In en, this message translates to:
  /// **'All processing happens on your device.'**
  String get onboardingPrivacyMessage;

  /// No description provided for @onboardingPermissionTitle.
  ///
  /// In en, this message translates to:
  /// **'Access to your photos'**
  String get onboardingPermissionTitle;

  /// No description provided for @onboardingPermissionMessage.
  ///
  /// In en, this message translates to:
  /// **'Browse and edit your photos and videos.'**
  String get onboardingPermissionMessage;

  /// No description provided for @onboardingContinue.
  ///
  /// In en, this message translates to:
  /// **'Continue'**
  String get onboardingContinue;

  /// No description provided for @onboardingGetStarted.
  ///
  /// In en, this message translates to:
  /// **'Get started'**
  String get onboardingGetStarted;

  /// No description provided for @errorUnknown.
  ///
  /// In en, this message translates to:
  /// **'Something went wrong.'**
  String get errorUnknown;

  /// No description provided for @errorFileAccess.
  ///
  /// In en, this message translates to:
  /// **'Could not access file.'**
  String get errorFileAccess;

  /// No description provided for @errorPermission.
  ///
  /// In en, this message translates to:
  /// **'Permission denied.'**
  String get errorPermission;

  /// No description provided for @errorEncoding.
  ///
  /// In en, this message translates to:
  /// **'Encoding failed.'**
  String get errorEncoding;

  /// No description provided for @errorCancelled.
  ///
  /// In en, this message translates to:
  /// **'Cancelled.'**
  String get errorCancelled;

  /// No description provided for @metaDimensions.
  ///
  /// In en, this message translates to:
  /// **'Dimensions'**
  String get metaDimensions;

  /// No description provided for @metaSize.
  ///
  /// In en, this message translates to:
  /// **'Size'**
  String get metaSize;

  /// No description provided for @metaDuration.
  ///
  /// In en, this message translates to:
  /// **'Duration'**
  String get metaDuration;

  /// No description provided for @metaLocation.
  ///
  /// In en, this message translates to:
  /// **'Location'**
  String get metaLocation;

  /// No description provided for @metaFormat.
  ///
  /// In en, this message translates to:
  /// **'Format'**
  String get metaFormat;

  /// No description provided for @metaMegapixels.
  ///
  /// In en, this message translates to:
  /// **'Resolution'**
  String get metaMegapixels;

  /// No description provided for @metaTechnical.
  ///
  /// In en, this message translates to:
  /// **'Technical details'**
  String get metaTechnical;

  /// No description provided for @metaCamera.
  ///
  /// In en, this message translates to:
  /// **'Camera'**
  String get metaCamera;

  /// No description provided for @metaLens.
  ///
  /// In en, this message translates to:
  /// **'Lens'**
  String get metaLens;

  /// No description provided for @metaExposure.
  ///
  /// In en, this message translates to:
  /// **'Exposure'**
  String get metaExposure;

  /// No description provided for @metaIso.
  ///
  /// In en, this message translates to:
  /// **'ISO'**
  String get metaIso;

  /// No description provided for @metaBitrate.
  ///
  /// In en, this message translates to:
  /// **'Bit rate'**
  String get metaBitrate;

  /// No description provided for @metaFrames.
  ///
  /// In en, this message translates to:
  /// **'Frames'**
  String get metaFrames;

  /// No description provided for @metaCodec.
  ///
  /// In en, this message translates to:
  /// **'Codec'**
  String get metaCodec;

  /// No description provided for @metaFrameRate.
  ///
  /// In en, this message translates to:
  /// **'Frame rate'**
  String get metaFrameRate;

  /// No description provided for @metaOpenInMaps.
  ///
  /// In en, this message translates to:
  /// **'Open in Maps'**
  String get metaOpenInMaps;

  /// No description provided for @metaBitDepth.
  ///
  /// In en, this message translates to:
  /// **'Bit depth'**
  String get metaBitDepth;

  /// No description provided for @metaTransparency.
  ///
  /// In en, this message translates to:
  /// **'Transparency'**
  String get metaTransparency;

  /// No description provided for @metaDynamicRange.
  ///
  /// In en, this message translates to:
  /// **'Dynamic range'**
  String get metaDynamicRange;

  /// No description provided for @bitDepthBits.
  ///
  /// In en, this message translates to:
  /// **'{n}-bit'**
  String bitDepthBits(int n);

  /// No description provided for @commonYes.
  ///
  /// In en, this message translates to:
  /// **'Yes'**
  String get commonYes;

  /// No description provided for @commonNo.
  ///
  /// In en, this message translates to:
  /// **'No'**
  String get commonNo;

  /// No description provided for @assetDetailDone.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get assetDetailDone;

  /// No description provided for @assetDetailComingSoon.
  ///
  /// In en, this message translates to:
  /// **'{name} — coming in next phase'**
  String assetDetailComingSoon(String name);

  /// No description provided for @actionShare.
  ///
  /// In en, this message translates to:
  /// **'Share'**
  String get actionShare;

  /// No description provided for @actionDuplicate.
  ///
  /// In en, this message translates to:
  /// **'Duplicate'**
  String get actionDuplicate;

  /// No description provided for @actionMoreTitle.
  ///
  /// In en, this message translates to:
  /// **'Options'**
  String get actionMoreTitle;

  /// No description provided for @deleteConfirmTitle.
  ///
  /// In en, this message translates to:
  /// **'Delete from device?'**
  String get deleteConfirmTitle;

  /// No description provided for @deleteConfirmMessage.
  ///
  /// In en, this message translates to:
  /// **'This removes it from your gallery. Your device may keep it in Recently Deleted for 30 days.'**
  String get deleteConfirmMessage;

  /// No description provided for @deleteDone.
  ///
  /// In en, this message translates to:
  /// **'Deleted'**
  String get deleteDone;

  /// No description provided for @duplicateDone.
  ///
  /// In en, this message translates to:
  /// **'Duplicated'**
  String get duplicateDone;

  /// No description provided for @actionFailed.
  ///
  /// In en, this message translates to:
  /// **'The action couldn\'t be completed'**
  String get actionFailed;

  /// No description provided for @shareLimitTitle.
  ///
  /// In en, this message translates to:
  /// **'Share fewer at once'**
  String get shareLimitTitle;

  /// No description provided for @shareLimitMessage.
  ///
  /// In en, this message translates to:
  /// **'You selected {count} items, but only {cap} can be shared at a time. Share the first {cap}?'**
  String shareLimitMessage(int count, int cap);

  /// No description provided for @shareLimitConfirm.
  ///
  /// In en, this message translates to:
  /// **'Share {cap}'**
  String shareLimitConfirm(int cap);

  /// No description provided for @sharePreparing.
  ///
  /// In en, this message translates to:
  /// **'Preparing to share…'**
  String get sharePreparing;

  /// No description provided for @compressTitle.
  ///
  /// In en, this message translates to:
  /// **'Compress'**
  String get compressTitle;

  /// No description provided for @compressMode.
  ///
  /// In en, this message translates to:
  /// **'Compression'**
  String get compressMode;

  /// No description provided for @compressModeAuto.
  ///
  /// In en, this message translates to:
  /// **'Auto'**
  String get compressModeAuto;

  /// No description provided for @compressModeAdvanced.
  ///
  /// In en, this message translates to:
  /// **'Advanced'**
  String get compressModeAdvanced;

  /// No description provided for @compressSaveModeCopy.
  ///
  /// In en, this message translates to:
  /// **'Save as copy'**
  String get compressSaveModeCopy;

  /// No description provided for @compressSaveModeReplace.
  ///
  /// In en, this message translates to:
  /// **'Replace original'**
  String get compressSaveModeReplace;

  /// No description provided for @compressReplaceAndroidHint.
  ///
  /// In en, this message translates to:
  /// **'Frees the space — the original moves to Trash'**
  String get compressReplaceAndroidHint;

  /// No description provided for @compressReplaceIosHint.
  ///
  /// In en, this message translates to:
  /// **'Frees the space — the original moves to Recently Deleted'**
  String get compressReplaceIosHint;

  /// No description provided for @compressFormat.
  ///
  /// In en, this message translates to:
  /// **'Format'**
  String get compressFormat;

  /// No description provided for @compressQuality.
  ///
  /// In en, this message translates to:
  /// **'Quality'**
  String get compressQuality;

  /// No description provided for @compressEstimatedSize.
  ///
  /// In en, this message translates to:
  /// **'Estimated size'**
  String get compressEstimatedSize;

  /// No description provided for @compressEtaLabel.
  ///
  /// In en, this message translates to:
  /// **'Est. time'**
  String get compressEtaLabel;

  /// No description provided for @compressKeepMeta.
  ///
  /// In en, this message translates to:
  /// **'Keep photo info'**
  String get compressKeepMeta;

  /// No description provided for @compressKeepMetaDesc.
  ///
  /// In en, this message translates to:
  /// **'Camera details and location (GPS)'**
  String get compressKeepMetaDesc;

  /// No description provided for @compressKeepTime.
  ///
  /// In en, this message translates to:
  /// **'Keep original time'**
  String get compressKeepTime;

  /// No description provided for @compressKeepTimeDesc.
  ///
  /// In en, this message translates to:
  /// **'Off: the copy takes the current time and appears at the top of the library'**
  String get compressKeepTimeDesc;

  /// No description provided for @compressBitDepth.
  ///
  /// In en, this message translates to:
  /// **'Bit depth'**
  String get compressBitDepth;

  /// No description provided for @compressBitDepthDesc.
  ///
  /// In en, this message translates to:
  /// **'Colour precision per channel'**
  String get compressBitDepthDesc;

  /// No description provided for @compressBitDepthMatch.
  ///
  /// In en, this message translates to:
  /// **'Match'**
  String get compressBitDepthMatch;

  /// No description provided for @compressBitDepthHigher.
  ///
  /// In en, this message translates to:
  /// **'Higher than the original ({n}-bit)'**
  String compressBitDepthHigher(int n);

  /// No description provided for @compressLowQ.
  ///
  /// In en, this message translates to:
  /// **'Lower quality — smaller file'**
  String get compressLowQ;

  /// No description provided for @compressMidQ.
  ///
  /// In en, this message translates to:
  /// **'Balanced'**
  String get compressMidQ;

  /// No description provided for @compressHighQ.
  ///
  /// In en, this message translates to:
  /// **'Near-original — larger file'**
  String get compressHighQ;

  /// No description provided for @compressQueued.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{Compression task queued} other{{count} compression tasks queued}}'**
  String compressQueued(int count);

  /// No description provided for @surgicalBefore.
  ///
  /// In en, this message translates to:
  /// **'Original'**
  String get surgicalBefore;

  /// No description provided for @surgicalAfter.
  ///
  /// In en, this message translates to:
  /// **'Replacement'**
  String get surgicalAfter;

  /// No description provided for @surgicalSaved.
  ///
  /// In en, this message translates to:
  /// **'Saved'**
  String get surgicalSaved;

  /// No description provided for @surgicalConfirm.
  ///
  /// In en, this message translates to:
  /// **'Confirm replace'**
  String get surgicalConfirm;

  /// No description provided for @surgicalPreserved.
  ///
  /// In en, this message translates to:
  /// **'Preserved'**
  String get surgicalPreserved;

  /// No description provided for @surgicalPreservedFilename.
  ///
  /// In en, this message translates to:
  /// **'Filename'**
  String get surgicalPreservedFilename;

  /// No description provided for @surgicalPreservedCaptureDate.
  ///
  /// In en, this message translates to:
  /// **'Capture date'**
  String get surgicalPreservedCaptureDate;

  /// No description provided for @surgicalPreservedGps.
  ///
  /// In en, this message translates to:
  /// **'Location (GPS)'**
  String get surgicalPreservedGps;

  /// No description provided for @surgicalPreservedAllMeta.
  ///
  /// In en, this message translates to:
  /// **'All image data'**
  String get surgicalPreservedAllMeta;

  /// No description provided for @surgicalPreservedOrder.
  ///
  /// In en, this message translates to:
  /// **'Library order'**
  String get surgicalPreservedOrder;

  /// No description provided for @surgicalPreservedAlbumsTags.
  ///
  /// In en, this message translates to:
  /// **'Albums, folder & tags'**
  String get surgicalPreservedAlbumsTags;

  /// No description provided for @surgicalIosBadge.
  ///
  /// In en, this message translates to:
  /// **'Delete & create'**
  String get surgicalIosBadge;

  /// No description provided for @surgicalIosHint.
  ///
  /// In en, this message translates to:
  /// **'May appear in \"Recently Added\" — timeline order preserved.'**
  String get surgicalIosHint;

  /// No description provided for @surgicalAndroidBadge.
  ///
  /// In en, this message translates to:
  /// **'In place'**
  String get surgicalAndroidBadge;

  /// No description provided for @surgicalAndroidHint.
  ///
  /// In en, this message translates to:
  /// **'Stays in place — same album, folder, tags and order are kept, and the space is freed.'**
  String get surgicalAndroidHint;

  /// No description provided for @surgicalPreviewOnly.
  ///
  /// In en, this message translates to:
  /// **'Preview ready — replacement turns on in the next update.'**
  String get surgicalPreviewOnly;

  /// No description provided for @surgicalReplacing.
  ///
  /// In en, this message translates to:
  /// **'Replacing…'**
  String get surgicalReplacing;

  /// No description provided for @surgicalReplacedSaved.
  ///
  /// In en, this message translates to:
  /// **'Replaced · saved {size}'**
  String surgicalReplacedSaved(String size);

  /// No description provided for @surgicalCancelled.
  ///
  /// In en, this message translates to:
  /// **'Replacement cancelled — original untouched'**
  String get surgicalCancelled;

  /// No description provided for @surgicalVerifyFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t verify the new image — original kept'**
  String get surgicalVerifyFailed;

  /// No description provided for @surgicalReversible.
  ///
  /// In en, this message translates to:
  /// **'{days,plural, =1{Reversible from Trash for 1 day} other{Reversible from Trash for {days} days}}'**
  String surgicalReversible(int days);

  /// No description provided for @surgicalCompleted.
  ///
  /// In en, this message translates to:
  /// **'Replacement complete'**
  String get surgicalCompleted;

  /// No description provided for @surgicalModeAuto.
  ///
  /// In en, this message translates to:
  /// **'Auto'**
  String get surgicalModeAuto;

  /// No description provided for @surgicalModeAdvanced.
  ///
  /// In en, this message translates to:
  /// **'Advanced'**
  String get surgicalModeAdvanced;

  /// No description provided for @surgicalKeepBackup.
  ///
  /// In en, this message translates to:
  /// **'Keep original in trash'**
  String get surgicalKeepBackup;

  /// No description provided for @surgicalKeepBackupDesc.
  ///
  /// In en, this message translates to:
  /// **'Restore any time before retention ends'**
  String get surgicalKeepBackupDesc;

  /// No description provided for @surgicalSettingsAuto.
  ///
  /// In en, this message translates to:
  /// **'Auto — best balance for your device'**
  String get surgicalSettingsAuto;

  /// No description provided for @surgicalConfirmTitle.
  ///
  /// In en, this message translates to:
  /// **'Replace original?'**
  String get surgicalConfirmTitle;

  /// No description provided for @surgicalConfirmMessage.
  ///
  /// In en, this message translates to:
  /// **'The original is moved to trash and reversible for the configured retention period.'**
  String get surgicalConfirmMessage;

  /// No description provided for @compressOriginalLabel.
  ///
  /// In en, this message translates to:
  /// **'Original'**
  String get compressOriginalLabel;

  /// No description provided for @compressPreviewLabel.
  ///
  /// In en, this message translates to:
  /// **'Compressed'**
  String get compressPreviewLabel;

  /// No description provided for @compressOriginalFileSize.
  ///
  /// In en, this message translates to:
  /// **'Original file size'**
  String get compressOriginalFileSize;

  /// No description provided for @compressResultFileSize.
  ///
  /// In en, this message translates to:
  /// **'Compressed file size'**
  String get compressResultFileSize;

  /// No description provided for @compressOpenComparison.
  ///
  /// In en, this message translates to:
  /// **'Open comparison'**
  String get compressOpenComparison;

  /// No description provided for @compressComputing.
  ///
  /// In en, this message translates to:
  /// **'Compressing…'**
  String get compressComputing;

  /// No description provided for @compressPreviewFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t compress this image'**
  String get compressPreviewFailed;

  /// No description provided for @viewerUnshowable.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t show this image'**
  String get viewerUnshowable;

  /// No description provided for @formatNoteNoAlpha.
  ///
  /// In en, this message translates to:
  /// **'Without transparency'**
  String get formatNoteNoAlpha;

  /// No description provided for @formatNoteNoHdr.
  ///
  /// In en, this message translates to:
  /// **'Without HDR'**
  String get formatNoteNoHdr;

  /// No description provided for @formatNoteNoAlphaNoHdr.
  ///
  /// In en, this message translates to:
  /// **'Without transparency or HDR'**
  String get formatNoteNoAlphaNoHdr;

  /// No description provided for @stripMetadataQueued.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{Metadata removal queued} other{{count} metadata removals queued}}'**
  String stripMetadataQueued(int count);

  /// No description provided for @stripNothingFound.
  ///
  /// In en, this message translates to:
  /// **'No removable metadata in this image'**
  String get stripNothingFound;

  /// No description provided for @stripHeicUnsupported.
  ///
  /// In en, this message translates to:
  /// **'This format can\'t be cleaned without re-encoding.'**
  String get stripHeicUnsupported;

  /// No description provided for @playbackUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Playback unavailable'**
  String get playbackUnavailable;

  /// No description provided for @cropApplied.
  ///
  /// In en, this message translates to:
  /// **'Saving the crop'**
  String get cropApplied;

  /// No description provided for @cropExportTitle.
  ///
  /// In en, this message translates to:
  /// **'Save options'**
  String get cropExportTitle;

  /// No description provided for @cropSaveModeOriginal.
  ///
  /// In en, this message translates to:
  /// **'Edit original'**
  String get cropSaveModeOriginal;

  /// No description provided for @cropSaveModeCopy.
  ///
  /// In en, this message translates to:
  /// **'Save as copy'**
  String get cropSaveModeCopy;

  /// No description provided for @cropReplaceOriginalIosHint.
  ///
  /// In en, this message translates to:
  /// **'Updates in place for JPEG & HEIC — reversible in Photos'**
  String get cropReplaceOriginalIosHint;

  /// No description provided for @cropReplaceOriginalAndroidHint.
  ///
  /// In en, this message translates to:
  /// **'Updates the original in place — a backup is kept in Trash'**
  String get cropReplaceOriginalAndroidHint;

  /// No description provided for @cropRotateCw.
  ///
  /// In en, this message translates to:
  /// **'Rotate right'**
  String get cropRotateCw;

  /// No description provided for @cropRotateCcw.
  ///
  /// In en, this message translates to:
  /// **'Rotate left'**
  String get cropRotateCcw;

  /// No description provided for @cropFlipH.
  ///
  /// In en, this message translates to:
  /// **'Flip horizontal'**
  String get cropFlipH;

  /// No description provided for @cropFlipV.
  ///
  /// In en, this message translates to:
  /// **'Flip vertical'**
  String get cropFlipV;

  /// No description provided for @cropReset.
  ///
  /// In en, this message translates to:
  /// **'Reset'**
  String get cropReset;

  /// No description provided for @cropHandleRight.
  ///
  /// In en, this message translates to:
  /// **'Right crop handle'**
  String get cropHandleRight;

  /// No description provided for @cropHandleLeft.
  ///
  /// In en, this message translates to:
  /// **'Left crop handle'**
  String get cropHandleLeft;

  /// No description provided for @cropHandleTop.
  ///
  /// In en, this message translates to:
  /// **'Top crop handle'**
  String get cropHandleTop;

  /// No description provided for @cropHandleBottom.
  ///
  /// In en, this message translates to:
  /// **'Bottom crop handle'**
  String get cropHandleBottom;

  /// No description provided for @cropRatioFree.
  ///
  /// In en, this message translates to:
  /// **'Free'**
  String get cropRatioFree;

  /// No description provided for @cropRatioOriginal.
  ///
  /// In en, this message translates to:
  /// **'Original'**
  String get cropRatioOriginal;

  /// No description provided for @removeAudioQueued.
  ///
  /// In en, this message translates to:
  /// **'Saving without sound'**
  String get removeAudioQueued;

  /// No description provided for @trimActionLabel.
  ///
  /// In en, this message translates to:
  /// **'Save trimmed clip'**
  String get trimActionLabel;

  /// No description provided for @trimQueued.
  ///
  /// In en, this message translates to:
  /// **'Saving trimmed clip'**
  String get trimQueued;

  /// No description provided for @cropVideoQueued.
  ///
  /// In en, this message translates to:
  /// **'Saving cropped video'**
  String get cropVideoQueued;

  /// No description provided for @trashTitle.
  ///
  /// In en, this message translates to:
  /// **'Trash'**
  String get trashTitle;

  /// No description provided for @trashEmptyAction.
  ///
  /// In en, this message translates to:
  /// **'Empty'**
  String get trashEmptyAction;

  /// No description provided for @trashEmptyStateTitle.
  ///
  /// In en, this message translates to:
  /// **'Trash is empty'**
  String get trashEmptyStateTitle;

  /// No description provided for @trashEmptyStateMessage.
  ///
  /// In en, this message translates to:
  /// **'{days,plural, =1{Backed-up originals stay here for 1 day. Restore any time before they vanish.} other{Backed-up originals stay here for {days} days. Restore any time before they vanish.}}'**
  String trashEmptyStateMessage(int days);

  /// No description provided for @trashRetentionBanner.
  ///
  /// In en, this message translates to:
  /// **'{days,plural, =1{Items in trash are gone after 1 day. Restore brings them back.} other{Items in trash are gone after {days} days. Restore brings them back.}}'**
  String trashRetentionBanner(int days);

  /// No description provided for @trashConfirmEmpty.
  ///
  /// In en, this message translates to:
  /// **'Empty trash?'**
  String get trashConfirmEmpty;

  /// No description provided for @trashConfirmEmptyMsg.
  ///
  /// In en, this message translates to:
  /// **'This permanently deletes all items in the trash. The current library is unaffected.'**
  String get trashConfirmEmptyMsg;

  /// No description provided for @trashConfirmEmptyAll.
  ///
  /// In en, this message translates to:
  /// **'Empty all'**
  String get trashConfirmEmptyAll;

  /// No description provided for @trashConfirmDelete.
  ///
  /// In en, this message translates to:
  /// **'Delete permanently?'**
  String get trashConfirmDelete;

  /// No description provided for @trashConfirmDeleteMsg.
  ///
  /// In en, this message translates to:
  /// **'{filename} will be erased forever.'**
  String trashConfirmDeleteMsg(String filename);

  /// No description provided for @trashRestored.
  ///
  /// In en, this message translates to:
  /// **'Restored {filename}'**
  String trashRestored(String filename);

  /// No description provided for @trashDaysLeft.
  ///
  /// In en, this message translates to:
  /// **'{days,plural, =0{Expires today} =1{1 day left} other{{days} days left}}'**
  String trashDaysLeft(int days);

  /// No description provided for @trashRestoreTooltip.
  ///
  /// In en, this message translates to:
  /// **'Restore'**
  String get trashRestoreTooltip;

  /// No description provided for @trashDeleteForeverTooltip.
  ///
  /// In en, this message translates to:
  /// **'Delete forever'**
  String get trashDeleteForeverTooltip;

  /// No description provided for @audioStartSeparation.
  ///
  /// In en, this message translates to:
  /// **'Remove music'**
  String get audioStartSeparation;

  /// No description provided for @audioCompareResult.
  ///
  /// In en, this message translates to:
  /// **'Compare result'**
  String get audioCompareResult;

  /// No description provided for @audioOriginalLabel.
  ///
  /// In en, this message translates to:
  /// **'Original'**
  String get audioOriginalLabel;

  /// No description provided for @audioOriginalDesc.
  ///
  /// In en, this message translates to:
  /// **'Music + speech & SFX'**
  String get audioOriginalDesc;

  /// No description provided for @audioVocalsOnly.
  ///
  /// In en, this message translates to:
  /// **'Without music'**
  String get audioVocalsOnly;

  /// No description provided for @audioVocalsOnlyDesc.
  ///
  /// In en, this message translates to:
  /// **'Speech, SFX & ambient kept'**
  String get audioVocalsOnlyDesc;

  /// No description provided for @audioNewBadge.
  ///
  /// In en, this message translates to:
  /// **'NEW'**
  String get audioNewBadge;

  /// No description provided for @audioDiscardRedo.
  ///
  /// In en, this message translates to:
  /// **'Discard and start over'**
  String get audioDiscardRedo;

  /// No description provided for @audioPickFile.
  ///
  /// In en, this message translates to:
  /// **'Choose audio file'**
  String get audioPickFile;

  /// No description provided for @audioProcessing.
  ///
  /// In en, this message translates to:
  /// **'Removing music…'**
  String get audioProcessing;

  /// No description provided for @audioShareResult.
  ///
  /// In en, this message translates to:
  /// **'Share'**
  String get audioShareResult;

  /// No description provided for @audioSavedToLibrary.
  ///
  /// In en, this message translates to:
  /// **'Saved to library'**
  String get audioSavedToLibrary;

  /// No description provided for @audioFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not remove music from this file'**
  String get audioFailed;

  /// No description provided for @animatedRange.
  ///
  /// In en, this message translates to:
  /// **'Range'**
  String get animatedRange;

  /// No description provided for @animatedLength.
  ///
  /// In en, this message translates to:
  /// **'Length'**
  String get animatedLength;

  /// No description provided for @animatedFormat.
  ///
  /// In en, this message translates to:
  /// **'Format'**
  String get animatedFormat;

  /// No description provided for @animatedFrameRate.
  ///
  /// In en, this message translates to:
  /// **'Frame rate'**
  String get animatedFrameRate;

  /// No description provided for @animatedFpsUnit.
  ///
  /// In en, this message translates to:
  /// **'fps'**
  String get animatedFpsUnit;

  /// No description provided for @animatedSize.
  ///
  /// In en, this message translates to:
  /// **'Size'**
  String get animatedSize;

  /// No description provided for @animatedEstimatedSize.
  ///
  /// In en, this message translates to:
  /// **'Estimated size'**
  String get animatedEstimatedSize;

  /// No description provided for @animatedExport.
  ///
  /// In en, this message translates to:
  /// **'Export'**
  String get animatedExport;

  /// No description provided for @animatedExportQueued.
  ///
  /// In en, this message translates to:
  /// **'Animated export queued'**
  String get animatedExportQueued;

  /// No description provided for @photoFraming.
  ///
  /// In en, this message translates to:
  /// **'Crop and position'**
  String get photoFraming;

  /// No description provided for @photoHorizontalPosition.
  ///
  /// In en, this message translates to:
  /// **'Horizontal position'**
  String get photoHorizontalPosition;

  /// No description provided for @photoVerticalPosition.
  ///
  /// In en, this message translates to:
  /// **'Vertical position'**
  String get photoVerticalPosition;

  /// No description provided for @photoTiming.
  ///
  /// In en, this message translates to:
  /// **'Timing and order'**
  String get photoTiming;

  /// No description provided for @photoHold.
  ///
  /// In en, this message translates to:
  /// **'Duration per photo'**
  String get photoHold;

  /// No description provided for @photoSecondsField.
  ///
  /// In en, this message translates to:
  /// **'Duration in seconds'**
  String get photoSecondsField;

  /// No description provided for @photoSeconds.
  ///
  /// In en, this message translates to:
  /// **'{value} s'**
  String photoSeconds(String value);

  /// No description provided for @photoPosition.
  ///
  /// In en, this message translates to:
  /// **'Photo {index} of {count}'**
  String photoPosition(int index, int count);

  /// No description provided for @photoNumber.
  ///
  /// In en, this message translates to:
  /// **'Photo {index}'**
  String photoNumber(int index);

  /// No description provided for @photoCustom.
  ///
  /// In en, this message translates to:
  /// **'Custom…'**
  String get photoCustom;

  /// No description provided for @photoUseDefault.
  ///
  /// In en, this message translates to:
  /// **'Use default duration'**
  String get photoUseDefault;

  /// No description provided for @photoDefaultValue.
  ///
  /// In en, this message translates to:
  /// **'Default · {value}'**
  String photoDefaultValue(String value);

  /// No description provided for @photoAdd.
  ///
  /// In en, this message translates to:
  /// **'Add photos'**
  String get photoAdd;

  /// No description provided for @photoChoose.
  ///
  /// In en, this message translates to:
  /// **'Choose photos'**
  String get photoChoose;

  /// No description provided for @photoPlay.
  ///
  /// In en, this message translates to:
  /// **'Play preview'**
  String get photoPlay;

  /// No description provided for @photoPause.
  ///
  /// In en, this message translates to:
  /// **'Pause preview'**
  String get photoPause;

  /// No description provided for @photoCanvas.
  ///
  /// In en, this message translates to:
  /// **'Canvas'**
  String get photoCanvas;

  /// No description provided for @photoResolution.
  ///
  /// In en, this message translates to:
  /// **'Long edge'**
  String get photoResolution;

  /// No description provided for @photoGifStep.
  ///
  /// In en, this message translates to:
  /// **'GIF timing uses 0.01-second steps.'**
  String get photoGifStep;

  /// No description provided for @photoTimeRange.
  ///
  /// In en, this message translates to:
  /// **'Enter 0.01–655.35 seconds.'**
  String get photoTimeRange;

  /// No description provided for @photoInputFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not read photo {index} for this animation.'**
  String photoInputFailed(int index);

  /// No description provided for @photoEncodeFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not encode the {format} animation.'**
  String photoEncodeFailed(String format);

  /// No description provided for @photoVerifyFailed.
  ///
  /// In en, this message translates to:
  /// **'The exported dimensions or frame timing did not match your settings.'**
  String get photoVerifyFailed;

  /// No description provided for @photoSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save the animation to your library.'**
  String get photoSaveFailed;

  /// No description provided for @photoMemoryFailed.
  ///
  /// In en, this message translates to:
  /// **'This animation exceeds available memory. Choose a smaller size or fewer photos.'**
  String get photoMemoryFailed;

  /// No description provided for @photoAlbumEmpty.
  ///
  /// In en, this message translates to:
  /// **'No photos available'**
  String get photoAlbumEmpty;

  /// No description provided for @animatedPhotosExportQueued.
  ///
  /// In en, this message translates to:
  /// **'Animated photo export queued'**
  String get animatedPhotosExportQueued;

  /// No description provided for @animatedReorderHint.
  ///
  /// In en, this message translates to:
  /// **'Hold & drag to reorder'**
  String get animatedReorderHint;

  /// No description provided for @animatedFramesCount.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{1 frame} other{{count} frames}}'**
  String animatedFramesCount(int count);

  /// No description provided for @animatedLoop.
  ///
  /// In en, this message translates to:
  /// **'Loop'**
  String get animatedLoop;

  /// No description provided for @animatedLoopDesc.
  ///
  /// In en, this message translates to:
  /// **'Plays continuously when supported'**
  String get animatedLoopDesc;

  /// No description provided for @animatedSelectAtLeast2.
  ///
  /// In en, this message translates to:
  /// **'Select at least 2 photos to create an animation.'**
  String get animatedSelectAtLeast2;

  /// No description provided for @animatedSlideshow.
  ///
  /// In en, this message translates to:
  /// **'Slideshow pace'**
  String get animatedSlideshow;

  /// No description provided for @animatedSmooth.
  ///
  /// In en, this message translates to:
  /// **'Smooth motion'**
  String get animatedSmooth;

  /// No description provided for @animatedStandard.
  ///
  /// In en, this message translates to:
  /// **'Standard'**
  String get animatedStandard;

  /// No description provided for @stillOriginalSize.
  ///
  /// In en, this message translates to:
  /// **'Original size'**
  String get stillOriginalSize;

  /// No description provided for @stillExtract.
  ///
  /// In en, this message translates to:
  /// **'Extract image'**
  String get stillExtract;

  /// No description provided for @stillSaveCount.
  ///
  /// In en, this message translates to:
  /// **'Save ({count})'**
  String stillSaveCount(int count);

  /// No description provided for @stillPlayVideo.
  ///
  /// In en, this message translates to:
  /// **'Play video'**
  String get stillPlayVideo;

  /// No description provided for @audioRemainingSeconds.
  ///
  /// In en, this message translates to:
  /// **'About {seconds} s remaining'**
  String audioRemainingSeconds(int seconds);

  /// No description provided for @stillCustomize.
  ///
  /// In en, this message translates to:
  /// **'Customize export'**
  String get stillCustomize;

  /// No description provided for @stillFramePosition.
  ///
  /// In en, this message translates to:
  /// **'Image {index} of {count}'**
  String stillFramePosition(int index, int count);

  /// No description provided for @stillFrameReadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not read the selected image.'**
  String get stillFrameReadFailed;

  /// No description provided for @stillFrameEncodeFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not encode the image in the selected format.'**
  String get stillFrameEncodeFailed;

  /// No description provided for @stillFrameSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save the image to the library.'**
  String get stillFrameSaveFailed;

  /// No description provided for @stillHdrUnsupported.
  ///
  /// In en, this message translates to:
  /// **'Image extraction from HDR media is unavailable.'**
  String get stillHdrUnsupported;

  /// No description provided for @framesSavingCount.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{Saving 1 image…} other{Saving {count} images…}}'**
  String framesSavingCount(int count);

  /// No description provided for @videoEditQueued.
  ///
  /// In en, this message translates to:
  /// **'Saving video'**
  String get videoEditQueued;

  /// No description provided for @videoEditClear.
  ///
  /// In en, this message translates to:
  /// **'Clear {tool}'**
  String videoEditClear(String tool);

  /// No description provided for @videoOpenFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not open video'**
  String get videoOpenFailed;

  /// No description provided for @videoSourceMissing.
  ///
  /// In en, this message translates to:
  /// **'This video is missing from the photo library.'**
  String get videoSourceMissing;

  /// No description provided for @videoSourceAccess.
  ///
  /// In en, this message translates to:
  /// **'Hayn cannot access this video. Check its Photos access in Settings.'**
  String get videoSourceAccess;

  /// No description provided for @videoSourceCloud.
  ///
  /// In en, this message translates to:
  /// **'Download this video from iCloud before editing.'**
  String get videoSourceCloud;

  /// No description provided for @videoSourceDownloadFailed.
  ///
  /// In en, this message translates to:
  /// **'The iCloud download failed. Check your connection and try again.'**
  String get videoSourceDownloadFailed;

  /// No description provided for @videoSourcePhotosUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Photos could not provide the current version of this video.'**
  String get videoSourcePhotosUnavailable;

  /// No description provided for @videoSourceComposition.
  ///
  /// In en, this message translates to:
  /// **'Photos needs to export this edited video before Hayn can open it as a file.'**
  String get videoSourceComposition;

  /// No description provided for @videoSourceReadFailed.
  ///
  /// In en, this message translates to:
  /// **'The video file could not be read.'**
  String get videoSourceReadFailed;

  /// No description provided for @videoSourceChanged.
  ///
  /// In en, this message translates to:
  /// **'This video changed in the library. Reopen it to edit the current version.'**
  String get videoSourceChanged;

  /// No description provided for @videoSourceUnsupported.
  ///
  /// In en, this message translates to:
  /// **'Hayn cannot read this video’s structure for editing.'**
  String get videoSourceUnsupported;

  /// No description provided for @videoEditorEngineUnavailable.
  ///
  /// In en, this message translates to:
  /// **'The video editor could not start.'**
  String get videoEditorEngineUnavailable;

  /// No description provided for @videoReviewAction.
  ///
  /// In en, this message translates to:
  /// **'Compare video'**
  String get videoReviewAction;

  /// No description provided for @videoReviewPreparing.
  ///
  /// In en, this message translates to:
  /// **'Preparing video preview'**
  String get videoReviewPreparing;

  /// No description provided for @videoReviewElapsed.
  ///
  /// In en, this message translates to:
  /// **'Elapsed'**
  String get videoReviewElapsed;

  /// No description provided for @videoReviewRemaining.
  ///
  /// In en, this message translates to:
  /// **'Estimated time left'**
  String get videoReviewRemaining;

  /// No description provided for @videoReviewEstimating.
  ///
  /// In en, this message translates to:
  /// **'Estimating…'**
  String get videoReviewEstimating;

  /// No description provided for @videoReviewSample.
  ///
  /// In en, this message translates to:
  /// **'Preview a section'**
  String get videoReviewSample;

  /// No description provided for @videoReviewChangeRange.
  ///
  /// In en, this message translates to:
  /// **'Change preview range'**
  String get videoReviewChangeRange;

  /// No description provided for @videoReviewFull.
  ///
  /// In en, this message translates to:
  /// **'Process full video'**
  String get videoReviewFull;

  /// No description provided for @videoReviewReady.
  ///
  /// In en, this message translates to:
  /// **'Ready to review'**
  String get videoReviewReady;

  /// No description provided for @videoReviewResult.
  ///
  /// In en, this message translates to:
  /// **'Result'**
  String get videoReviewResult;

  /// No description provided for @videoReviewEditSettings.
  ///
  /// In en, this message translates to:
  /// **'Edit settings'**
  String get videoReviewEditSettings;

  /// No description provided for @videoReviewMismatchSave.
  ///
  /// In en, this message translates to:
  /// **'Saving a copy requires a result that matches the settings.'**
  String get videoReviewMismatchSave;

  /// No description provided for @videoReviewRetry.
  ///
  /// In en, this message translates to:
  /// **'Prepare again'**
  String get videoReviewRetry;

  /// No description provided for @videoReviewSeek.
  ///
  /// In en, this message translates to:
  /// **'Video position'**
  String get videoReviewSeek;

  /// No description provided for @videoCompressionNoEncoder.
  ///
  /// In en, this message translates to:
  /// **'This device did not provide a hardware video encoder.'**
  String get videoCompressionNoEncoder;

  /// No description provided for @videoCompressionSettingsFailed.
  ///
  /// In en, this message translates to:
  /// **'Compression settings could not be prepared for this video.'**
  String get videoCompressionSettingsFailed;

  /// No description provided for @videoDownloadAction.
  ///
  /// In en, this message translates to:
  /// **'Download video'**
  String get videoDownloadAction;

  /// No description provided for @videoDownloading.
  ///
  /// In en, this message translates to:
  /// **'Downloading video from iCloud…'**
  String get videoDownloading;

  /// No description provided for @videoEditQueueFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not start saving the video.'**
  String get videoEditQueueFailed;

  /// No description provided for @videoLosslessTooLong.
  ///
  /// In en, this message translates to:
  /// **'This can\'t be done without re-encoding'**
  String get videoLosslessTooLong;

  /// No description provided for @videoLosslessTooLongNote.
  ///
  /// In en, this message translates to:
  /// **'Seriously? A {duration} video on a phone?!'**
  String videoLosslessTooLongNote(String duration);

  /// No description provided for @videoFullscreen.
  ///
  /// In en, this message translates to:
  /// **'Fullscreen'**
  String get videoFullscreen;

  /// No description provided for @videoExitFullscreen.
  ///
  /// In en, this message translates to:
  /// **'Exit fullscreen'**
  String get videoExitFullscreen;

  /// No description provided for @videoPlaybackReadFailed.
  ///
  /// In en, this message translates to:
  /// **'The video file could not be read for playback.'**
  String get videoPlaybackReadFailed;

  /// No description provided for @videoPlaybackDecodeFailed.
  ///
  /// In en, this message translates to:
  /// **'The device player could not open this video file.'**
  String get videoPlaybackDecodeFailed;

  /// No description provided for @videoTrimOrCropFailed.
  ///
  /// In en, this message translates to:
  /// **'The selected trim or crop could not be applied to this video.'**
  String get videoTrimOrCropFailed;

  /// No description provided for @videoEncodingFailed.
  ///
  /// In en, this message translates to:
  /// **'The device encoder could not produce the video with the selected compression settings.'**
  String get videoEncodingFailed;

  /// No description provided for @taskVideoItemsCount.
  ///
  /// In en, this message translates to:
  /// **'{count,plural, =1{1 video} other{{count} videos}}'**
  String taskVideoItemsCount(int count);

  /// No description provided for @taskVideoSource.
  ///
  /// In en, this message translates to:
  /// **'Source video'**
  String get taskVideoSource;

  /// No description provided for @taskVideoTarget.
  ///
  /// In en, this message translates to:
  /// **'Target settings'**
  String get taskVideoTarget;

  /// No description provided for @taskVideoOutput.
  ///
  /// In en, this message translates to:
  /// **'Produced file'**
  String get taskVideoOutput;

  /// No description provided for @taskVideoFormat.
  ///
  /// In en, this message translates to:
  /// **'File extension'**
  String get taskVideoFormat;

  /// No description provided for @taskVideoDuration.
  ///
  /// In en, this message translates to:
  /// **'Video duration'**
  String get taskVideoDuration;

  /// No description provided for @taskVideoFileSize.
  ///
  /// In en, this message translates to:
  /// **'File size'**
  String get taskVideoFileSize;

  /// No description provided for @taskVideoEstimatedSize.
  ///
  /// In en, this message translates to:
  /// **'Estimated file size'**
  String get taskVideoEstimatedSize;

  /// No description provided for @taskVideoSizeChange.
  ///
  /// In en, this message translates to:
  /// **'File size change'**
  String get taskVideoSizeChange;

  /// No description provided for @taskVideoSeconds.
  ///
  /// In en, this message translates to:
  /// **'{value} s'**
  String taskVideoSeconds(String value);

  /// No description provided for @taskVideoFps.
  ///
  /// In en, this message translates to:
  /// **'{value} fps'**
  String taskVideoFps(String value);

  /// No description provided for @taskVideoKbps.
  ///
  /// In en, this message translates to:
  /// **'{value} kbps'**
  String taskVideoKbps(String value);

  /// No description provided for @videoOutputUnreadable.
  ///
  /// In en, this message translates to:
  /// **'Hayn could not read the generated file to verify it. The file was not saved.'**
  String get videoOutputUnreadable;

  /// No description provided for @videoOutputDimensionsMismatch.
  ///
  /// In en, this message translates to:
  /// **'Target dimensions were {expected}. The file came out at {actual}.'**
  String videoOutputDimensionsMismatch(String expected, String actual);

  /// No description provided for @videoOutputDurationMismatch.
  ///
  /// In en, this message translates to:
  /// **'Target duration was {expected}. The file came out at {actual}.'**
  String videoOutputDurationMismatch(String expected, String actual);

  /// No description provided for @videoOutputCodecMismatch.
  ///
  /// In en, this message translates to:
  /// **'Target codec was {expected}. The file used {actual}.'**
  String videoOutputCodecMismatch(String expected, String actual);

  /// No description provided for @videoOutputNotSaved.
  ///
  /// In en, this message translates to:
  /// **'The file was not saved.'**
  String get videoOutputNotSaved;

  /// No description provided for @videoEncoderErrorCode.
  ///
  /// In en, this message translates to:
  /// **'Encoder error {code}'**
  String videoEncoderErrorCode(String code);

  /// No description provided for @videoLibrarySaveFailed.
  ///
  /// In en, this message translates to:
  /// **'The resulting video could not be saved to the library.'**
  String get videoLibrarySaveFailed;

  /// No description provided for @videoEditorTitle.
  ///
  /// In en, this message translates to:
  /// **'Edit video'**
  String get videoEditorTitle;

  /// No description provided for @videoEditorExport.
  ///
  /// In en, this message translates to:
  /// **'Export'**
  String get videoEditorExport;

  /// No description provided for @videoEditorExporting.
  ///
  /// In en, this message translates to:
  /// **'Exporting…'**
  String get videoEditorExporting;

  /// No description provided for @videoEditorStart.
  ///
  /// In en, this message translates to:
  /// **'Start'**
  String get videoEditorStart;

  /// No description provided for @videoEditorEnd.
  ///
  /// In en, this message translates to:
  /// **'End'**
  String get videoEditorEnd;

  /// No description provided for @videoEditorAspectRatio.
  ///
  /// In en, this message translates to:
  /// **'Aspect ratio'**
  String get videoEditorAspectRatio;

  /// No description provided for @videoEditorAspectFree.
  ///
  /// In en, this message translates to:
  /// **'Free'**
  String get videoEditorAspectFree;

  /// No description provided for @videoEditorRemoveLossless.
  ///
  /// In en, this message translates to:
  /// **'Removing sound is lossless — the video stream is copied untouched.'**
  String get videoEditorRemoveLossless;

  /// No description provided for @videoEditorCodec.
  ///
  /// In en, this message translates to:
  /// **'Codec'**
  String get videoEditorCodec;

  /// No description provided for @videoEditorResolution.
  ///
  /// In en, this message translates to:
  /// **'Resolution'**
  String get videoEditorResolution;

  /// No description provided for @videoEditorResolutionOriginal.
  ///
  /// In en, this message translates to:
  /// **'Original'**
  String get videoEditorResolutionOriginal;

  /// A batch failed after saving some or none of its outputs.
  ///
  /// In en, this message translates to:
  /// **'Saved {saved} of {total}. Some items could not be completed; saved results are still available.'**
  String taskIncompleteBatch(int saved, int total);

  /// No description provided for @videoQualityHigh.
  ///
  /// In en, this message translates to:
  /// **'High'**
  String get videoQualityHigh;

  /// No description provided for @videoQualityMedium.
  ///
  /// In en, this message translates to:
  /// **'Medium'**
  String get videoQualityMedium;

  /// No description provided for @videoQualityLow.
  ///
  /// In en, this message translates to:
  /// **'Low'**
  String get videoQualityLow;

  /// No description provided for @videoBatchTitle.
  ///
  /// In en, this message translates to:
  /// **'Process videos'**
  String get videoBatchTitle;

  /// No description provided for @videoBatchCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 video} other{{count} videos}}'**
  String videoBatchCount(int count);

  /// No description provided for @videoBatchAdd.
  ///
  /// In en, this message translates to:
  /// **'Add videos'**
  String get videoBatchAdd;

  /// No description provided for @videoBatchAlreadyCompressed.
  ///
  /// In en, this message translates to:
  /// **'Already compressed'**
  String get videoBatchAlreadyCompressed;

  /// No description provided for @videoBatchEtaUnderMinute.
  ///
  /// In en, this message translates to:
  /// **'Under a minute'**
  String get videoBatchEtaUnderMinute;

  /// No description provided for @videoBatchEtaMinutes.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 minute} other{{count} minutes}}'**
  String videoBatchEtaMinutes(int count);

  /// No description provided for @videoCompressionAdvanced.
  ///
  /// In en, this message translates to:
  /// **'Advanced settings'**
  String get videoCompressionAdvanced;

  /// No description provided for @videoCompressionKeep.
  ///
  /// In en, this message translates to:
  /// **'Keep original'**
  String get videoCompressionKeep;

  /// No description provided for @videoCompressionKeepWithValue.
  ///
  /// In en, this message translates to:
  /// **'Original · {value}'**
  String videoCompressionKeepWithValue(String value);

  /// No description provided for @videoCompressionSourceSize.
  ///
  /// In en, this message translates to:
  /// **'Original size'**
  String get videoCompressionSourceSize;

  /// No description provided for @videoCompressionCustomBitrate.
  ///
  /// In en, this message translates to:
  /// **'Custom bit rate'**
  String get videoCompressionCustomBitrate;

  /// No description provided for @videoBitrate.
  ///
  /// In en, this message translates to:
  /// **'Bit rate'**
  String get videoBitrate;

  /// No description provided for @videoResolution.
  ///
  /// In en, this message translates to:
  /// **'Resolution'**
  String get videoResolution;

  /// No description provided for @videoFrameRate.
  ///
  /// In en, this message translates to:
  /// **'Frame rate'**
  String get videoFrameRate;

  /// No description provided for @videoCompressUnavailable.
  ///
  /// In en, this message translates to:
  /// **'This video can\'t be compressed here'**
  String get videoCompressUnavailable;

  /// No description provided for @videoCompressUnavailableDesc.
  ///
  /// In en, this message translates to:
  /// **'This phone has no hardware encoder for it, or the file couldn\'t be read.'**
  String get videoCompressUnavailableDesc;

  /// No description provided for @videoAudio.
  ///
  /// In en, this message translates to:
  /// **'Audio'**
  String get videoAudio;

  /// No description provided for @toolUpscaleVideo.
  ///
  /// In en, this message translates to:
  /// **'Upscale video'**
  String get toolUpscaleVideo;

  /// No description provided for @videoUpscaleDimensions.
  ///
  /// In en, this message translates to:
  /// **'{source} → {target}{color}'**
  String videoUpscaleDimensions(String source, String target, String color);

  /// No description provided for @videoUpscaleSdr.
  ///
  /// In en, this message translates to:
  /// **' · Converted to SDR'**
  String get videoUpscaleSdr;

  /// No description provided for @videoUpscaleLimit.
  ///
  /// In en, this message translates to:
  /// **'Maximum 1920 pixels and 2.07 megapixels.'**
  String get videoUpscaleLimit;

  /// No description provided for @videoUpscaleFailed.
  ///
  /// In en, this message translates to:
  /// **'The device couldn\'t upscale and export this video.'**
  String get videoUpscaleFailed;

  /// No description provided for @toolUpscale.
  ///
  /// In en, this message translates to:
  /// **'Upscale photo'**
  String get toolUpscale;

  /// No description provided for @upscaleReadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not read the current photo.'**
  String get upscaleReadFailed;

  /// No description provided for @upscaleUnsupported.
  ///
  /// In en, this message translates to:
  /// **'This image format is unsupported for upscaling.'**
  String get upscaleUnsupported;

  /// No description provided for @upscaleAnimated.
  ///
  /// In en, this message translates to:
  /// **'Upscaling supports still photos only.'**
  String get upscaleAnimated;

  /// No description provided for @upscaleTooLarge.
  ///
  /// In en, this message translates to:
  /// **'The upscaled photo would exceed the pixel limit.'**
  String get upscaleTooLarge;

  /// No description provided for @upscaleLimit.
  ///
  /// In en, this message translates to:
  /// **'Upscaling is for photos under 24 megapixels.'**
  String get upscaleLimit;

  /// No description provided for @upscaleEncodeFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not encode the upscaled photo as PNG.'**
  String get upscaleEncodeFailed;

  /// No description provided for @upscaleSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save the upscaled copy to your library.'**
  String get upscaleSaveFailed;

  /// No description provided for @upscaleEngineFailed.
  ///
  /// In en, this message translates to:
  /// **'The upscaling engine could not process the photo.'**
  String get upscaleEngineFailed;

  /// No description provided for @upscaleQueued.
  ///
  /// In en, this message translates to:
  /// **'Upscale task queued'**
  String get upscaleQueued;

  /// No description provided for @upscaleComputing.
  ///
  /// In en, this message translates to:
  /// **'Upscaling…'**
  String get upscaleComputing;

  /// No description provided for @upscaleAfterLabel.
  ///
  /// In en, this message translates to:
  /// **'Upscaled'**
  String get upscaleAfterLabel;
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['ar', 'en'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'ar':
      return AppLocalizationsAr();
    case 'en':
      return AppLocalizationsEn();
  }

  throw FlutterError(
    'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
