import '../../../core/isolates/batch_journal.dart';
import '../../image_ops/data/image_compress_task.dart';
import '../../image_ops/data/strip_metadata_task.dart';
import '../../trash/data/trash_repository.dart';

/// How each resumable batch is rebuilt from its journal at launch (docs/36).
final Map<String, BatchRestorer> batchRestorers = {
  'compress': (id, data, ref) => ImageCompressTask.fromJournal(
    id,
    data,
    trash: ref.read(trashRepositoryProvider),
  ),
  'strip': (id, data, ref) => StripMetadataTask.fromJournal(id, data),
};
