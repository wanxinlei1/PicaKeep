/// 049 号计划：AI 日志查询引擎（`lib/foundation/log_query.dart`）测试。
///
/// 这里只依赖 `AppLogFileAccess` 假实现 + 真实查询引擎，不初始化
/// `LogFileService`/`App.dataPath`，保证测试可离线、可复跑、不碰真实日志。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/log_query.dart';

final _now = DateTime(2026, 10, 18, 13, 0, 0);
const _appData = r'C:\Users\Alice\AppData\Roaming\shiki\picakeep';
const _current = 'picakeep-log-20261018_120000.txt';
const _history = 'picakeep-log-20261017_120000.txt';

Uint8List _u8(String text) => Uint8List.fromList(utf8.encode(text));

String _line(String tod, String level, String title, [String content = '']) =>
    '$tod [$level] [$title] $content\n';

class _FakeLogFileAccess implements AppLogFileAccess {
  _FakeLogFileAccess({
    Map<String, String> files = const {},
    Map<String, DateTime> modified = const {},
    this.currentFileName,
    this.appDataPath = _appData,
    this.initialized = true,
    this.failingFiles = const {},
    this.flushError = false,
  })  : files = {
          for (final entry in files.entries) entry.key: _u8(entry.value),
        },
        modified = {
          for (final name in files.keys) name: modified[name] ?? _now,
        };

  final Map<String, Uint8List> files;
  final Map<String, DateTime> modified;

  @override
  final bool initialized;

  @override
  String? currentFileName;

  @override
  final String? appDataPath;

  final Set<String> failingFiles;
  final bool flushError;
  int readCalls = 0;

  @override
  Future<void> flush() async {
    if (flushError) throw StateError('flush failed');
  }

  @override
  Future<List<LogFileInfo>> listFiles() async {
    final infos = [
      for (final name in files.keys)
        LogFileInfo(
          path: name,
          name: name,
          sizeBytes: files[name]!.length,
          modified: modified[name] ?? _now,
        ),
    ];
    infos.sort((a, b) => b.modified.compareTo(a.modified));
    return infos;
  }

  @override
  Future<Uint8List> readRange(String fileId, int start, int end) async {
    readCalls++;
    if (failingFiles.contains(fileId)) {
      throw FileSystemException('cannot read $fileId');
    }
    final data = files[fileId];
    if (data == null) throw ArgumentError('unknown log file');
    final s = start.clamp(0, data.length);
    final e = end.clamp(s, data.length);
    return Uint8List.sublistView(data, s, e);
  }
}

AppLogQueryService _service(
  AppLogFileAccess access, {
  List<Log> Function()? memory,
  int scanBudgetBytes = 2 * 1024 * 1024,
  int maxScanEntries = 20000,
  int maxFiles = 30,
  int resultBudgetChars = 12000,
  int jsonBudgetChars = 16000,
  int jsonBudgetBytes = 64 * 1024,
  Map<String, String> extra = const {},
}) {
  return AppLogQueryService(
    fileAccess: access,
    memoryLogs: memory ?? () => const <Log>[],
    now: () => _now,
    scanBudgetBytes: scanBudgetBytes,
    maxScanEntries: maxScanEntries,
    maxFiles: maxFiles,
    resultBudgetChars: resultBudgetChars,
    jsonBudgetChars: jsonBudgetChars,
    jsonBudgetBytes: jsonBudgetBytes,
    extraPrefixReplacements: extra,
  );
}

AppLogQuery _query(Map<String, dynamic> args) =>
    AppLogQuery.parse(args, now: _now);

class _FixedTimeLog extends Log {
  _FixedTimeLog(this.fixedTime, super.level, super.title, super.content);

  final DateTime fixedTime;

  @override
  DateTime get time => fixedTime;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    LogManager.clear();
    LogManager.recordingEnabled = true;
  });

  tearDown(() {
    LogManager.clear();
    LogManager.recordingEnabled = true;
  });

  group('parseLogLine', () {
    test('解析头部行；非法行返回 null（续行由调用方处理）', () {
      final parsed = parseLogLine(
          '13:02:58.123 [ERROR] [Network] GET https://example.com/a 500');
      expect(parsed, isNotNull);
      expect(parsed!.hour, 13);
      expect(parsed.minute, 2);
      expect(parsed.second, 58);
      expect(parsed.millisecond, 123);
      expect(parsed.level, LogLevel.error);
      expect(parsed.title, 'Network');
      expect(parsed.content, 'GET https://example.com/a 500');

      expect(parseLogLine('continuation line'), isNull);
      expect(parseLogLine('13:02:58.123 [DEBUG] [X] y'), isNull);
      expect(parseLogLine('=== PicaKeep 启动 ==='), isNull);
    });

    test('content 可以为空；title 取第一个 "] " 之前', () {
      final parsed = parseLogLine('00:00:00.000 [INFO] [Title] ');
      expect(parsed, isNotNull);
      expect(parsed!.title, 'Title');
      expect(parsed.content, '');
    });
  });

  group('AppLogSanitizer', () {
    test('裸凭据 canary 全部替换为 <redacted>', () {
      const text = 'Authorization: Bearer AUTH_CANARY\n'
          'Cookie: sid=COOKIE_CANARY\n'
          'GET https://example.com/x?access_token=ACCESS_CANARY\n'
          'GET https://example.com/x?token=TOKEN_CANARY\n'
          'session=SESSION_CANARY\n'
          'session-id=SESSION_ID_CANARY\n'
          'X-Session-Id: HEADER_SESSION_ID_CANARY\n'
          'id_token=ID_TOKEN_CANARY\n'
          'auth_token=AUTH_TOKEN_CANARY\n'
          'sid=SID_CANARY\n'
          'https://example.com/x?sig=SIG_CANARY\n'
          'https://example.com/x?key=KEY_CANARY\n'
          '"secret":"SECRET_CANARY"\n'
          'normal body CANARY_BODY';
      final out = AppLogSanitizer.sanitize(text, prefixReplacements: const {});
      for (final canary in [
        'AUTH_CANARY',
        'COOKIE_CANARY',
        'ACCESS_CANARY',
        'TOKEN_CANARY',
        'SESSION_CANARY',
        'SESSION_ID_CANARY',
        'HEADER_SESSION_ID_CANARY',
        'ID_TOKEN_CANARY',
        'AUTH_TOKEN_CANARY',
        'SID_CANARY',
        'SIG_CANARY',
        'KEY_CANARY',
        'SECRET_CANARY',
      ]) {
        expect(out, isNot(contains(canary)), reason: '$canary 必须被脱敏');
      }
      expect(out, contains(LogCredentialRedactor.replacement));
      expect(out, contains('CANARY_BODY'));
      // \b 边界：tokenizer 不是 token。
      expect(
        AppLogSanitizer.sanitize('tokenizer ready',
            prefixReplacements: const {}),
        contains('tokenizer ready'),
      );
    });

    test('路径前缀替换覆盖 Windows 三种形态，且大小写不敏感', () {
      const prefix = r'C:\Users\Alice\AppData';
      const text = r'C:\Users\Alice\AppData\logs\a.txt|'
          'C:/Users/Alice/AppData/logs/b.txt|'
          'file:///C:/Users/Alice/AppData/logs/c.txt|'
          r'c:\users\alice\appdata\logs\d.txt';
      final out = AppLogSanitizer.sanitize(
        text,
        prefixReplacements: const {
          prefix: '<appdata>',
          'C:/Users/Alice/AppData': '<appdata>',
          'file:///C:/Users/Alice/AppData': '<appdata>',
        },
      );
      expect(out, isNot(contains('Alice')));
      expect(out, isNot(contains('alice')));
      expect(out, contains('<appdata>\\logs\\a.txt'));
      expect(out, contains('<appdata>/logs/b.txt'));
      // file:///C:/... 形态整段（含 scheme）被替换。
      expect(out, contains('<appdata>/logs/c.txt'));
      expect(out, contains('<appdata>\\logs\\d.txt'));
    });

    test('CRLF/CR 统一成 LF', () {
      final out =
          AppLogSanitizer.sanitize('a\r\nb\rc', prefixReplacements: const {});
      expect(out, 'a\nb\nc');
    });
  });

  group('AppLogCursor', () {
    test('文件游标与内存游标都能 encode/tryDecode 往返', () {
      final fileCursor = AppLogCursor(
        fileId: _current,
        offset: 123,
        timeMicros: 1760000000000000,
        since: DateTime(2026, 10, 17, 12),
        until: DateTime(2026, 10, 18, 13),
        fingerprint: const ['error', '下载', 'all', null, null, null, null],
      );
      final fileDecoded = AppLogCursor.tryDecode(fileCursor.encode());
      expect(fileDecoded, isNotNull);
      expect(fileDecoded!.fileId, _current);
      expect(fileDecoded.offset, 123);
      expect(fileDecoded.timeMicros, 1760000000000000);
      expect(fileDecoded.since, DateTime(2026, 10, 17, 12));
      expect(fileDecoded.until, DateTime(2026, 10, 18, 13));

      const memoryCursor = AppLogCursor(
        memoryTimeMicros: 1760000000000001,
        memoryTieIndex: 2,
        fingerprint: ['all', null, 'all', null, null, null, null],
      );
      final memoryDecoded = AppLogCursor.tryDecode(memoryCursor.encode());
      expect(memoryDecoded!.memoryTimeMicros, 1760000000000001);
      expect(memoryDecoded.memoryTieIndex, 2);
    });

    test('兼容无 padding 的 base64url；非法串返回 null', () {
      const cursor = AppLogCursor(
        fileId: _current,
        offset: 5,
        fingerprint: [],
      );
      final encoded = cursor.encode().replaceAll('=', '');
      expect(AppLogCursor.tryDecode(encoded), isNotNull);
      expect(AppLogCursor.tryDecode('not-base64!!'), isNull);
      expect(
          AppLogCursor.tryDecode(base64Url.encode(utf8.encode('{}'))), isNull);
      expect(
        AppLogCursor.tryDecode(base64Url.encode(utf8.encode('{"v":99}'))),
        isNull,
      );
    });

    test('s 晚于 u 视为无效游标', () {
      final encoded = base64Url.encode(utf8.encode(jsonEncode({
        'v': 1,
        'f': _current,
        'o': 0,
        's': DateTime(2026, 10, 18).microsecondsSinceEpoch,
        'u': DateTime(2026, 10, 17).microsecondsSinceEpoch,
        'q': const <Object?>[],
      })));
      expect(AppLogCursor.tryDecode(encoded), isNull);
    });

    test('超大 t/m/s/u micros 视为无效游标', () {
      for (final field in ['t', 'm', 's', 'u']) {
        final payload = <String, Object?>{
          'v': 1,
          'o': 0,
          field: 9000000000000000000,
          'q': const <Object?>[],
        };
        if (field == 'm') {
          payload['i'] = 0;
        } else {
          payload['f'] = _current;
        }
        final encoded = base64Url.encode(utf8.encode(jsonEncode(payload)));
        expect(AppLogCursor.tryDecode(encoded), isNull, reason: '字段 $field');
      }
    });
  });

  group('AppLogQuery.parse', () {
    test('默认值：limit 50 / maxCharsPerEntry 400 / source all / level all', () {
      final query = _query({});
      expect(query.level, isNull);
      expect(query.limit, 50);
      expect(query.maxCharsPerEntry, 400);
      expect(query.source, AppLogSource.all);
      expect(query.includeStack, isFalse);
      expect(query.cursor, isNull);
      expect(query.fileId, isNull);
      expect(query.notes, isEmpty);
    });

    test('level/source 归一化；warn 视为 warning；非法值抛异常', () {
      expect(_query({'level': 'ERROR'}).level, LogLevel.error);
      expect(_query({'level': 'warn'}).level, LogLevel.warning);
      expect(_query({'level': 'all'}).level, isNull);
      expect(_query({'source': 'CURRENT'}).source, AppLogSource.current);
      expect(
        () => _query({'level': 'debug'}),
        throwsA(isA<AppLogQueryException>()),
      );
      expect(
        () => _query({'source': 'memory'}),
        throwsA(isA<AppLogQueryException>()),
      );
    });

    test('limit/maxCharsPerEntry 越界 clamp 并记 notes；非法值抛异常', () {
      final clamped = _query({'limit': 9999, 'maxCharsPerEntry': 99999});
      expect(clamped.limit, 200);
      expect(clamped.maxCharsPerEntry, 1500);
      expect(clamped.notes.length, 2);

      final small = _query({'maxCharsPerEntry': 10});
      expect(small.maxCharsPerEntry, 80);
      expect(small.notes, isNotEmpty);

      expect(() => _query({'limit': 0}), throwsA(isA<AppLogQueryException>()));
      expect(() => _query({'maxCharsPerEntry': -1}),
          throwsA(isA<AppLogQueryException>()));
      expect(
          () => _query({'limit': 'abc'}), throwsA(isA<AppLogQueryException>()));
    });

    test('keyword 截断到 80 字符并记 note；纯空白视为 null', () {
      final query = _query({'keyword': 'k' * 100});
      expect(query.keyword!.length, 80);
      expect(query.notes.single, contains('80'));
      expect(_query({'keyword': '   '}).keyword, isNull);
    });

    test('sinceMinutes 1..10080；超过上限 clamp', () {
      expect(_query({'sinceMinutes': 60}).sinceMinutes, 60);
      final clamped = _query({'sinceMinutes': 99999});
      expect(clamped.sinceMinutes, 10080);
      expect(clamped.notes, isNotEmpty);
      expect(() => _query({'sinceMinutes': 0}),
          throwsA(isA<AppLogQueryException>()));
      expect(() => _query({'sinceMinutes': -5}),
          throwsA(isA<AppLogQueryException>()));
    });

    test('since/until：非法抛异常；since 晚于 now 抛异常；until 晚于 now clamp', () {
      expect(
        () => _query({'since': 'not-a-date'}),
        throwsA(isA<AppLogQueryException>()),
      );
      expect(
        () => _query(
            {'since': _now.add(const Duration(minutes: 1)).toIso8601String()}),
        throwsA(isA<AppLogQueryException>()),
      );
      final futureUntil = _now.add(const Duration(hours: 2)).toIso8601String();
      final clamped = _query({'until': futureUntil});
      expect(clamped.until, _now);
      expect(clamped.notes, isNotEmpty);
    });

    test('since 与 sinceMinutes 同时给时 since 优先并记 note', () {
      final since = _now.subtract(const Duration(hours: 2));
      final query = _query({
        'since': since.toIso8601String(),
        'sinceMinutes': 30,
      });
      expect(query.since, since);
      expect(query.sinceMinutes, 30);
      expect(query.notes.join(), contains('since'));
    });

    test('跨度超过 7 天时 since 收到 until - 7 天', () {
      final until = _now;
      final query = _query({
        'since': until.subtract(const Duration(days: 30)).toIso8601String(),
        'until': until.toIso8601String(),
      });
      expect(
        query.until!.difference(query.since!),
        const Duration(days: 7),
      );
      expect(query.notes, isNotEmpty);
    });

    test('since 晚于 until 抛异常', () {
      expect(
        () => _query({
          'since': _now.toIso8601String(),
          'until': _now.subtract(const Duration(hours: 1)).toIso8601String(),
        }),
        throwsA(isA<AppLogQueryException>()),
      );
    });

    test('fileId 白名单：合法文件名通过，路径穿越/盘符/非白名单拒绝', () {
      expect(_query({'fileId': _current}).fileId, _current);
      for (final bad in [
        '../settings',
        r'C:\Windows\win.ini',
        'picakeep-log-../../x',
        '/data/logs/picakeep-log-20261018_120000.txt',
        'other-log-20261018_120000.txt',
        'picakeep-log-20261018_120000.txt.bak',
      ]) {
        expect(
          () => _query({'fileId': bad}),
          throwsA(isA<AppLogQueryException>()),
          reason: 'fileId "$bad" 必须被拒绝',
        );
      }
    });

    test('includeStack 兼容布尔字符串；未知字段被忽略', () {
      expect(_query({'includeStack': 'true'}).includeStack, isTrue);
      expect(_query({'includeStack': 'false'}).includeStack, isFalse);
      expect(_query({'includeStack': true}).includeStack, isTrue);
      final query = _query({'unknown_field': 'ignored'});
      expect(query.notes.where((n) => n.contains('unknown')), isEmpty);
    });

    test('cursor 长度超过 2048 抛异常', () {
      expect(
        () => _query({'cursor': 'a' * 2049}),
        throwsA(isA<AppLogQueryException>()),
      );
    });
  });

  group('isAllowedAppLogFileName', () {
    test('只接受本应用日志文件名', () {
      expect(isAllowedAppLogFileName(_current), isTrue);
      expect(
          isAllowedAppLogFileName('picakeep-log-20261018_120000.log'), isTrue);
      expect(isAllowedAppLogFileName('picakeep-log-2026_1018.txt'), isFalse);
      expect(isAllowedAppLogFileName('picakeep-log-20261018_120000.txt.bak'),
          isFalse);
      expect(isAllowedAppLogFileName('../picakeep-log-20261018_120000.txt'),
          isFalse);
      expect(
          isAllowedAppLogFileName('PICAKEep-log-20261018_120000.txt'), isFalse);
    });
  });

  group('AppLogQueryService · 基本读取', () {
    test('空日志：ok 形状、items 空、明确 notes、不抛异常', () async {
      final access = _FakeLogFileAccess();
      final result = await _service(access).query(_query({}));
      final data = result.toJson();
      expect(result.returned, 0);
      expect(result.items, isEmpty);
      expect(result.hasMore, isFalse);
      expect(result.nextCursor, isNull);
      expect(data['untrusted'], isTrue);
      expect(
        result.notes.any(
          (n) => n.contains('内存') || n.contains('没有可读取的日志'),
        ),
        isTrue,
      );
      expect(data['scan'], {'files': 0, 'bytes': 0, 'truncated': false});
    });

    test('未初始化（无文件）时走内存兜底；内存条目同走脱敏与预算', () async {
      final memory = [
        Log(LogLevel.error, 'Network',
            'GET https://x.test/?token=MEMORY_CANARY_BODY plain'),
      ];
      final access = _FakeLogFileAccess(initialized: false);
      final result = await _service(access, memory: () => memory)
          .query(_query({'level': 'error'}));
      expect(result.returned, 1);
      expect(result.items.single.title, 'Network');
      expect(
          result.items.single.content, isNot(contains('MEMORY_CANARY_BODY')));
      expect(result.sourceFiles, isEmpty);
      expect(result.notes.any((n) => n.contains('内存日志')), isTrue);
    });

    test('未初始化且内存为空：source=current 明确说明当前没有可读取的日志', () async {
      final result = await _service(_FakeLogFileAccess(initialized: false))
          .query(_query({'source': 'current'}));
      expect(result.returned, 0);
      expect(result.hasMore, isFalse);
      expect(result.notes.any((n) => n.contains('当前没有可读取的日志')), isTrue);
    });

    test('recordingEnabled=false：仍读已有文件，notes 说明记录已关闭', () async {
      LogManager.recordingEnabled = false;
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:30:00.000', 'ERROR', 'Old', 'before off')},
        currentFileName: _current,
      );
      final result = await _service(access).query(_query({}));
      expect(result.returned, 1);
      expect(result.notes.any((n) => n.contains('记录日志已关闭')), isTrue);
    });

    test('recordingEnabled=false 且没有日志：两条说明都在', () async {
      LogManager.recordingEnabled = false;
      final result = await _service(_FakeLogFileAccess()).query(_query({}));
      expect(result.returned, 0);
      expect(result.notes.any((n) => n.contains('记录日志已关闭')), isTrue);
      expect(
        result.notes.any((n) => n.contains('没有可读取的历史日志')),
        isTrue,
      );
    });

    test('sourceFiles 只暴露文件名/size/modified/isCurrent', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:30:00.000', 'INFO', 'A', 'a'),
          _history: _line('12:30:00.000', 'INFO', 'B', 'b'),
        },
        currentFileName: _current,
      );
      final result = await _service(access).query(_query({}));
      expect(result.sourceFiles.length, 2);
      final currentFile = result.sourceFiles.where((f) => f.isCurrent).single;
      expect(currentFile.id, _current);
      expect(currentFile.name, _current);
      expect(currentFile.id, isNot(contains('/')));
      expect(currentFile.id, isNot(contains(r'\')));
      expect(result.toJson()['sourceFiles'], isA<List>());
      final encoded = jsonEncode(result.toJson());
      expect(encoded, isNot(contains('path')));
    });

    test('source=history 只有当前文件时：没有历史日志文件', () async {
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'A', 'a')},
        currentFileName: _current,
      );
      final result =
          await _service(access).query(_query({'source': 'history'}));
      expect(result.returned, 0);
      expect(result.hasMore, isFalse);
      expect(result.notes.any((n) => n.contains('没有历史日志文件')), isTrue);
    });

    test('source=current 文件存在但为空：note 说明没有匹配/可读取记录', () async {
      final access = _FakeLogFileAccess(
        files: {_current: ''},
        currentFileName: _current,
      );
      final result =
          await _service(access).query(_query({'source': 'current'}));
      expect(result.items, isEmpty);
      expect(
        result.notes.any(
          (n) => n.contains('没有匹配') || n.contains('可读取的记录'),
        ),
        isTrue,
      );
    });
  });

  group('AppLogQueryService · 过滤', () {
    test('level 过滤只返回 error', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:00:01.000', 'ERROR', 'E', 'err') +
              _line('12:00:02.000', 'INFO', 'I', 'info') +
              _line('12:00:03.000', 'WARNING', 'W', 'warn'),
        },
        currentFileName: _current,
      );
      final result = await _service(access).query(_query({'level': 'error'}));
      expect(result.returned, 1);
      expect(result.items.single.level, LogLevel.error);
      expect(result.items.single.title, 'E');
    });

    test('keyword 大小写不敏感，匹配 title 或 content', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:00:01.000', 'INFO', 'SocketException', 'boom') +
              _line('12:00:02.000', 'INFO', 'Other', 'DioException caught') +
              _line('12:00:03.000', 'INFO', 'Other', 'nothing'),
        },
        currentFileName: _current,
      );
      final service = _service(access);
      final byTitle =
          await service.query(_query({'keyword': 'socketexception'}));
      expect(byTitle.returned, 1);
      expect(byTitle.items.single.title, 'SocketException');

      final byContent =
          await service.query(_query({'keyword': 'dioexception'}));
      expect(byContent.returned, 1);
      expect(byContent.items.single.content, 'DioException caught');
    });

    test('sinceMinutes / since / until 过滤', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:00:00.000', 'ERROR', 'Old', 'too old') +
              _line('12:45:00.000', 'ERROR', 'Mid', 'in range') +
              _line('12:55:00.000', 'ERROR', 'New', 'newer'),
        },
        currentFileName: _current,
      );
      final service = _service(access);
      final byMinutes = await service.query(_query({'sinceMinutes': 30}));
      expect(byMinutes.items.map((e) => e.title), ['New', 'Mid']);

      final bySince = await service.query(_query({
        'since': DateTime(2026, 10, 18, 12, 50).toIso8601String(),
      }));
      expect(bySince.items.map((e) => e.title), ['New']);

      final byUntil = await service.query(_query({
        'until': DateTime(2026, 10, 18, 12, 50).toIso8601String(),
      }));
      expect(byUntil.items.map((e) => e.title), ['Mid', 'Old']);
    });

    test('includeStack=false 只留首行；true 保留多行且不吞掉下一条', () async {
      final raw = StringBuffer()
        ..write(_line(
          '12:00:00.000',
          'ERROR',
          'Stack',
          'DioException: failed\n'
              '  at foo (package:x.dart:1)\n'
              '  at bar (package:x.dart:2)',
        ))
        ..write(_line('12:00:01.000', 'ERROR', 'Next', 'second'));
      final access = _FakeLogFileAccess(
        files: {_current: raw.toString()},
        currentFileName: _current,
      );
      final service = _service(access);
      final withoutStack = await service.query(_query({}));
      expect(withoutStack.items.map((e) => e.title), ['Next', 'Stack']);
      final stackEntry = withoutStack.items.last;
      expect(stackEntry.content, 'DioException: failed');
      expect(stackEntry.truncated, isTrue);

      final withStack = await service.query(_query({'includeStack': true}));
      final fullEntry = withStack.items.last;
      expect(fullEntry.content, contains('at foo'));
      expect(fullEntry.content, contains('at bar'));
      expect(fullEntry.content, contains('\n'));
    });

    test('maxCharsPerEntry 截断并标记 truncated', () async {
      final long = 'x' * 600;
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'Long', long)},
        currentFileName: _current,
      );
      final result =
          await _service(access).query(_query({'maxCharsPerEntry': 80}));
      expect(result.items.single.content.length, lessThanOrEqualTo(81));
      expect(result.items.single.content.endsWith('…'), isTrue);
      expect(result.items.single.truncated, isTrue);
    });
  });

  group('AppLogQueryService · 分页', () {
    test('同文件游标翻页不重不漏', () async {
      final buffer = StringBuffer();
      for (var i = 0; i < 10; i++) {
        buffer.write(_line(
          '12:0$i:00.000',
          'INFO',
          'T$i',
          'content $i',
        ));
      }
      final access = _FakeLogFileAccess(
        files: {_current: buffer.toString()},
        currentFileName: _current,
      );
      final service = _service(access);
      final seen = <String>[];
      String? cursor;
      for (var page = 0; page < 10; page++) {
        final result = await service.query(_query({
          'limit': 3,
          'cursor': cursor,
        }));
        seen.addAll(result.items.map((e) => e.title));
        if (!result.hasMore) break;
        cursor = result.nextCursor;
        expect(cursor, isNotNull);
      }
      expect(
          seen, ['T9', 'T8', 'T7', 'T6', 'T5', 'T4', 'T3', 'T2', 'T1', 'T0']);
      expect(seen.toSet().length, seen.length);
    });

    test('跨文件：page1 返回 current + history，page2 不再返回 current', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:30:00.000', 'INFO', 'C1', 'current one'),
          _history: _line('12:00:00.000', 'INFO', 'H1', 'history one') +
              _line('12:10:00.000', 'INFO', 'H2', 'history two'),
        },
        currentFileName: _current,
      );
      final service = _service(access);
      final page1 = await service.query(_query({'limit': 2}));
      expect(page1.items.map((e) => e.title), ['C1', 'H2']);
      expect(page1.hasMore, isTrue);
      expect(page1.nextCursor, isNotNull);

      final page2 =
          await service.query(_query({'limit': 2, 'cursor': page1.nextCursor}));
      expect(page2.items.map((e) => e.title), ['H1']);
      expect(page2.hasMore, isFalse);
      expect(page2.nextCursor, isNull);
      // should：page2 的候选文件范围不再包含 current。
      expect(page2.sourceFiles.any((file) => file.isCurrent), isFalse);
    });

    test('limit=200 且字符/JSON 预算受限：分页不重不漏', () async {
      final buffer = StringBuffer();
      for (var i = 0; i < 300; i++) {
        buffer.write(_line(
          '12:00:00.000',
          'INFO',
          'T$i',
          'x' * 120,
        ));
      }
      final access = _FakeLogFileAccess(
        files: {_current: buffer.toString()},
        currentFileName: _current,
      );
      final service = _service(
        access,
        resultBudgetChars: 4000,
        jsonBudgetChars: 6000,
      );
      final seen = <String>[];
      String? cursor;
      for (var page = 0; page < 30; page++) {
        final result =
            await service.query(_query({'limit': 200, 'cursor': cursor}));
        expect(result.returned, lessThanOrEqualTo(200));
        expect(result.matched, lessThanOrEqualTo(201));
        seen.addAll(result.items.map((e) => e.title));
        if (!result.hasMore) break;
        cursor = result.nextCursor;
        expect(cursor, isNotNull);
      }
      expect(seen.length, 300);
      expect(seen.toSet().length, 300);
    });

    test('fileId 覆盖 source：两种矛盾组合都按 fileId 返回', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:30:00.000', 'INFO', 'C', 'current'),
          _history: _line('12:00:00.000', 'INFO', 'H', 'history'),
        },
        currentFileName: _current,
      );
      final service = _service(access);

      final historyWithCurrent = await service.query(_query({
        'fileId': _history,
        'source': 'current',
      }));
      expect(historyWithCurrent.items.map((e) => e.title), ['H']);

      final currentWithHistory = await service.query(_query({
        'fileId': _current,
        'source': 'history',
      }));
      expect(currentWithHistory.items.map((e) => e.title), ['C']);
    });

    test('until 被 now 截断 + cursor：时间窗冻结，不因 now 前进报筛选不一致', () async {
      var now = _now;
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:00:00.000', 'ERROR', 'A', 'a') +
              _line('12:01:00.000', 'ERROR', 'B', 'b') +
              _line('12:02:00.000', 'ERROR', 'C', 'c'),
        },
        currentFileName: _current,
      );
      final service = AppLogQueryService(
        fileAccess: access,
        memoryLogs: () => const [],
        now: () => now,
      );
      final until = _now.add(const Duration(hours: 2)).toIso8601String();
      final first = await service.query(
        AppLogQuery.parse({'limit': 1, 'until': until}, now: now),
      );
      expect(first.nextCursor, isNotNull);

      now = now.add(const Duration(seconds: 5));
      final second = await service.query(AppLogQuery.parse(
        {'limit': 1, 'until': until, 'cursor': first.nextCursor},
        now: now,
      ));
      expect(second.items, isNotEmpty);
      expect(second.items.single.title, 'B');
    });

    test('游标换筛选条件：明确异常', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:00:00.000', 'ERROR', 'E', 'e') +
              _line('12:01:00.000', 'INFO', 'I', 'i'),
        },
        currentFileName: _current,
      );
      final service = _service(access);
      final first = await service.query(_query({'limit': 1}));
      expect(first.nextCursor, isNotNull);
      await expectLater(
        service.query(
            _query({'limit': 1, 'cursor': first.nextCursor, 'level': 'error'})),
        throwsA(isA<AppLogQueryException>()),
      );
    });

    test('游标文件已被清理：返回空 + 明确 note，不重启', () async {
      final access = _FakeLogFileAccess(
        files: {
          _history: _line('12:00:00.000', 'INFO', 'H1', 'a') +
              _line('12:10:00.000', 'INFO', 'H2', 'b'),
        },
        currentFileName: null,
      );
      final service = _service(access);
      final first = await service.query(_query({'limit': 1}));
      expect(first.nextCursor, isNotNull);
      access.files.clear();
      final second = await service.query(_query({
        'limit': 1,
        'cursor': first.nextCursor,
      }));
      expect(second.returned, 0);
      expect(second.hasMore, isFalse);
      expect(
        second.notes.any((n) => n.contains('已不存在')),
        isTrue,
      );
    });

    test('无效 cursor 抛明确异常', () async {
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'A', 'a')},
        currentFileName: _current,
      );
      await expectLater(
        _service(access).query(_query({'cursor': 'garbage'})),
        throwsA(isA<AppLogQueryException>()),
      );
    });

    test('cursor.t 超大值 → “cursor 无效”异常（不落到 generic 失败）', () async {
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'A', 'a')},
        currentFileName: _current,
      );
      final badCursor = base64Url.encode(utf8.encode(jsonEncode({
        'v': 1,
        'f': _current,
        'o': 0,
        't': 9000000000000000000,
        'q': const <Object?>[],
      })));
      await expectLater(
        _service(access).query(_query({'cursor': badCursor})),
        throwsA(
          predicate<AppLogQueryException>(
            (error) => error.message.contains('cursor 无效'),
          ),
        ),
      );
    });

    test('内存游标同一微秒多条不重不漏（tieIndex 累加）', () async {
      final same = DateTime(2026, 10, 18, 12, 0, 0, 0, 123);
      final memory = [
        _FixedTimeLog(same, LogLevel.info, 'M1', 'a'),
        _FixedTimeLog(same, LogLevel.info, 'M2', 'b'),
        _FixedTimeLog(same, LogLevel.info, 'M3', 'c'),
        _FixedTimeLog(
            same.add(const Duration(seconds: 1)), LogLevel.info, 'M4', 'd'),
      ];
      final service = _service(_FakeLogFileAccess(initialized: false),
          memory: () => memory);
      final seen = <String>[];
      String? cursor;
      for (var page = 0; page < 8; page++) {
        final result =
            await service.query(_query({'limit': 1, 'cursor': cursor}));
        seen.addAll(result.items.map((e) => e.title));
        if (!result.hasMore) break;
        cursor = result.nextCursor;
        expect(cursor, isNotNull);
      }
      expect(seen.toSet(), {'M1', 'M2', 'M3', 'M4'});
      expect(seen.length, 4);
    });
  });

  group('AppLogQueryService · 时间推断', () {
    test('跨午夜：更早的 time-of-day 更大时减一天并标记 timeEstimated', () async {
      final access = _FakeLogFileAccess(
        files: {
          'picakeep-log-20261017_235900.txt':
              _line('23:59:00.000', 'INFO', 'BeforeMidnight', 'a') +
                  _line('00:01:00.000', 'INFO', 'AfterMidnight', 'b'),
        },
        modified: {
          'picakeep-log-20261017_235900.txt': DateTime(2026, 10, 18, 0, 2),
        },
        currentFileName: 'picakeep-log-20261017_235900.txt',
      );
      final result = await _service(access).query(_query({}));
      expect(result.items.map((e) => e.title),
          ['AfterMidnight', 'BeforeMidnight']);
      final before = result.items.last;
      final after = result.items.first;
      expect(after.timeEstimated, isFalse);
      expect(after.time, DateTime(2026, 10, 18, 0, 1));
      expect(before.timeEstimated, isTrue);
      expect(before.time, DateTime(2026, 10, 17, 23, 59));
    });

    test('跨多日：连续向前推天', () async {
      final access = _FakeLogFileAccess(
        files: {
          'picakeep-log-20261016_220000.txt':
              _line('22:00:00.000', 'INFO', 'D1', 'a') +
                  _line('23:00:00.000', 'INFO', 'D1b', 'b') +
                  _line('00:00:00.000', 'INFO', 'D2', 'c') +
                  _line('01:00:00.000', 'INFO', 'D2b', 'd'),
        },
        modified: {
          'picakeep-log-20261016_220000.txt': DateTime(2026, 10, 18, 1, 5),
        },
        currentFileName: 'picakeep-log-20261016_220000.txt',
      );
      final result = await _service(access).query(_query({}));
      final byTitle = {for (final item in result.items) item.title: item};
      expect(byTitle['D2b']!.time, DateTime(2026, 10, 18, 1));
      expect(byTitle['D2']!.time, DateTime(2026, 10, 18, 0));
      expect(byTitle['D1b']!.time, DateTime(2026, 10, 17, 23));
      expect(byTitle['D1']!.time, DateTime(2026, 10, 17, 22));
      // 只有“发生减天”的那一条标记为推断；同一段内的更早条目沿用已减过的日期。
      expect(byTitle['D1b']!.timeEstimated, isTrue);
      expect(byTitle['D1']!.timeEstimated, isFalse);
      expect(byTitle['D2']!.timeEstimated, isFalse);
    });

    test('\\r\\n 与多行 stack 解析正确', () async {
      const raw = '12:00:00.000 [ERROR] [CRLF] first\r\n'
          '  stack line\r\n'
          '12:00:01.000 [INFO] [Next] second\r\n';
      final access = _FakeLogFileAccess(
        files: {_current: raw},
        currentFileName: _current,
      );
      final result =
          await _service(access).query(_query({'includeStack': true}));
      expect(result.items.map((e) => e.title), ['Next', 'CRLF']);
      expect(result.items.last.content, contains('stack line'));
      expect(result.items.last.content, isNot(contains('\r')));
    });
  });

  group('AppLogQueryService · 上限与预算', () {
    test('返回字符预算：提前停止并给可继续的 cursor', () async {
      final buffer = StringBuffer();
      for (var i = 0; i < 40; i++) {
        buffer.write(_line(
          '12:${i.toString().padLeft(2, '0')}:00.000',
          'INFO',
          'T$i',
          'y' * 300,
        ));
      }
      final access = _FakeLogFileAccess(
        files: {_current: buffer.toString()},
        currentFileName: _current,
      );
      final result = await _service(access, resultBudgetChars: 500)
          .query(_query({'limit': 50}));
      expect(result.returned, lessThan(40));
      expect(result.returned, greaterThan(0));
      expect(result.hasMore, isTrue);
      expect(result.nextCursor, isNotNull);
      expect(
        result.notes.any((n) => n.contains('12000') || n.contains('返回上限')),
        isTrue,
      );
    });

    test('data JSON 字符/字节硬上限：从最旧条目丢弃且 cursor 不跳条', () async {
      final buffer = StringBuffer();
      for (var i = 0; i < 20; i++) {
        buffer.write(_line(
          '12:${i.toString().padLeft(2, '0')}:00.000',
          'INFO',
          'T$i',
          'z' * 200,
        ));
      }
      final access = _FakeLogFileAccess(
        files: {_current: buffer.toString()},
        currentFileName: _current,
      );
      final result = await _service(access, jsonBudgetChars: 1200)
          .query(_query({'limit': 50}));
      expect(result.returned, greaterThan(0));
      expect(result.returned, lessThan(20));
      expect(result.hasMore, isTrue);
      expect(result.nextCursor, isNotNull);
      expect(jsonEncode(result.toJson()).length, lessThanOrEqualTo(1200));
      // should：JSON 预算部分丢弃必须显式 note，模型才知道用 cursor 继续。
      expect(
        result.notes.any((n) => n.contains('data 上限') || n.contains('丢弃最旧')),
        isTrue,
      );
    });

    test('全部条目因硬上限被丢弃：空结果 + hasMore=false + note，不给跳条游标', () async {
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'A', 'a')},
        currentFileName: _current,
      );
      final result =
          await _service(access, jsonBudgetBytes: 1).query(_query({}));
      expect(result.items, isEmpty);
      expect(result.returned, 0);
      expect(result.hasMore, isFalse);
      expect(result.nextCursor, isNull);
      expect(result.notes.any((n) => n.contains('硬上限')), isTrue);
    });

    test('扫描字节预算耗尽：scanTruncated + hasMore + note', () async {
      final buffer = StringBuffer();
      for (var i = 0; i < 300; i++) {
        buffer.write(_line(
          '12:00:00.000',
          'INFO',
          'Long',
          'q' * 100,
        ));
      }
      final access = _FakeLogFileAccess(
        files: {_current: buffer.toString()},
        currentFileName: _current,
      );
      final result = await _service(access, scanBudgetBytes: 4096)
          .query(_query({'limit': 200}));
      expect(result.scanTruncated, isTrue);
      expect(result.hasMore, isTrue);
      expect(result.nextCursor, isNotNull);
      expect(result.notes.any((n) => n.contains('扫描上限')), isTrue);
    });

    test('maxScanEntries 上限同样标记 scanTruncated', () async {
      final buffer = StringBuffer();
      for (var i = 0; i < 50; i++) {
        buffer.write(_line(
          '12:${i.toString().padLeft(2, '0')}:00.000',
          'INFO',
          'T$i',
          'v',
        ));
      }
      final access = _FakeLogFileAccess(
        files: {_current: buffer.toString()},
        currentFileName: _current,
      );
      final result = await _service(access, maxScanEntries: 5)
          .query(_query({'limit': 200}));
      expect(result.scanTruncated, isTrue);
      expect(result.returned, lessThanOrEqualTo(5));
      expect(result.hasMore, isTrue);
    });

    test('since 截止：hasMore=false 且不给 cursor（即使刚好返回 limit 条）', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('11:00:00.000', 'ERROR', 'OutOfRange', 'b') +
              _line('12:00:00.000', 'ERROR', 'InRange', 'a'),
        },
        currentFileName: _current,
      );
      final result = await _service(access).query(_query({
        'limit': 1,
        'since': DateTime(2026, 10, 18, 11, 30).toIso8601String(),
      }));
      expect(result.returned, 1);
      expect(result.items.single.title, 'InRange');
      expect(result.hasMore, isFalse);
      expect(result.nextCursor, isNull);
    });

    test('空时间窗：since 不早于 until 直接返回空 + note', () async {
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'A', 'a')},
        currentFileName: _current,
      );
      final result = await _service(access).query(
        AppLogQuery(
          since: DateTime(2026, 10, 18, 12),
          until: DateTime(2026, 10, 18, 12),
        ),
      );
      expect(result.items, isEmpty);
      expect(result.hasMore, isFalse);
      expect(result.notes.any((n) => n.contains('时间范围为空')), isTrue);
    });
  });

  group('AppLogQueryService · 脱敏与安全', () {
    test('canary 全链路：返回 JSON 不含任何原始凭据', () async {
      final access = _FakeLogFileAccess(
        appDataPath: _appData,
        files: {
          _current: _line(
            '12:00:00.000',
            'ERROR',
            'Creds',
            'Authorization: Bearer AUTH_CANARY\n'
                'Cookie: sid=COOKIE_CANARY\n'
                'GET https://example.com/x?access_token=ACCESS_CANARY\n'
                'GET https://example.com/x?token=TOKEN_CANARY\n'
                'session=SESSION_CANARY sid=SID_CANARY\n'
                'session-id=SESSION_ID_CANARY\n'
                'X-Session-Id: HEADER_SESSION_ID_CANARY\n'
                'id_token=ID_TOKEN_CANARY\n'
                'auth_token=AUTH_TOKEN_CANARY\n'
                'https://example.com/x?sig=SIG_CANARY&key=KEY_CANARY\n'
                '"secret":"SECRET_CANARY"\n',
          ),
        },
        currentFileName: _current,
      );
      final result =
          await _service(access).query(_query({'includeStack': true}));
      final encoded = jsonEncode(result.toJson());
      for (final canary in [
        'AUTH_CANARY',
        'COOKIE_CANARY',
        'ACCESS_CANARY',
        'TOKEN_CANARY',
        'SESSION_CANARY',
        'SESSION_ID_CANARY',
        'HEADER_SESSION_ID_CANARY',
        'ID_TOKEN_CANARY',
        'AUTH_TOKEN_CANARY',
        'SID_CANARY',
        'SIG_CANARY',
        'KEY_CANARY',
        'SECRET_CANARY',
      ]) {
        expect(encoded, isNot(contains(canary)), reason: '$canary 泄露');
      }
    });

    test('keyword 匹配脱敏后文本：原文 canary 不能作为存在性侧信道（M1）', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line(
            '12:00:00.000',
            'ERROR',
            'Network',
            'GET https://example.com/x?token=TOKEN_CANARY 401',
          ),
        },
        currentFileName: _current,
      );
      final service = _service(access);

      final byCanary = await service.query(_query({'keyword': 'TOKEN_CANARY'}));
      expect(byCanary.matched, 0);
      expect(byCanary.items, isEmpty);

      final byKey = await service.query(_query({'keyword': 'token'}));
      expect(byKey.matched, 1);
      expect(byKey.items.single.content, contains('<redacted>'));
      expect(byKey.items.single.content, isNot(contains('TOKEN_CANARY')));
    });

    test('内存兜底 keyword 同样匹配脱敏后文本（M1）', () async {
      final memory = [
        Log(LogLevel.error, 'Net', 'token=MEMORY_TOKEN_CANARY failed'),
      ];
      final service = _service(_FakeLogFileAccess(initialized: false),
          memory: () => memory);
      final byCanary =
          await service.query(_query({'keyword': 'MEMORY_TOKEN_CANARY'}));
      expect(byCanary.matched, 0);
      expect(byCanary.items, isEmpty);

      final byKey = await service.query(_query({'keyword': 'token'}));
      expect(byKey.matched, 1);
      expect(byKey.items.single.content, contains('<redacted>'));
    });

    test('App 数据目录/下载根/home 前缀脱敏；三种 Windows 形态全覆盖', () async {
      final home =
          Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
      final buffer = StringBuffer()
        ..write(_line('12:00:00.000', 'ERROR', 'Paths', '$_appData\\logs\\a'))
        ..write('C:/Users/Alice/AppData/Roaming/shiki/picakeep/logs/b\n')
        ..write(
            'file:///C:/Users/Alice/AppData/Roaming/shiki/picakeep/logs/c\n');
      if (home != null && home.length >= 3) {
        buffer.write('$home/docs/d\n');
        buffer.write('${home.replaceAll('\\', '/')}/docs/e\n');
      }
      final access = _FakeLogFileAccess(
        files: {_current: buffer.toString()},
        currentFileName: _current,
      );
      final result = await _service(
        access,
        extra: {r'D:\PicaKeepDownloads': '<download>'},
      ).query(_query({'includeStack': true}));
      final data = result.toJson();
      final encoded = jsonEncode(data);
      expect(encoded, isNot(contains('Alice')));
      expect(encoded, contains('<appdata>'));
      if (home != null && home.length >= 3) {
        expect(encoded, contains('<home>'));
      }
    });

    test('下载根 extraPrefixReplacements 三种形态脱敏', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:00:00.000', 'ERROR', 'Download',
              r'D:\PicaKeepDownloads\comic\1.jpg D:/PicaKeepDownloads/comic/2.jpg'),
        },
        currentFileName: _current,
      );
      final result = await _service(
        access,
        extra: {r'D:\PicaKeepDownloads': '<download>'},
      ).query(_query({'includeStack': true}));
      final content = result.items.single.content;
      expect(content, isNot(contains('PicaKeepDownloads')));
      expect(content, contains('<download>'));
    });

    test('下载根前缀双向分隔符：prefix 用 /、日志用 \\ 也能脱敏', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:00:00.000', 'ERROR', 'Download',
              r'D:\PicaKeepDownloads\comic\1.jpg'),
        },
        currentFileName: _current,
      );
      final result = await _service(
        access,
        extra: {'D:/PicaKeepDownloads': '<download>'},
      ).query(_query({'includeStack': true}));
      final content = result.items.single.content;
      expect(content, isNot(contains('PicaKeepDownloads')));
      expect(content, contains('<download>'));
    });

    test('文件读取失败：跳过并 note，不泄露路径；其他文件仍可读', () async {
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:30:00.000', 'INFO', 'C', 'c'),
          _history: _line('12:00:00.000', 'INFO', 'H', 'h'),
        },
        currentFileName: _current,
        failingFiles: {_history},
      );
      final result = await _service(access).query(_query({}));
      expect(result.returned, 1);
      expect(result.items.single.title, 'C');
      expect(result.notes.any((n) => n.contains('读取失败')), isTrue);
      expect(result.notes.any((n) => n.contains('Alice')), isFalse);
    });

    test('文件游标 + 所有文件读取失败：不回退内存', () async {
      final memory = [Log(LogLevel.error, 'MEM', 'memory fallback canary')];
      final access = _FakeLogFileAccess(
        files: {
          _current: _line('12:00:00.000', 'ERROR', 'A', 'a') +
              _line('12:01:00.000', 'ERROR', 'B', 'b'),
        },
        currentFileName: _current,
        failingFiles: <String>{},
      );
      final service = _service(access, memory: () => memory);
      final first = await service.query(_query({'limit': 1}));
      expect(first.nextCursor, isNotNull);
      access.failingFiles.add(_current);
      final second = await service.query(
        _query({'limit': 1, 'cursor': first.nextCursor}),
      );
      expect(second.items, isEmpty);
      expect(second.hasMore, isFalse);
      expect(second.notes.any((n) => n.contains('读取失败')), isTrue);
      expect(second.notes.any((n) => n.contains('内存')), isFalse);
    });

    test('fileId 指定文件不可读：不回退内存，返回空 + note', () async {
      final memory = [Log(LogLevel.error, 'MEM', 'memory fallback canary')];
      final access = _FakeLogFileAccess(
        files: {_history: _line('12:00:00.000', 'ERROR', 'H', 'h')},
        currentFileName: null,
        failingFiles: {_history},
      );
      final result = await _service(access, memory: () => memory).query(
        _query({'fileId': _history}),
      );
      expect(result.items, isEmpty);
      expect(result.hasMore, isFalse);
      expect(result.notes.any((n) => n.contains('读取失败')), isTrue);
      expect(result.notes.any((n) => n.contains('内存')), isFalse);
    });

    test('fileId 不存在：明确异常，提示先查 sourceFiles', () async {
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'A', 'a')},
        currentFileName: _current,
      );
      await expectLater(
        _service(access).query(_query({
          'fileId': 'picakeep-log-20200101_000000.txt',
        })),
        throwsA(isA<AppLogQueryException>()),
      );
    });

    test('flush 失败：不抛异常，note 说明最近几秒可能缺失', () async {
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'A', 'a')},
        currentFileName: _current,
        flushError: true,
      );
      final result = await _service(access).query(_query({}));
      expect(result.returned, 1);
      expect(result.notes.any((n) => n.contains('尚未完全落盘')), isTrue);
    });

    test('notes 固定两条在最前，去重、最多 10 条、单条不超过 160 字符', () async {
      final access = _FakeLogFileAccess(
        files: {_current: _line('12:00:00.000', 'INFO', 'A', 'a')},
        currentFileName: _current,
      );
      final result = await _service(access, scanBudgetBytes: 1)
          .query(_query({'limit': 999}));
      expect(result.notes.first, contains('不可信'));
      expect(result.notes[1], contains('脱敏'));
      expect(result.notes.length, lessThanOrEqualTo(10));
      for (final note in result.notes) {
        expect(note.length, lessThanOrEqualTo(160));
      }
    });

    test('maxFiles 只扫描配置的文件数量', () async {
      final files = <String, String>{};
      for (var i = 0; i < 5; i++) {
        final name = 'picakeep-log-2026101${i}_120000.txt';
        files[name] = _line('12:00:00.000', 'INFO', 'F$i', 'a');
      }
      final access = _FakeLogFileAccess(files: files);
      final result = await _service(access, maxFiles: 2).query(_query({}));
      expect(result.sourceFiles.length, 2);
      expect(result.scannedFiles, lessThanOrEqualTo(2));
    });
  });
}
