/// 124.25：批量下载准备/提交失败的「短原因」归类。
///
/// 用户 2026-12-27：黑色 toast 不该显示作品名，要显示简短原因（带数字代号），
/// 如 `403 未登录或站点验证失败`；详细 error/stack 写日志。
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/batch_download_session.dart';

void main() {
  group('124.25 批量下载失败短原因 summarizeBatchDownloadFailure', () {
    test('显式状态码优先（403 → 未登录或站点验证失败）', () {
      final s = summarizeBatchDownloadFailure('随便什么错误', statusCode: 403);
      expect(s.text, '403 未登录或站点验证失败');
      expect(s.statusCode, 403);
    });

    test('从文本解析状态码（Invalid Status Code 404 / HTTP 500）', () {
      expect(
        summarizeBatchDownloadFailure('读取作品信息失败：Invalid Status Code 404')
            .text,
        '404 未找到',
      );
      expect(
        summarizeBatchDownloadFailure('HTTP 500 Internal Server Error').text,
        '500 服务器错误',
      );
      expect(
        summarizeBatchDownloadFailure('HTTP 429 Too Many Requests').text,
        '429 请求过多',
      );
    });

    test('无状态码时按文案：登录失效 / 未登录 / 超时 / 网络不可达', () {
      expect(summarizeBatchDownloadFailure('登录已过期，请重新登录').text, '登录已失效');
      expect(summarizeBatchDownloadFailure('未登录，无法访问').text, '未登录或站点验证失败');
      expect(summarizeBatchDownloadFailure('请求超时').text, '网络超时');
      expect(
        summarizeBatchDownloadFailure('SocketException: Failed host lookup').text,
        '网络不可达',
      );
    });

    test('没有数字不硬凑：去掉包装前缀并截短', () {
      final s = summarizeBatchDownloadFailure('读取作品信息失败：该来源暂不支持批量下载');
      expect(s.text, '该来源暂不支持批量下载');
      expect(s.statusCode, isNull);
    });
  });
}
