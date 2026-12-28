import 'download_export_models.dart';

/// 样式二（无标题纯等号线）的记录头。
///
/// 用户 2026-11-28 暂定的格式：每条记录开头写一行固定 16 个 `=`，取代样式一的
/// `=== <标题> ===` 横幅；数量「暂定、可调」，只改这个常量即可全局生效。
///
/// 这里直接写字面量而不是 `'=' * 16`：Dart 的 `String.*` 不是常量表达式
/// （`const String x = '=' * 16;` 编译报错「The method '*' can't be invoked ...
/// in a constant expression」），而该常量需要保持 `const` 供格式化与测试直接
/// 引用（验收要求断言长度 16 而非写死数字）。
const String kStyle2Separator = '================';

class DownloadExportFormatter {
  const DownloadExportFormatter._();

  /// 把清单记录格式化成文本。
  ///
  /// [style] 的默认值是 [DownloadExportStyle.style1]：纯函数层的默认值必须
  /// 保持历史输出，这样既有调用点与测试不传该参数时结果逐字节不变；应用层
  /// 「默认样式二」来自 prefs，由调用方显式传入。两种样式只差记录头，字段输出
  /// 共用同一份 [_writeField]，不得在样式分支里另写字段语法。
  static String format(
    Iterable<DownloadExportManifestRecord> records,
    DownloadExportFieldConfiguration configuration, {
    bool omitEmptyOptionalFields = false,
    DownloadExportStyle style = DownloadExportStyle.style1,
  }) {
    return style == DownloadExportStyle.style1
        ? _formatStyle1(
            records,
            configuration,
            omitEmptyOptionalFields: omitEmptyOptionalFields,
          )
        : _formatStyle2(
            records,
            configuration,
            omitEmptyOptionalFields: omitEmptyOptionalFields,
          );
  }

  /// 样式一：记录头 `=== <标题> ===`（历史格式，输出逐字节不变）。
  static String _formatStyle1(
    Iterable<DownloadExportManifestRecord> records,
    DownloadExportFieldConfiguration configuration, {
    required bool omitEmptyOptionalFields,
  }) {
    final buffer = StringBuffer();
    for (final record in records) {
      final title =
          record.descriptor.title.isEmpty ? '无标题' : record.descriptor.title;
      buffer.write('=== $title ===\n');
      _writeRecordBody(
        buffer,
        record,
        configuration,
        omitEmptyOptionalFields: omitEmptyOptionalFields,
      );
      buffer.write('\n');
    }
    return buffer.toString();
  }

  /// 样式二：记录头只有一行 [kStyle2Separator]，不写标题横幅。
  ///
  /// 与 [_formatStyle1] 逐行相同，唯一差别是记录头；字段与状态行一律走
  /// [_writeRecordBody]（内部仍用 [_writeField]），因此两个样式的字段语法永远
  /// 不会分叉。
  static String _formatStyle2(
    Iterable<DownloadExportManifestRecord> records,
    DownloadExportFieldConfiguration configuration, {
    required bool omitEmptyOptionalFields,
  }) {
    final buffer = StringBuffer();
    for (final record in records) {
      buffer.write(kStyle2Separator);
      buffer.write('\n');
      _writeRecordBody(
        buffer,
        record,
        configuration,
        omitEmptyOptionalFields: omitEmptyOptionalFields,
      );
      buffer.write('\n');
    }
    return buffer.toString();
  }

  /// 两种样式共用的记录体：选中字段 + 可选状态行。
  ///
  /// 抽出来是为了让「样式差异只在记录头」成为代码结构上的事实，而不是靠两段
  /// 复制代码保持同步——一旦有人只改其中一个分支，字段契约就会静默分叉。
  static void _writeRecordBody(
    StringBuffer buffer,
    DownloadExportManifestRecord record,
    DownloadExportFieldConfiguration configuration, {
    required bool omitEmptyOptionalFields,
  }) {
    for (final field in configuration.fields) {
      _writeField(
        buffer,
        field,
        record.descriptor,
        omitEmptyOptionalFields: omitEmptyOptionalFields,
      );
    }
    if (record.status != DownloadExportItemStatus.success) {
      final label = switch (record.status) {
        DownloadExportItemStatus.failed => '失败',
        DownloadExportItemStatus.skipped => '已跳过',
        DownloadExportItemStatus.success => '成功',
      };
      buffer.write('导出状态: $label\n');
      if (record.failureReason.trim().isNotEmpty) {
        buffer.write('失败原因: ${record.failureReason.trim()}\n');
      }
    }
  }

  static void _writeField(StringBuffer buffer, DownloadExportField field,
      DownloadExportDescriptor descriptor,
      {required bool omitEmptyOptionalFields}) {
    final values = _valuesFor(field, descriptor);
    if (omitEmptyOptionalFields &&
        field != DownloadExportField.pageCount &&
        !_requiredFields.contains(field) &&
        values.isEmpty) {
      return;
    }
    if (values.length <= 1) {
      buffer.write('${field.label}: ${values.isEmpty ? '无' : values.first}\n');
      return;
    }
    buffer.write('${field.label}:\n');
    for (final value in values) {
      buffer.write('  - $value\n');
    }
  }

  static List<String> _valuesFor(
    DownloadExportField field,
    DownloadExportDescriptor descriptor,
  ) {
    switch (field) {
      case DownloadExportField.title:
        return _single(descriptor.title);
      case DownloadExportField.author:
        return _many(descriptor.author);
      case DownloadExportField.id:
        return _single(descriptor.id);
      case DownloadExportField.link:
        return _single(descriptor.link);
      case DownloadExportField.source:
        return _single(descriptor.source);
      case DownloadExportField.rawTags:
        return _many(descriptor.rawTags);
      case DownloadExportField.translatedTags:
        return _many(descriptor.translatedTags);
      case DownloadExportField.chapters:
        return _many(descriptor.chapters);
      case DownloadExportField.pageCount:
        return [descriptor.pageCount?.toString() ?? '无/不确定'];
      case DownloadExportField.size:
        return _single(_formatSize(descriptor.sizeBytes));
      case DownloadExportField.downloadTime:
        return _single(descriptor.downloadTime?.toIso8601String());
      case DownloadExportField.sourceTime:
        return _single(descriptor.sourceTime);
      case DownloadExportField.localPath:
        return _single(descriptor.localPath);
      case DownloadExportField.coverPath:
        return _single(descriptor.coverPath);
    }
  }

  static List<String> _single(String? value) {
    final normalized = value?.trim() ?? '';
    return normalized.isEmpty ? const [] : [normalized];
  }

  static List<String> _many(Iterable<String> values) {
    return values
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
  }

  static String _formatSize(int? bytes) {
    if (bytes == null || bytes < 0) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  static const _requiredFields = {
    DownloadExportField.title,
    DownloadExportField.author,
    DownloadExportField.id,
  };
}