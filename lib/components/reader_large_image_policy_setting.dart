import 'package:flutter/material.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/tools/translations.dart';

/// Shared presentation only. The hosts own persistence and reader refresh.
class ReaderLargeImagePolicySetting extends StatelessWidget {
  const ReaderLargeImagePolicySetting({
    super.key,
    required this.value,
    required this.onChanged,
    this.leading,
  });

  final ReaderLargeImagePolicy value;
  final ValueChanged<ReaderLargeImagePolicy> onChanged;
  final Widget? leading;

  static const title = '清晰优先·图片加载方式';
  static const scope = '仅对清晰优先生效；预览优先时也可预先设置。原文件不变。';

  /// Only [ReaderLargeImagePolicy.strictOriginal] is selectable now; the other
  /// tier stays listed so the entry keeps its place, but it reads as pending.
  static String label(ReaderLargeImagePolicy policy) => switch (policy) {
        ReaderLargeImagePolicy.safeWhole => '等待优化',
        ReaderLargeImagePolicy.strictOriginal => '原项目方式（原尺寸）',
      };

  static String description(ReaderLargeImagePolicy policy) => switch (policy) {
        ReaderLargeImagePolicy.safeWhole => '等待优化',
        ReaderLargeImagePolicy.strictOriginal =>
          '使用原项目的加载、缓存和阅读方式，保持原图清晰度，不自动降低显示分辨率。',
      };

  @override
  Widget build(BuildContext context) => ListTile(
        enabled: false,
        leading: leading,
        title: Text(title.tl),
        subtitle: const Text('等待优化'),
        minTileHeight: 48,
      );
}
