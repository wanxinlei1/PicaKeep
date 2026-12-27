/// 124.23：「已下载」页来源文案的 `-缺` 后缀 —— 信息补全（已有标签）后不再显示。
///
/// 背景：`-缺` 原意是「覆盖（导入时命中线索）但缺标签」。但 `marks.covered` 是
/// 导入时的静态标记，更新信息 / 匹配成功都不会改它 → 补完标签后还挂着 `-缺`
/// 成了陈旧提示（用户 12-26 19:21 真机反馈）。展示层改为：已有标签 → 不加后缀。
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/download_page.dart';

void main() {
  group('124.23 已下载来源 -缺 后缀（downloadedItemSourceWithVeneraCoverage）', () {
    test('覆盖 + 没标签 → 加 -缺（原行为）', () {
      expect(
        downloadedItemSourceWithVeneraCoverage('custom_js_wnacg',
            covered: true, hasTags: false),
        'custom_js_wnacg-缺',
      );
      expect(
        downloadedItemSourceWithVeneraCoverage('custom_js_nhentai',
            covered: true, hasTags: false),
        'custom_js_nhentai-缺',
      );
    });

    test('覆盖 + 已有标签（更新信息补全）→ 不再加 -缺', () {
      expect(
        downloadedItemSourceWithVeneraCoverage('custom_js_wnacg',
            covered: true, hasTags: true),
        'custom_js_wnacg',
      );
    });

    test('未覆盖 → 原样，无论有没有标签', () {
      expect(
        downloadedItemSourceWithVeneraCoverage('custom_js_wnacg',
            covered: false, hasTags: false),
        'custom_js_wnacg',
      );
      expect(
        downloadedItemSourceWithVeneraCoverage('custom_js_wnacg',
            covered: false, hasTags: true),
        'custom_js_wnacg',
      );
    });
  });

  group('124.24 导入来源显示名（resolveDownloadedSourceDisplayName）', () {
    test('内置源 key → downloadTypeDisplayName（与正常下载的显示名一致）', () {
      expect(resolveDownloadedSourceDisplayName('nhentai'), 'NHentai');
      expect(resolveDownloadedSourceDisplayName('ehentai'), 'E-Hentai');
      expect(resolveDownloadedSourceDisplayName('jm'), '禁漫');
      expect(resolveDownloadedSourceDisplayName('picacg'), '哔咔');
    });

    test('已是显示名 / 未知 / 空 → 原样', () {
      expect(resolveDownloadedSourceDisplayName('绅士漫画'), '绅士漫画');
      expect(resolveDownloadedSourceDisplayName('Venera 导入'), 'Venera 导入');
      expect(resolveDownloadedSourceDisplayName(''), '');
    });
  });
}
