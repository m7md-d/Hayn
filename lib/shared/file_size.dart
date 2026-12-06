String formatFileSize(int bytes) {
  const kilobyte = 1024;
  const megabyte = kilobyte * 1024;
  const gigabyte = megabyte * 1024;
  if (bytes < kilobyte) return '$bytes B';
  if (bytes < megabyte) return '${(bytes / kilobyte).toStringAsFixed(1)} KB';
  if (bytes < gigabyte) return '${(bytes / megabyte).toStringAsFixed(1)} MB';
  return '${(bytes / gigabyte).toStringAsFixed(2)} GB';
}
