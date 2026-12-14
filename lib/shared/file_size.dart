/// Size with its unit, wrapped in a left-to-right isolate (U+2066…U+2069) so
/// an RTL paragraph keeps "6.6 MB" in that order instead of "MB 6.6" (UI-54).
String formatFileSize(int bytes) => '\u2066${_formatFileSize(bytes)}\u2069';

String _formatFileSize(int bytes) {
  const kilobyte = 1024;
  const megabyte = kilobyte * 1024;
  const gigabyte = megabyte * 1024;
  if (bytes < kilobyte) return '$bytes B';
  if (bytes < megabyte) return '${(bytes / kilobyte).toStringAsFixed(1)} KB';
  if (bytes < gigabyte) return '${(bytes / megabyte).toStringAsFixed(1)} MB';
  return '${(bytes / gigabyte).toStringAsFixed(2)} GB';
}
