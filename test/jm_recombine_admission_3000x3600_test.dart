import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/image_loader/jm_image_recombine.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';

/// Pure arithmetic for the reported page: no large raster is allocated here.
///
/// The pre-fix model refused E=1,939,432 / 3000x3600 with
/// 189,095,921 (PNG) and 209,046,094 (JPEG) working bytes. Both exceed the
/// 128 MiB ceiling, so changing the storage setting could not admit this page.
/// The corrected model counts one bounded output only, a small-image native
/// floor, and real scratch; the download (file output) path no longer keeps the
/// complete encoded output in memory at all.
void main() {
  const encodedBytes = 1939432;
  const width = 3000, height = 3600;
  const maximum = 128 << 20;

  test('reported 3000x3600 page is admitted for PNG memory and both file sinks',
      () {
    final pngMemory = JmRecombineLimits.admit(
        encodedBytes: encodedBytes,
        width: width,
        height: height,
        encoding: JmDownloadImageEncoding.losslessPng,
        fileOutput: false);
    final pngFile = JmRecombineLimits.admit(
        encodedBytes: encodedBytes,
        width: width,
        height: height,
        encoding: JmDownloadImageEncoding.losslessPng,
        fileOutput: true);
    final jpegFile = JmRecombineLimits.admit(
        encodedBytes: encodedBytes,
        width: width,
        height: height,
        encoding: JmDownloadImageEncoding.legacyJpeg,
        fileOutput: true);

    expect(pngMemory, 134117464);
    // File output streams straight to staging, so the output capacity is zero
    // and the decode lower bound dominates for both encodings. This is the
    // download path the reported task uses.
    expect(pngFile, 124881872);
    expect(jpegFile, 124881872);
    for (final working in [pngMemory, pngFile, jpegFile]) {
      expect(working, lessThanOrEqualTo(maximum));
    }
  });

  test('calibrated JPEG hard cap keeps in-memory JPEG output over the ceiling',
      () {
    // The opaque-noise calibration requires 4.5 B/px (44,342,356 bytes) plus
    // 10.7 % headroom, i.e. 49,648,576 bytes of output capacity. Holding that
    // whole output next to the RGBA readback cannot fit 128 MiB, so the
    // in-memory JPEG variant is refused while both file sinks above are not.
    // Production JM reading always uses the lossless PNG branch.
    expect(
        () => JmRecombineLimits.admit(
            encodedBytes: encodedBytes,
            width: width,
            height: height,
            encoding: JmDownloadImageEncoding.legacyJpeg,
            fileOutput: false),
        throwsA(isA<JmRecombineLimit>()
            .having((e) => e.reason, 'reason', 'jm-recombine-budget')
            .having((e) => e.limitStage, 'limitStage', 'encode')
            .having((e) => e.encoding, 'encoding',
                JmDownloadImageEncoding.legacyJpeg)
            .having((e) => e.estimatedWorkingBytes, 'estimate', 140678800)));
  });

  test('tiny rasters keep the small native floor instead of 32 MiB', () {
    // 2x3: 2E + 8P + native(24) + 1 MiB. A flat 32 MiB native allowance would
    // report 34,603,256 and would shrink every small-image boundary.
    expect(JmRecombineLimits.admit(encodedBytes: 100, width: 2, height: 3),
        1048848);
  });

  test('4k-class rasters stay refused with the new decode lower bound', () {
    const fourThousand = 8 * 4000 * 4000 + (32 << 20) + (1 << 20) + 2;
    const fourK = 8 * 4096 * 4096 + (32 << 20) + (1 << 20) + 2;
    expect(fourThousand, 162603010);
    expect(fourK, 168820738);
    for (final entry in [
      (width: 4000, height: 4000, estimate: fourThousand),
      (width: 4096, height: 4096, estimate: fourK),
    ]) {
      expect(
          () => JmRecombineLimits.admit(
              encodedBytes: 1,
              width: entry.width,
              height: entry.height,
              fileOutput: true),
          throwsA(isA<JmRecombineLimit>()
              .having((e) => e.reason, 'reason', 'jm-recombine-budget')
              .having((e) => e.width, 'width', entry.width)
              .having((e) => e.height, 'height', entry.height)
              .having((e) => e.limitStage, 'limitStage', 'decode')
              .having(
                  (e) => e.estimatedWorkingBytes, 'estimate', entry.estimate)));
    }
  });

  test('the encoded-byte precondition keeps its own semantic', () {
    const overhead = 8 + 4 + (1 << 20); // 1x1: 8P + native + 1 MiB.
    const largest = ((128 << 20) - overhead) ~/ 2;
    expect(largest, 66584570);
    expect(
        JmRecombineLimits.admitEncodedBytes(largest), largest * 2 + overhead);
    expect(JmRecombineLimits.admitEncodedBytes(largest),
        lessThanOrEqualTo(maximum));
    expect(() => JmRecombineLimits.admitEncodedBytes(64 << 20),
        throwsA(isA<JmRecombineLimit>()));
  });
}
