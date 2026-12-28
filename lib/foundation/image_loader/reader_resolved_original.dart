import 'dart:io';

import 'package:picakeep/foundation/image_pipeline/reader_failure_diagnostics.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/image_pipeline/reader_raster_backend.dart';

/// One already-opened original and its metadata from the same selected source.
/// Raster/remote placeholders never represent an original file here.
///
/// Lives outside the reader surface so the reader data layer and the local
/// library can name the type without depending on a display widget.
class ReaderResolvedOriginal {
  ReaderResolvedOriginal(
      {required this.source,
      required this.file,
      required this.metadata,
      required this.fileSnapshot})
      : sourceIdentity = source.identity.stableKey {
    if (source is RasterReaderPageSource) {
      throw ArgumentError('A remote raster locator is not an opened original');
    }
  }

  final ReaderPageSource source;
  final String sourceIdentity;
  final File file;
  final ReaderRasterMetadata metadata;
  final FileStat fileSnapshot;

  Future<void> verifyCurrent() async {
    final current = await file.stat();
    if (current.type != FileSystemEntityType.file ||
        current.size != fileSnapshot.size ||
        current.modified != fileSnapshot.modified ||
        current.changed != fileSnapshot.changed ||
        source.identity.stableKey != sourceIdentity) {
      throw ReaderSourceSnapshotMismatch(
          expected: fileSnapshot,
          current: current,
          sourceIdentityMatches: source.identity.stableKey == sourceIdentity);
    }
  }
}
