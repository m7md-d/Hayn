// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Arabic (`ar`).
class AppLocalizationsAr extends AppLocalizations {
  AppLocalizationsAr([String locale = 'ar']) : super(locale);

  @override
  String get appName => 'هين';

  @override
  String get commonCancel => 'إلغاء';

  @override
  String get commonDone => 'تم';

  @override
  String get commonContinue => 'متابعة';

  @override
  String get commonRetry => 'إعادة المحاولة';

  @override
  String get commonClose => 'إغلاق';

  @override
  String get commonDelete => 'حذف';

  @override
  String get commonSave => 'حفظ';

  @override
  String get commonExport => 'تصدير';

  @override
  String get commonStart => 'ابدأ';

  @override
  String get tabLibrary => 'المكتبة';

  @override
  String get tabTasks => 'المهام';

  @override
  String get tabSettings => 'الإعدادات';

  @override
  String get libraryTitle => 'المكتبة';

  @override
  String get filterAll => 'الكل';

  @override
  String get filterPhotos => 'صور';

  @override
  String get filterVideos => 'فيديو';

  @override
  String get libraryRecents => 'الأحدث';

  @override
  String get libraryAlbumsTitle => 'الألبومات';

  @override
  String get librarySearchAlbums => 'ابحث في الألبومات';

  @override
  String get librarySelectAll => 'تحديد الكل';

  @override
  String get librarySelectMode => 'تحديد';

  @override
  String get librarySelectionClearAll => 'إلغاء التحديد';

  @override
  String get libraryPermissionTitle => 'لم يُمنح إذن الوصول إلى الصور';

  @override
  String get libraryPermissionMessage =>
      'امنح الوصول لتتصفّح صورك وفيديوهاتك وتعالجها.';

  @override
  String get libraryPermissionButton => 'منح الوصول';

  @override
  String get libraryEmptyTitle => 'لا توجد وسائط';

  @override
  String get libraryEmptyMessage => 'لا توجد صور أو فيديوهات في مكتبتك.';

  @override
  String librarySelectedCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count عنصرًا محدّدًا',
      many: '$count عنصرًا محدّدًا',
      few: '$count عناصر محدّدة',
      two: 'عنصران محدّدان',
      one: 'عنصر واحد محدّد',
    );
    return '$_temp0';
  }

  @override
  String get librarySortAndFilter => 'ترتيب وتصفية';

  @override
  String get librarySortBy => 'الترتيب حسب';

  @override
  String get librarySortNewest => 'الأحدث أولاً';

  @override
  String get librarySortOldest => 'الأقدم أولاً';

  @override
  String get librarySortLargest => 'الأكبر حجمًا أولاً';

  @override
  String get librarySortSmallest => 'الأصغر حجمًا أولاً';

  @override
  String get libraryFilterBySize => 'الحجم';

  @override
  String get libraryFilterAnySize => 'أي حجم';

  @override
  String get libraryFilterSmall => 'أقل من 1 ميغابايت';

  @override
  String get libraryFilterMedium => 'بين 1 و 10 ميغابايت';

  @override
  String get libraryFilterLarge => 'أكبر من 10 ميغابايت';

  @override
  String get libraryFilterByFormat => 'الصيغة';

  @override
  String get libraryFilterAnyFormat => 'أي صيغة';

  @override
  String get libraryApplyFilters => 'تطبيق';

  @override
  String get libraryClearFilters => 'مسح';

  @override
  String get selectionCompress => 'ضغط';

  @override
  String get selectionConvert => 'تحويل';

  @override
  String get selectionInfo => 'معلومات';

  @override
  String get selectionStripMetadata => 'تنظيف البيانات';

  @override
  String get selectionSurgical => 'استبدال';

  @override
  String get selectionMore => 'المزيد';

  @override
  String get selectionDelete => 'حذف';

  @override
  String get selectionCancel => 'إلغاء';

  @override
  String get toolsSearch => 'ابحث في الأدوات';

  @override
  String get toolsComingSoon => 'قريبًا';

  @override
  String get toolsCompressGroup => 'ضغط وتحويل';

  @override
  String get toolsEditGroup => 'تعديل وقص';

  @override
  String get toolsAudioGroup => 'الصوت';

  @override
  String get toolsAnimatedGroup => 'المتحرّكة والإطارات';

  @override
  String get toolsPrivacyGroup => 'خصوصية وتنظيف';

  @override
  String get toolCompressMedia => 'ضغط الوسائط';

  @override
  String get toolCompressMediaDesc => 'صورة، فيديو، صوت — أي صيغة';

  @override
  String get toolCompress => 'ضغط';

  @override
  String get toolCompressDesc => 'تقليل حجم الملف';

  @override
  String get toolCrop => 'قص';

  @override
  String get toolCropDesc => 'قص وتدوير';

  @override
  String get toolStripMetadata => 'تنظيف بيانات الصورة';

  @override
  String get toolStripDesc => 'إزالة معلومات الكاميرا والموقع';

  @override
  String get toolSurgicalReplace => 'استبدال جراحي';

  @override
  String get toolSurgicalDesc => 'استبدال الأصل بأمان';

  @override
  String get toolTrim => 'قص';

  @override
  String get toolTrimDesc => 'قص بلا فقد جودة، أو ذكي';

  @override
  String get toolCropVideo => 'قص الحواف';

  @override
  String get toolCropVideoDesc => 'اقطع حواف الإطار';

  @override
  String get toolCompressVideo => 'ضغط';

  @override
  String get toolCompressVideoDesc => 'تقليل حجم الفيديو';

  @override
  String get toolRemoveAudio => 'إزالة الصوت';

  @override
  String get removeAudioConfirmMessage => 'سيُحفظ الفيديو بدون صوت.';

  @override
  String get removeAudioConfirmAction => 'حفظ بدون صوت';

  @override
  String get videoMute => 'كتم الصوت';

  @override
  String get videoUnmute => 'إلغاء كتم الصوت';

  @override
  String get playbackPlay => 'تشغيل';

  @override
  String get playbackPause => 'إيقاف مؤقت';

  @override
  String get playbackPosition => 'الموقع الحالي';

  @override
  String get trashPreview => 'معاينة';

  @override
  String get toolSeparateMusic => 'إزالة الموسيقى';

  @override
  String get toolSeparateDesc => 'إزالة الموسيقى، إبقاء الأصوات';

  @override
  String get toolAnimateFromVideo => 'فيديو إلى متحرّكة';

  @override
  String get toolAnimateFromVideoDesc => 'حوّل مقطعًا إلى متحرّكة (GIF / WebP)';

  @override
  String get toolAnimateFromPhotos => 'صور إلى متحرّكة';

  @override
  String get toolAnimateFromPhotosDesc => 'اجمع صورًا في صورة متحرّكة';

  @override
  String get tasksTitle => 'المهام';

  @override
  String get tasksEmptyTitle => 'لا توجد مهام نشطة';

  @override
  String get tasksEmptyMessage => 'ابدأ مهمة من المكتبة أو الأدوات.';

  @override
  String get tasksFilterAll => 'الكل';

  @override
  String get tasksFilterRunning => 'جارية';

  @override
  String get tasksFilterDone => 'مكتملة';

  @override
  String get tasksFilterFailed => 'فاشلة';

  @override
  String get tasksClearCompleted => 'مسح السجل';

  @override
  String get tasksClearAll => 'مسح الكل';

  @override
  String get discardChanges => 'تجاهل التغييرات';

  @override
  String get discardChangesMessage => 'سيتم فقد أي تغييرات لم يتم حفظها.';

  @override
  String get taskCancelButton => 'إلغاء';

  @override
  String get taskRetryButton => 'إعادة المحاولة';

  @override
  String get taskPauseButton => 'إيقاف';

  @override
  String get taskResumeButton => 'استئناف';

  @override
  String get taskStatusPaused => 'متوقفة';

  @override
  String get taskPausedNoSpace => 'مساحة التخزين غير كافية';

  @override
  String get taskEmptyRecentlyDeleted => 'فرّغ «المحذوفة مؤخرًا» في الصور';

  @override
  String taskNotFound(int count) {
    return 'تعذّر العثور على $count';
  }

  @override
  String get taskViewOutputButton => 'عرض';

  @override
  String taskItemsCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count صورة',
      many: '$count صورة',
      few: '$count صور',
      two: 'صورتان',
      one: 'صورة واحدة',
    );
    return '$_temp0';
  }

  @override
  String get taskOpenError => 'تعذّر فتح الناتج';

  @override
  String get taskRemove => 'إزالة';

  @override
  String get taskTimeTaken => 'المدة المستغرقة';

  @override
  String get taskQueuedLabel => 'أُضيفت';

  @override
  String get taskOutputDeleted => 'الناتج لم يعد موجودًا على الجهاز';

  @override
  String get timeJustNow => 'الآن';

  @override
  String timeMinutesAgo(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'قبل $count دقيقة',
      many: 'قبل $count دقيقة',
      few: 'قبل $count دقائق',
      two: 'قبل دقيقتين',
      one: 'قبل دقيقة',
    );
    return '$_temp0';
  }

  @override
  String timeHoursAgo(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'قبل $count ساعة',
      many: 'قبل $count ساعة',
      few: 'قبل $count ساعات',
      two: 'قبل ساعتين',
      one: 'قبل ساعة',
    );
    return '$_temp0';
  }

  @override
  String timeDaysAgo(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'قبل $count يومًا',
      many: 'قبل $count يومًا',
      few: 'قبل $count أيام',
      two: 'قبل يومين',
      one: 'قبل يوم',
    );
    return '$_temp0';
  }

  @override
  String elapsedSeconds(String seconds) {
    return '$seconds ث';
  }

  @override
  String elapsedMinutes(String minutes, String seconds) {
    return '$minutes د $seconds ث';
  }

  @override
  String elapsedHours(String hours, String minutes) {
    return '$hours س $minutes د';
  }

  @override
  String get taskDoneLabel => 'اكتمل';

  @override
  String get taskStatusPending => 'بالانتظار';

  @override
  String get taskStatusRunning => 'جارية';

  @override
  String get taskStatusCompleted => 'اكتملت';

  @override
  String get taskStatusCancelled => 'ملغاة';

  @override
  String get taskStatusFailed => 'فشلت';

  @override
  String get taskRemaining => 'متبقّية';

  @override
  String get taskPhasePrepare => 'تجهيز';

  @override
  String get taskPhaseProcess => 'معالجة';

  @override
  String get taskPhaseVerify => 'تحقّق';

  @override
  String get taskPhaseSave => 'حفظ';

  @override
  String get taskPhaseDone => 'اكتمل';

  @override
  String taskPhaseItems(int done, int total) {
    return '$done من $total';
  }

  @override
  String taskProgressLabel(String phase, int percent) {
    return '$phase — $percent٪';
  }

  @override
  String taskSavedBytes(String bytes) {
    return 'وُفّر $bytes';
  }

  @override
  String get settingsTitle => 'الإعدادات';

  @override
  String get settingsSectionAppearance => 'المظهر';

  @override
  String get settingsSectionLanguage => 'اللغة والمنطقة';

  @override
  String get settingsSectionDefaults => 'الافتراضيات';

  @override
  String get settingsSectionSafety => 'الأمان';

  @override
  String get settingsSectionAdvanced => 'الإعدادات المتقدمة';

  @override
  String get advancedToolbar => 'شريط الأدوات';

  @override
  String advancedToolbarHint(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'الأدوات وترتيبها لكل نوع · $count خانة',
      few: 'الأدوات وترتيبها لكل نوع · $count خانات',
    );
    return '$_temp0';
  }

  @override
  String get advancedSectionPhotos => 'الصور';

  @override
  String get advancedLowQuality => 'جودة الضغط حتى 1٪';

  @override
  String get advancedLowQualityHint => 'الحد الأدنى الافتراضي 30٪';

  @override
  String get advancedSmallDimensions => 'الأبعاد حتى 1٪';

  @override
  String get advancedSmallDimensionsHint => 'الحد الأدنى الافتراضي 10٪';

  @override
  String get advancedLargeUpscale => 'رفع الدقة للصور الكبيرة';

  @override
  String get advancedLargeUpscaleHint =>
      'الصور فوق 24 ميقابكسل تستغرق وقتًا أطول.';

  @override
  String get advancedSmallAvif => 'قوة ضغط صور AVIF المتحركة';

  @override
  String advancedSmallAvifHint(String time, String size) {
    return 'مثال، 20 إطارًا بدقة 720p: $time ث، $size';
  }

  @override
  String get advancedAvifDefault => 'الافتراضي';

  @override
  String get advancedAvifFastest => 'أسرع ضغط';

  @override
  String get advancedAvifStrongest => 'أقوى ضغط';

  @override
  String get advancedSectionVideo => 'الفيديو';

  @override
  String get advancedPhotoModelVideo => 'رفع دقة الفيديو بنموذج الصور';

  @override
  String get advancedPhotoModelVideoCost => 'أبطأ بـ6 إلى 15 مرة';

  @override
  String get advancedSectionInterface => 'الواجهة';

  @override
  String get advancedHaptics => 'الاهتزاز';

  @override
  String get toolbarKindPhoto => 'صورة';

  @override
  String get toolbarKindVideo => 'فيديو';

  @override
  String get toolbarKindAnimated => 'متحرّكة';

  @override
  String get toolbarPreview => 'شكل الشريط في العارض';

  @override
  String get toolbarSlots => 'خانات الشريط';

  @override
  String get toolbarShown => 'الظاهرة بالترتيب';

  @override
  String get toolbarHidden => 'المخفية';

  @override
  String get toolbarOnBar => 'الشريط';

  @override
  String get toolbarReset => 'الترتيب الافتراضي';

  @override
  String toolbarHide(String tool) {
    return 'إخفاء $tool';
  }

  @override
  String toolbarShow(String tool) {
    return 'إظهار $tool';
  }

  @override
  String toolbarEarlier(String tool) {
    return 'تقديم $tool';
  }

  @override
  String toolbarLater(String tool) {
    return 'تأخير $tool';
  }

  @override
  String get settingsLargeVideoUpscale => 'رفع الدقة للفيديوهات الكبيرة';

  @override
  String get settingsLargeVideoUpscaleHint =>
      'رفع دقة الفيديوهات فوق 720p يستغرق وقتًا أطول، وغالبًا يكون التحسّن محدودًا.';

  @override
  String get settingsSectionAbout => 'حول التطبيق';

  @override
  String get settingsLanguage => 'اللغة';

  @override
  String get settingsLanguageSystem => 'لغة النظام';

  @override
  String get settingsTheme => 'السمة';

  @override
  String get settingsThemeSystem => 'تلقائي';

  @override
  String get settingsThemeLight => 'فاتح';

  @override
  String get settingsThemeDark => 'داكن';

  @override
  String get settingsLangArabic => 'العربية';

  @override
  String get settingsLangEnglish => 'الإنجليزية';

  @override
  String get settingsDefaultFormat => 'الصيغة الافتراضية';

  @override
  String get settingsDefaultQuality => 'الجودة الافتراضية';

  @override
  String get settingsTrashRetention => 'مدة الاحتفاظ في سلة المهملات';

  @override
  String settingsTrashDays(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: '$days يومًا',
      many: '$days يومًا',
      few: '$days أيام',
      two: 'يومان',
      one: 'يوم واحد',
    );
    return '$_temp0';
  }

  @override
  String get settingsTrashCell => 'سلة المهملات';

  @override
  String get settingsTrashCellDesc => 'العناصر المستبدلة مؤخّرًا';

  @override
  String get settingsAbout => 'حول التطبيق';

  @override
  String get settingsLicenses => 'تراخيص المكتبات المفتوحة المصدر';

  @override
  String get settingsVersion => 'الإصدار';

  @override
  String get qualityLightning => 'خاطف';

  @override
  String get qualityLightningDesc => 'الأسرع، أقل جودة';

  @override
  String get qualityBalanced => 'متوازن';

  @override
  String get qualityBalancedDesc => 'موصى به';

  @override
  String get qualityHighest => 'الأعلى';

  @override
  String get qualityHighestDesc => 'الأبطأ، أعلى جودة';

  @override
  String get formatAuto => 'تلقائي';

  @override
  String get formatAutoDesc => 'الأنسب لجهازك';

  @override
  String formatAutoResolved(String format) {
    return 'تلقائي · $format';
  }

  @override
  String get formatAvifDesc => 'الأصغر حجمًا، صيغة حديثة';

  @override
  String get formatHeicDesc => 'جودة قريبة بحجم أصغر';

  @override
  String get formatWebpDesc => 'أصغر من JPEG، مدعوم في كثير من البرامج';

  @override
  String get formatJpegDesc => 'يعمل على كل جهاز';

  @override
  String get formatPngDesc => 'بلا فقد — يحفظ الشفافية، ملفات أكبر';

  @override
  String get aboutTitle => 'عن هين';

  @override
  String get aboutTagline =>
      'أدوات الصور والفيديو من أساسيات أي جهاز، ولا ينبغي أن تُحجب خلف اشتراك أو إعلان. هين مجاني بالكامل: كل مزاياه متاحة للجميع، بلا إعلانات ولا اشتراكات ولا قيود. ويعمل على جهازك دون إنترنت، فلا يتوقف عمله على خادم أحد.';

  @override
  String get aboutSourceCode => 'الشيفرة المصدرية';

  @override
  String get aboutSourceCodeDesc => 'متاحة للقراءة والتعديل والبناء';

  @override
  String get aboutLicenseLine => 'مرخَّص تحت GPL-3.0';

  @override
  String get aboutPrivacyPolicy => 'سياسة الخصوصية';

  @override
  String get onboardingWelcomeTitle => 'أهلًا بك في هين';

  @override
  String get onboardingWelcomeMessage =>
      'تطبيق لضغط الصور والفيديوهات وتعديلها.';

  @override
  String get onboardingPrivacyTitle => 'يعمل دون إنترنت';

  @override
  String get onboardingPrivacyMessage => 'المعالجة كلها على جهازك.';

  @override
  String get onboardingPermissionTitle => 'الوصول إلى صورك';

  @override
  String get onboardingPermissionMessage =>
      'لاستعراض صورك وفيديوهاتك وتعديلها.';

  @override
  String get onboardingContinue => 'متابعة';

  @override
  String get onboardingGetStarted => 'هيا نبدأ';

  @override
  String get errorUnknown => 'حدث خطأ غير متوقّع.';

  @override
  String get errorFileAccess => 'تعذّر الوصول إلى الملف.';

  @override
  String get errorPermission => 'الإذن مرفوض.';

  @override
  String get errorEncoding => 'فشل الترميز.';

  @override
  String get errorCancelled => 'تم الإلغاء.';

  @override
  String get metaDimensions => 'الأبعاد';

  @override
  String get metaSize => 'الحجم';

  @override
  String get metaDuration => 'المدة';

  @override
  String get metaLocation => 'الموقع';

  @override
  String get metaFormat => 'الصيغة';

  @override
  String get metaMegapixels => 'الدقة';

  @override
  String get metaTechnical => 'تفاصيل تقنية';

  @override
  String get metaCamera => 'الكاميرا';

  @override
  String get metaLens => 'العدسة';

  @override
  String get metaExposure => 'التعريض';

  @override
  String get metaIso => 'ISO';

  @override
  String get metaBitrate => 'معدّل البِت';

  @override
  String get metaFrames => 'الإطارات';

  @override
  String get metaCodec => 'الترميز';

  @override
  String get metaFrameRate => 'معدّل الإطارات';

  @override
  String get metaOpenInMaps => 'افتح في الخرائط';

  @override
  String get metaBitDepth => 'عمق البت';

  @override
  String get metaTransparency => 'الشفافية';

  @override
  String get metaDynamicRange => 'النطاق الديناميكي';

  @override
  String bitDepthBits(int n) {
    return '$n-بت';
  }

  @override
  String get commonYes => 'نعم';

  @override
  String get commonNo => 'لا';

  @override
  String get assetDetailDone => 'تم';

  @override
  String assetDetailComingSoon(String name) {
    return '$name — قريبًا في المرحلة التالية';
  }

  @override
  String get actionShare => 'مشاركة';

  @override
  String get actionDuplicate => 'استنساخ';

  @override
  String get actionMoreTitle => 'خيارات';

  @override
  String get deleteConfirmTitle => 'حذف من الجهاز؟';

  @override
  String get deleteConfirmMessage =>
      'سيُحذف من معرضك. قد يحتفظ به جهازك في «المحذوفة مؤخرًا» لمدة 30 يومًا.';

  @override
  String get deleteDone => 'تم الحذف';

  @override
  String get duplicateDone => 'تم الاستنساخ';

  @override
  String get actionFailed => 'تعذّر تنفيذ العملية';

  @override
  String get shareLimitTitle => 'شارك عددًا أقل دفعة واحدة';

  @override
  String shareLimitMessage(int count, int cap) {
    return 'حدّدت $count عنصرًا، لكن يمكن مشاركة $cap فقط في المرة. مشاركة أول $cap فقط؟';
  }

  @override
  String shareLimitConfirm(int cap) {
    return 'شارك $cap';
  }

  @override
  String get sharePreparing => 'جارٍ التحضير للمشاركة…';

  @override
  String get compressTitle => 'ضغط';

  @override
  String get compressMode => 'وضع الضغط';

  @override
  String get compressModeAuto => 'تلقائي';

  @override
  String get compressModeAdvanced => 'متقدّم';

  @override
  String get compressSaveModeCopy => 'حفظ كنسخة';

  @override
  String get compressSaveModeReplace => 'استبدال الأصل';

  @override
  String get compressReplaceAndroidHint =>
      'يوفّر المساحة، ويُنقل الأصل إلى سلة المهملات';

  @override
  String get compressReplaceIosHint =>
      'يوفّر المساحة، ويُنقل الأصل إلى «المحذوفة مؤخرًا»';

  @override
  String get compressFormat => 'الصيغة';

  @override
  String get compressQuality => 'الجودة';

  @override
  String get compressEstimatedSize => 'الحجم المتوقّع';

  @override
  String get compressEtaLabel => 'الوقت المقدّر';

  @override
  String get compressKeepMeta => 'الاحتفاظ بمعلومات الصورة';

  @override
  String get compressKeepMetaDesc => 'بيانات الكاميرا والموقع (GPS)';

  @override
  String get compressKeepTime => 'الاحتفاظ بالوقت الأصلي';

  @override
  String get compressKeepTimeDesc =>
      'عند إيقافه تأخذ النسخة الوقت الحالي، فتظهر في أعلى المكتبة';

  @override
  String get compressBitDepth => 'عمق البت';

  @override
  String get compressBitDepthDesc => 'دقة الألوان لكل قناة';

  @override
  String get compressBitDepthMatch => 'مطابق';

  @override
  String compressBitDepthHigher(int n) {
    return 'أعلى من الأصل ($n-بت)';
  }

  @override
  String get compressLowQ => 'جودة أقل — حجم أصغر';

  @override
  String get compressMidQ => 'متوازن';

  @override
  String get compressHighQ => 'أقرب إلى الأصل — حجم أكبر';

  @override
  String compressQueued(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'أُضيفت $count مهمة ضغط',
      many: 'أُضيفت $count مهمة ضغط',
      few: 'أُضيفت $count مهام ضغط',
      two: 'أُضيفت مهمتا ضغط',
      one: 'أُضيفت مهمة ضغط',
    );
    return '$_temp0';
  }

  @override
  String get surgicalBefore => 'الأصل';

  @override
  String get surgicalAfter => 'البديل';

  @override
  String get surgicalSaved => 'التوفير';

  @override
  String get surgicalConfirm => 'تأكيد الاستبدال';

  @override
  String get surgicalPreserved => 'محفوظ';

  @override
  String get surgicalPreservedFilename => 'اسم الملف';

  @override
  String get surgicalPreservedCaptureDate => 'تاريخ الالتقاط';

  @override
  String get surgicalPreservedGps => 'الموقع (GPS)';

  @override
  String get surgicalPreservedAllMeta => 'كل بيانات الصورة';

  @override
  String get surgicalPreservedOrder => 'ترتيب المكتبة';

  @override
  String get surgicalPreservedAlbumsTags => 'الألبومات والمجلّد والوسوم';

  @override
  String get surgicalIosBadge => 'حذف وإنشاء';

  @override
  String get surgicalIosHint =>
      'قد تظهر في «المضافة حديثًا» — الترتيب الزمني محفوظ.';

  @override
  String get surgicalAndroidBadge => 'في المكان';

  @override
  String get surgicalAndroidHint =>
      'تبقى في مكانها — نفس الألبوم والمجلّد والوسوم والترتيب، وتُحرَّر المساحة.';

  @override
  String get surgicalPreviewOnly =>
      'المعاينة جاهزة — الاستبدال يُفعّل في التحديث القادم.';

  @override
  String get surgicalReplacing => 'جارٍ الاستبدال…';

  @override
  String surgicalReplacedSaved(String size) {
    return 'تم الاستبدال · وُفِّر $size';
  }

  @override
  String get surgicalCancelled => 'أُلغِي الاستبدال — الأصل لم يُمَس';

  @override
  String get surgicalVerifyFailed =>
      'تعذّر التحقّق من الصورة الجديدة — أبقينا الأصل';

  @override
  String surgicalReversible(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: 'قابل للاستعادة من سلة المهملات لمدة $days يومًا',
      many: 'قابل للاستعادة من سلة المهملات لمدة $days يومًا',
      few: 'قابل للاستعادة من سلة المهملات لمدة $days أيام',
      two: 'قابل للاستعادة من سلة المهملات ليومين',
      one: 'قابل للاستعادة من سلة المهملات ليوم واحد',
    );
    return '$_temp0';
  }

  @override
  String get surgicalCompleted => 'اكتمل الاستبدال';

  @override
  String get surgicalModeAuto => 'تلقائي';

  @override
  String get surgicalModeAdvanced => 'متقدّم';

  @override
  String get surgicalKeepBackup => 'الاحتفاظ بالأصل في سلة المهملات';

  @override
  String get surgicalKeepBackupDesc => 'يمكنك استعادته قبل انتهاء مدة الاحتفاظ';

  @override
  String get surgicalSettingsAuto => 'تلقائي — أفضل توازن لجهازك';

  @override
  String get surgicalConfirmTitle => 'استبدال الأصل؟';

  @override
  String get surgicalConfirmMessage =>
      'ينتقل الأصل إلى سلة المهملات ويمكن استعادته خلال مدة الاحتفاظ المضبوطة.';

  @override
  String get compressOriginalLabel => 'الأصل';

  @override
  String get compressPreviewLabel => 'بعد الضغط';

  @override
  String get compressOriginalFileSize => 'حجم الملف الأصلي';

  @override
  String get compressResultFileSize => 'حجم الملف بعد الضغط';

  @override
  String get compressOpenComparison => 'افتح المقارنة';

  @override
  String get compressComputing => 'جارٍ الضغط…';

  @override
  String get compressPreviewFailed => 'تعذّر ضغط هذه الصورة';

  @override
  String get viewerUnshowable => 'تعذّر عرض هذه الصورة';

  @override
  String get formatNoteNoAlpha => 'بدون شفافية';

  @override
  String get formatNoteNoHdr => 'بدون HDR';

  @override
  String get formatNoteNoAlphaNoHdr => 'بدون شفافية أو HDR';

  @override
  String stripMetadataQueued(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'أُضيفت مهمة إزالة البيانات الوصفية لـ $count صورة',
      many: 'أُضيفت مهمة إزالة البيانات الوصفية لـ $count صورة',
      few: 'أُضيفت مهمة إزالة البيانات الوصفية لـ $count صور',
      two: 'أُضيفت مهمة إزالة البيانات الوصفية لصورتين',
      one: 'أُضيفت مهمة إزالة البيانات الوصفية',
    );
    return '$_temp0';
  }

  @override
  String get stripNothingFound =>
      'لا توجد بيانات وصفية قابلة للإزالة في هذه الصورة';

  @override
  String get stripHeicUnsupported =>
      'لا يمكن تنظيف هذه الصيغة دون إعادة ترميز.';

  @override
  String get playbackUnavailable => 'تعذّر التشغيل';

  @override
  String get cropApplied => 'جارٍ حفظ القص';

  @override
  String get cropExportTitle => 'خيارات الحفظ';

  @override
  String get cropSaveModeOriginal => 'تعديل الأصل';

  @override
  String get cropSaveModeCopy => 'حفظ كنسخة';

  @override
  String get cropReplaceOriginalIosHint =>
      'تعديل مباشر لصيغ JPEG وHEIC مع إمكانية الرجوع للأصل';

  @override
  String get cropReplaceOriginalAndroidHint =>
      'يحدّث الأصل في مكانه مع حفظ نسخة احتياطية في سلة المهملات';

  @override
  String get cropRotateCw => 'تدوير لليمين';

  @override
  String get cropRotateCcw => 'تدوير لليسار';

  @override
  String get cropFlipH => 'قلب أفقي';

  @override
  String get cropFlipV => 'قلب رأسي';

  @override
  String get cropReset => 'إعادة تعيين';

  @override
  String get cropHandleRight => 'معالج القص الأيمن';

  @override
  String get cropHandleLeft => 'معالج القص الأيسر';

  @override
  String get cropHandleTop => 'معالج القص العلوي';

  @override
  String get cropHandleBottom => 'معالج القص السفلي';

  @override
  String get cropRatioFree => 'حر';

  @override
  String get cropRatioOriginal => 'الأصل';

  @override
  String get removeAudioQueued => 'جارٍ الحفظ بدون صوت';

  @override
  String get trimActionLabel => 'احفظ المقطع المقصوص';

  @override
  String get trimQueued => 'جارٍ حفظ المقطع المقصوص';

  @override
  String get cropVideoQueued => 'جارٍ حفظ الفيديو المقصوص';

  @override
  String get trashTitle => 'سلة المهملات';

  @override
  String get trashEmptyAction => 'إفراغ';

  @override
  String get trashEmptyStateTitle => 'السلة فارغة';

  @override
  String trashEmptyStateMessage(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other:
          'النسخ الاحتياطية للأصول تبقى هنا لمدة $days يومًا. استعدها قبل أن تختفي.',
      many:
          'النسخ الاحتياطية للأصول تبقى هنا لمدة $days يومًا. استعدها قبل أن تختفي.',
      few:
          'النسخ الاحتياطية للأصول تبقى هنا لمدة $days أيام. استعدها قبل أن تختفي.',
      two: 'النسخ الاحتياطية للأصول تبقى هنا لمدة يومين. استعدها قبل أن تختفي.',
      one:
          'النسخ الاحتياطية للأصول تبقى هنا لمدة يوم واحد. استعدها قبل أن تختفي.',
    );
    return '$_temp0';
  }

  @override
  String trashRetentionBanner(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other:
          'العناصر في السلة تُحذف بعد $days يومًا. الاستعادة تُرجعها للمكتبة.',
      many:
          'العناصر في السلة تُحذف بعد $days يومًا. الاستعادة تُرجعها للمكتبة.',
      few: 'العناصر في السلة تُحذف بعد $days أيام. الاستعادة تُرجعها للمكتبة.',
      two: 'العناصر في السلة تُحذف بعد يومين. الاستعادة تُرجعها للمكتبة.',
      one: 'العناصر في السلة تُحذف بعد يوم واحد. الاستعادة تُرجعها للمكتبة.',
    );
    return '$_temp0';
  }

  @override
  String get trashConfirmEmpty => 'إفراغ السلة؟';

  @override
  String get trashConfirmEmptyMsg =>
      'ستُحذف كل عناصر السلة نهائيًا، ولن تتأثر المكتبة.';

  @override
  String get trashConfirmEmptyAll => 'إفراغ الكل';

  @override
  String get trashConfirmDelete => 'حذف نهائي؟';

  @override
  String trashConfirmDeleteMsg(String filename) {
    return 'سيُحذف $filename نهائيًا.';
  }

  @override
  String trashRestored(String filename) {
    return 'تمت استعادة $filename';
  }

  @override
  String trashDaysLeft(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: '$days يومًا متبقّيًا',
      many: '$days يومًا متبقّيًا',
      few: '$days أيام متبقّية',
      two: 'يومان متبقّيان',
      one: 'يوم واحد متبقٍّ',
      zero: 'ينتهي اليوم',
    );
    return '$_temp0';
  }

  @override
  String get trashRestoreTooltip => 'استعادة';

  @override
  String get trashDeleteForeverTooltip => 'حذف نهائي';

  @override
  String get audioStartSeparation => 'إزالة الموسيقى';

  @override
  String get audioCompareResult => 'مقارنة النتيجة';

  @override
  String get audioOriginalLabel => 'الأصلي';

  @override
  String get audioOriginalDesc => 'موسيقى + كلام ومؤثرات';

  @override
  String get audioVocalsOnly => 'بدون موسيقى';

  @override
  String get audioVocalsOnlyDesc => 'الحوار والمؤثرات والبيئة محفوظة';

  @override
  String get audioNewBadge => 'جديد';

  @override
  String get audioDiscardRedo => 'تجاهل النتيجة والبدء من جديد';

  @override
  String get audioPickFile => 'اختيار ملف صوتي';

  @override
  String get audioProcessing => 'جارٍ إزالة الموسيقى…';

  @override
  String get audioShareResult => 'مشاركة';

  @override
  String get audioSavedToLibrary => 'حُفظ في المكتبة';

  @override
  String get audioFailed => 'تعذّرت إزالة الموسيقى من هذا الملف';

  @override
  String get animatedRange => 'النطاق';

  @override
  String get animatedLength => 'الطول';

  @override
  String get animatedFormat => 'الصيغة';

  @override
  String get animatedFrameRate => 'معدّل الإطارات';

  @override
  String get animatedFpsUnit => 'إطار/ث';

  @override
  String get animatedSize => 'الحجم';

  @override
  String get animatedEstimatedSize => 'الحجم المتوقّع';

  @override
  String get animatedExport => 'تصدير';

  @override
  String get animatedExportQueued => 'أُضيفت مهمة التصدير';

  @override
  String get photoFraming => 'القص والتموضع';

  @override
  String get photoHorizontalPosition => 'الموضع الأفقي';

  @override
  String get photoVerticalPosition => 'الموضع الرأسي';

  @override
  String get photoTiming => 'توقيت الصور وترتيبها';

  @override
  String get photoHold => 'مدة عرض الصورة';

  @override
  String get photoSecondsField => 'المدة بالثواني';

  @override
  String photoSeconds(String value) {
    return '$value ث';
  }

  @override
  String photoPosition(int index, int count) {
    return 'الصورة $index من $count';
  }

  @override
  String photoNumber(int index) {
    return 'الصورة $index';
  }

  @override
  String get photoCustom => 'تحديد…';

  @override
  String get photoUseDefault => 'استخدام المدة الافتراضية';

  @override
  String photoDefaultValue(String value) {
    return 'الافتراضي · $value';
  }

  @override
  String get photoAdd => 'إضافة صور';

  @override
  String get photoChoose => 'اختيار الصور';

  @override
  String get photoPlay => 'تشغيل المعاينة';

  @override
  String get photoPause => 'إيقاف المعاينة';

  @override
  String get photoCanvas => 'أبعاد الإطار';

  @override
  String get photoResolution => 'الضلع الأطول';

  @override
  String get photoGifStep => 'مدة GIF تُضبط بخطوات ٠٫٠١ ثانية.';

  @override
  String get photoTimeRange => 'أدخل مدة من ٠٫٠١ إلى ٦٥٥٫٣٥ ثانية.';

  @override
  String photoInputFailed(int index) {
    return 'تعذّرت قراءة الصورة رقم $index للتحريك.';
  }

  @override
  String photoEncodeFailed(String format) {
    return 'تعذّر ترميز الصورة المتحرّكة بصيغة $format.';
  }

  @override
  String get photoVerifyFailed =>
      'اختلفت أبعاد الناتج أو توقيت صوره عن إعداداتك.';

  @override
  String get photoSaveFailed => 'تعذّر حفظ الصورة المتحرّكة في المكتبة.';

  @override
  String get photoMemoryFailed =>
      'تحتاج هذه الصور إلى ذاكرة أكبر من المتاح. اختر دقة أصغر أو صورًا أقل.';

  @override
  String get photoAlbumEmpty => 'لا توجد صور متاحة';

  @override
  String get animatedPhotosExportQueued => 'أُضيفت مهمة تصدير الصورة المتحرّكة';

  @override
  String get animatedReorderHint => 'اضغط مطوّلًا ثم اسحب لإعادة الترتيب';

  @override
  String animatedFramesCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count إطار',
      many: '$count إطارًا',
      few: '$count إطارات',
      two: 'إطاران',
      one: 'إطار واحد',
    );
    return '$_temp0';
  }

  @override
  String get animatedLoop => 'تكرار';

  @override
  String get animatedLoopDesc => 'تشغيل متواصل عند الدعم';

  @override
  String get animatedSelectAtLeast2 =>
      'اختر صورتين على الأقل لإنشاء صورة متحرّكة.';

  @override
  String get animatedSlideshow => 'إيقاع عرض شرائح';

  @override
  String get animatedSmooth => 'حركة سلسة';

  @override
  String get animatedStandard => 'قياسي';

  @override
  String get stillOriginalSize => 'الأبعاد الأصلية';

  @override
  String get stillExtract => 'استخراج صورة';

  @override
  String stillSaveCount(int count) {
    return 'حفظ ($count)';
  }

  @override
  String get stillPlayVideo => 'تشغيل الفيديو';

  @override
  String audioRemainingSeconds(int seconds) {
    return 'الوقت المتبقي نحو $seconds ث';
  }

  @override
  String get stillCustomize => 'تخصيص التصدير';

  @override
  String stillFramePosition(int index, int count) {
    return 'الصورة $index من $count';
  }

  @override
  String get stillFrameReadFailed => 'تعذّرت قراءة الصورة المحددة.';

  @override
  String get stillFrameEncodeFailed => 'تعذّر ترميز الصورة بالصيغة المحددة.';

  @override
  String get stillFrameSaveFailed => 'تعذّر حفظ الصورة في المكتبة.';

  @override
  String get stillHdrUnsupported => 'استخراج صورة من وسائط HDR غير متاح.';

  @override
  String framesSavingCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'جارٍ حفظ $count صورة…',
      few: 'جارٍ حفظ $count صور…',
      two: 'جارٍ حفظ صورتين…',
      one: 'جارٍ حفظ صورة…',
    );
    return '$_temp0';
  }

  @override
  String get videoEditQueued => 'جارٍ حفظ الفيديو';

  @override
  String videoEditClear(String tool) {
    return 'إلغاء $tool';
  }

  @override
  String get videoOpenFailed => 'تعذّر فتح الفيديو';

  @override
  String get videoSourceMissing => 'الفيديو غير موجود في مكتبة الصور.';

  @override
  String get videoSourceAccess =>
      'لا يملك هين إذن الوصول إلى هذا الفيديو. تحقّق من إذن الصور في الإعدادات.';

  @override
  String get videoSourceCloud =>
      'الفيديو محفوظ في iCloud، ويلزم تنزيله قبل التعديل.';

  @override
  String get videoSourceDownloadFailed =>
      'تعذّر تنزيل الفيديو من iCloud. تحقّق من الاتصال وأعد المحاولة.';

  @override
  String get videoSourcePhotosUnavailable =>
      'تعذّر على تطبيق الصور توفير النسخة الحالية من الفيديو.';

  @override
  String get videoSourceComposition =>
      'في الفيديو تعديل من تطبيق الصور، ويلزم تصديره قبل فتحه في هين.';

  @override
  String get videoSourceReadFailed => 'تعذّرت قراءة ملف الفيديو.';

  @override
  String get videoSourceChanged =>
      'تغيّر الفيديو في المكتبة. افتحه من جديد للتعديل على النسخة الحالية.';

  @override
  String get videoSourceUnsupported => 'تعذّرت قراءة بنية هذا الفيديو لتعديله.';

  @override
  String get videoEditorEngineUnavailable => 'تعذّر تجهيز محرر الفيديو.';

  @override
  String get videoReviewAction => 'مقارنة الفيديو';

  @override
  String get videoReviewPreparing => 'جارٍ تجهيز معاينة الفيديو';

  @override
  String get videoReviewElapsed => 'الوقت المنقضي';

  @override
  String get videoReviewRemaining => 'الوقت المقدّر المتبقي';

  @override
  String get videoReviewEstimating => 'جارٍ التقدير…';

  @override
  String get videoReviewSample => 'معاينة جزء';

  @override
  String get videoReviewChangeRange => 'تغيير نطاق المعاينة';

  @override
  String get videoReviewFull => 'معالجة الفيديو كاملًا';

  @override
  String get videoReviewReady => 'جاهز للمراجعة';

  @override
  String get videoReviewResult => 'النتيجة';

  @override
  String get videoReviewEditSettings => 'تعديل الإعدادات';

  @override
  String get videoReviewMismatchSave =>
      'لا يُحفظ الناتج إلا إذا طابق الإعدادات.';

  @override
  String get videoReviewRetry => 'إعادة التجهيز';

  @override
  String get videoReviewSeek => 'موضع التشغيل';

  @override
  String get videoCompressionNoEncoder =>
      'لا يتوفر في الجهاز مرمّز فيديو عتادي للضغط.';

  @override
  String get videoCompressionSettingsFailed =>
      'تعذّر تجهيز إعدادات الضغط لهذا الفيديو.';

  @override
  String get videoDownloadAction => 'تنزيل الفيديو';

  @override
  String get videoDownloading => 'جارٍ تنزيل الفيديو من iCloud…';

  @override
  String get videoEditQueueFailed => 'تعذّر بدء حفظ الفيديو.';

  @override
  String get videoLosslessTooLong => 'لا يمكن تنفيذ العملية بدون إعادة ترميز';

  @override
  String videoLosslessTooLongNote(String duration) {
    return 'من جدك انت جايب فديو مدته $duration على جوال!؟';
  }

  @override
  String get videoFullscreen => 'ملء الشاشة';

  @override
  String get videoExitFullscreen => 'الخروج من ملء الشاشة';

  @override
  String get videoPlaybackReadFailed => 'تعذّرت قراءة ملف الفيديو للتشغيل.';

  @override
  String get videoPlaybackDecodeFailed =>
      'تعذّر على مشغّل الجهاز فتح ملف الفيديو.';

  @override
  String get videoTrimOrCropFailed =>
      'تعذّر تطبيق القص على هذا الفيديو بالإعدادات المحددة.';

  @override
  String get videoEncodingFailed =>
      'تعذّر على مرمّز الجهاز إنتاج الفيديو بإعدادات الضغط المختارة.';

  @override
  String taskVideoItemsCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count فيديو',
      few: '$count فيديوهات',
      two: 'فيديوهان',
      one: 'فيديو واحد',
    );
    return '$_temp0';
  }

  @override
  String get taskVideoSource => 'الفيديو المصدر';

  @override
  String get taskVideoTarget => 'الإعدادات المستهدفة';

  @override
  String get taskVideoOutput => 'الملف الناتج';

  @override
  String get taskVideoFormat => 'امتداد الملف';

  @override
  String get taskVideoDuration => 'مدة الفيديو';

  @override
  String get taskVideoFileSize => 'حجم الملف';

  @override
  String get taskVideoEstimatedSize => 'الحجم التقديري';

  @override
  String get taskVideoSizeChange => 'تغيّر حجم الملف';

  @override
  String taskVideoSeconds(String value) {
    return '$value ث';
  }

  @override
  String taskVideoFps(String value) {
    return '$value إطار/ث';
  }

  @override
  String taskVideoKbps(String value) {
    return '$value كيلوبت/ث';
  }

  @override
  String get videoOutputUnreadable =>
      'تعذّر فحص الملف الناتج قبل الحفظ. لم يُحفظ الملف.';

  @override
  String videoOutputDimensionsMismatch(String expected, String actual) {
    return 'الأبعاد المستهدفة $expected، والأبعاد الناتجة $actual.';
  }

  @override
  String videoOutputDurationMismatch(String expected, String actual) {
    return 'المدة المستهدفة $expected، والمدة الناتجة $actual.';
  }

  @override
  String videoOutputCodecMismatch(String expected, String actual) {
    return 'الترميز المستهدف $expected، والترميز الناتج $actual.';
  }

  @override
  String get videoOutputNotSaved => 'لم يُحفظ الملف.';

  @override
  String videoEncoderErrorCode(String code) {
    return 'خطأ الترميز $code';
  }

  @override
  String get videoLibrarySaveFailed => 'تعذّر حفظ الفيديو الناتج في المكتبة.';

  @override
  String get videoEditorTitle => 'تعديل الفيديو';

  @override
  String get videoEditorExport => 'تصدير';

  @override
  String get videoEditorExporting => 'يجري التصدير…';

  @override
  String get videoEditorStart => 'البداية';

  @override
  String get videoEditorEnd => 'النهاية';

  @override
  String get videoEditorAspectRatio => 'نسبة العرض إلى الارتفاع';

  @override
  String get videoEditorAspectFree => 'حرّ';

  @override
  String get videoEditorRemoveLossless =>
      'إزالة الصوت بدون فقد — يُنسخ تيار الفيديو كما هو.';

  @override
  String get videoEditorCodec => 'الترميز';

  @override
  String get videoEditorResolution => 'الدقّة';

  @override
  String get videoEditorResolutionOriginal => 'الأصلية';

  @override
  String taskIncompleteBatch(int saved, int total) {
    return 'تم حفظ $saved من أصل $total. تعذر إكمال بقية العناصر؛ يمكنك عرض النتائج المحفوظة.';
  }

  @override
  String get videoQualityHigh => 'عالية';

  @override
  String get videoQualityMedium => 'متوسطة';

  @override
  String get videoQualityLow => 'منخفضة';

  @override
  String get videoBatchTitle => 'معالجة الفيديوهات';

  @override
  String videoBatchCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count فيديو',
      few: '$count فيديوهات',
      two: 'فيديوهان',
      one: 'فيديو واحد',
    );
    return '$_temp0';
  }

  @override
  String get videoBatchAdd => 'إضافة فيديوهات';

  @override
  String get videoBatchAlreadyCompressed => 'مضغوط مسبقًا';

  @override
  String get videoBatchEtaUnderMinute => 'أقل من دقيقة';

  @override
  String videoBatchEtaMinutes(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count دقيقة',
      few: '$count دقائق',
      two: 'دقيقتان',
      one: 'دقيقة',
    );
    return '$_temp0';
  }

  @override
  String get videoCompressionAdvanced => 'إعدادات متقدمة';

  @override
  String get videoCompressionKeep => 'مثل الأصل';

  @override
  String videoCompressionKeepWithValue(String value) {
    return 'الأصل · $value';
  }

  @override
  String get videoCompressionSourceSize => 'حجم الأصل';

  @override
  String get videoCompressionCustomBitrate => 'معدل بت مخصص';

  @override
  String get videoBitrate => 'معدل البت';

  @override
  String get videoResolution => 'الدقة';

  @override
  String get videoFrameRate => 'الإطارات';

  @override
  String get videoCompressUnavailable => 'لا يمكن ضغط هذا الفيديو';

  @override
  String get videoCompressUnavailableDesc =>
      'الجوال ما فيه مرمّز عتادي له، أو تعذّرت قراءة الملف.';

  @override
  String get videoAudio => 'الصوت';

  @override
  String get toolUpscaleVideo => 'رفع دقة الفيديو';

  @override
  String videoUpscaleDimensions(String source, String target, String color) {
    return '$source ← $target$color';
  }

  @override
  String get videoUpscaleSdr => ' · يُحوّل إلى SDR';

  @override
  String get videoUpscaleLimit => 'الحد الأقصى 1920 بكسل و2.07 ميغابكسل.';

  @override
  String get videoUpscaleFailed => 'تعذّر على الجهاز رفع دقة الفيديو وتصديره.';

  @override
  String get toolUpscale => 'رفع دقة الصورة';

  @override
  String get upscaleReadFailed => 'تعذّرت قراءة النسخة الحالية من الصورة.';

  @override
  String get upscaleUnsupported => 'صيغة الصورة غير مدعومة في رفع الدقة.';

  @override
  String get upscaleAnimated => 'رفع الدقة متاح للصور الثابتة فقط.';

  @override
  String get upscaleTooLarge =>
      'ستتجاوز الصورة الناتجة الحد الأقصى لعدد البكسلات.';

  @override
  String get upscaleLimit => 'رفع الدقة للصور الأقل من 24 ميغابكسل.';

  @override
  String get upscaleEncodeFailed => 'تعذّر ترميز الصورة الناتجة بصيغة PNG.';

  @override
  String get upscaleSaveFailed => 'تعذّر حفظ النسخة المحسّنة في الألبوم.';

  @override
  String get upscaleEngineFailed => 'تعذّرت معالجة الصورة بمحرك رفع الدقة.';

  @override
  String get upscaleQueued => 'أُضيفت مهمة رفع الدقة';

  @override
  String get upscaleComputing => 'جارٍ رفع الدقة…';

  @override
  String get upscaleAfterLabel => 'بعد رفع الدقة';
}
