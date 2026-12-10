import 'dart:io';

import 'package:flutter/services.dart';

import '../../../core/diagnostics/media_diagnostics.dart';

enum VideoFailure implements Exception {
  missing,
  access,
  downloadRequired,
  downloadFailed,
  photosUnavailable,
  composition,
  fileRead,
  changed,
  unsupportedFile,
  engineUnavailable,
  preview,
  noEncoder,
  compressionSettings,
  upscaleLimit,
  editFailed,
  encodingFailed,
  outputUnreadable,
  saveFailed;

  static VideoFailure from(Object error, VideoFailure fallback) {
    if (error is VideoFailure) return error;
    if (error is FileSystemException) return fileRead;
    if (error is PlatformException) {
      return switch (error.code) {
        'video-unavailable' => missing,
        'video-access-denied' => access,
        'video-download-required' => downloadRequired,
        'video-download-timeout' || 'video-download-failed' => downloadFailed,
        'video-photos-failed' || 'current-video-timeout' => photosUnavailable,
        'video-composition' => composition,
        'video-copy-failed' => fileRead,
        'video-changed' => changed,
        'video-preview-failed' => preview,
        'video-save-failed' ||
        'video-save-unsupported' ||
        'video-save-in-progress' ||
        'video-changed-or-unavailable' => saveFailed,
        'export' => encodingFailed,
        _ => fallback,
      };
    }
    // The video FFI returns Rust's format/read error as a String.
    if (error is String) {
      if (error == 'unsupported:unreadable file') return fileRead;
      if (error.startsWith('unsupported:') || error.startsWith('malformed')) {
        return unsupportedFile;
      }
    }
    return fallback;
  }

  void record(MediaOperation operation) {
    final code = switch (this) {
      access => MediaDiagnosticCode.videoAccessDenied,
      downloadRequired || downloadFailed => MediaDiagnosticCode.videoDownload,
      photosUnavailable => MediaDiagnosticCode.videoPhotosUnavailable,
      composition || unsupportedFile => MediaDiagnosticCode.unsupportedSource,
      fileRead => MediaDiagnosticCode.videoFileRead,
      changed => MediaDiagnosticCode.videoSourceChanged,
      noEncoder => MediaDiagnosticCode.videoEncoderUnavailable,
      compressionSettings ||
      upscaleLimit => MediaDiagnosticCode.videoCompressionSettings,
      outputUnreadable => MediaDiagnosticCode.verificationFailed,
      _ => MediaDiagnosticCode.unavailable,
    };
    MediaDiagnostics.record(MediaBackend.gallery, operation, code);
  }
}
