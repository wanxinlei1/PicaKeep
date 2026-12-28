/// 052 · 历史记录点击打开方式：纯定义 / 位置钳制 / 决策矩阵 / 候选桥接。
///
/// 本文件只覆盖**纯函数与纯模型**，不碰 IO、不读 `appdata`、不 pump Widget：
/// 1. 设置索引与三档归一化（方案 A：`settings[178]`，177 空占位）；
/// 2. `historyReadPosition` 的按类型基准（下载器 0 基 / 本地库 1 基混合）
///    与"能证明不可读时收敛"的顺序；
/// 3. `decideHistoryOpenAction` 的三档 × 目标类型 × 解锁提示矩阵；
/// 4. `History.candidateDownloadIds()` ↔ `DownloadedItem.id` 的桥接对照表
///    —— 这张表钉住 044 的既有缺口（EH / Pixiv / Komiic 不桥接），
///    决定真机验收 C 的分组，**不得**为了让表格好看而修改断言。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/foundation/declarative_identity.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/pages/history_open.dart';

History _history({
  HistoryType type = const HistoryType(2), // jmComic
  int ep = 2,
  int page = 5,
  int? maxPage,
  String target = '1472970',
}) =>
    History(type, DateTime(2026, 10, 18), '标题', '作者', '', ep, page, target,
        const <int>{}, maxPage);

DownloadedJmComic _jmItem({
  List<int> downloaded = const [0, 1],
  List<String> epNames = const ['第1话', '第2话', '第3话'],
}) =>
    DownloadedJmComic(
      comicId: '1472970',
      name: '本地标题',
      downloadedChapters: downloaded,
      epNames: epNames,
    );

/// 本地库条目：多章目录 / zip 子目录的 `episodeFiles` key 从 1 开始，
/// 单章扁平目录 key 为 0（证据：local_library_static.dart:196-205）。
LocalLibraryComicItem _localItem({
  required Map<int, List<String>> episodeFiles,
  required List<int> downloadedKeys,
  required List<String> names,
}) =>
    LocalLibraryComicItem(
      itemId: 'local_album::demo',
      originalId: 'local_album::demo',
      type: DownloadType.other,
      name: '本地图集',
      subTitle: '作者',
      tags: const <String>[],
      sourceDisplayName: '图集',
      fileSystemPath: '/tmp/demo',
      episodeFiles: episodeFiles,
      downloadedEps: downloadedKeys,
      eps: names,
      localCoverPath: null,
      localStorageExists: true,
      canDelete: false,
      aliases: const <String>['local_album::demo'],
    );

void main() {
  group('设置定义与归一化', () {
    test('方案 A：新布局索引 140（旧 178；旧 177 空占位 → 新 109 预留）', () {
      expect(historyOpenModeSettingIndex, 140);
    });

    test('三档取值常量与枚举一一对应', () {
      expect(historyOpenModeDetailFirst, '0');
      expect(historyOpenModeDirectRead, '1');
      expect(historyOpenModeAsk, '2');
      expect(historyOpenModeFromSetting('0'), HistoryOpenMode.detailFirst);
      expect(historyOpenModeFromSetting('1'), HistoryOpenMode.directRead);
      expect(historyOpenModeFromSetting('2'), HistoryOpenMode.ask);
    });

    test('归一化：只认精确的三档', () {
      expect(normalizeHistoryOpenMode('0'), '0');
      expect(normalizeHistoryOpenMode('1'), '1');
      expect(normalizeHistoryOpenMode('2'), '2');
    });

    test('归一化：null/空串/越界/带空白/非法词一律回落详情页优先', () {
      for (final value in [
        null,
        '',
        '3',
        '-1',
        ' 1',
        '1 ',
        'true',
        'ask',
        'DIRECT',
        '0x1',
      ]) {
        expect(normalizeHistoryOpenMode(value), historyOpenModeDetailFirst,
            reason: '非法值 "$value" 必须回落 0，不能意外开启直读');
      }
    });
  });

  group('historyReadPosition：下载器 0 基', () {
    test('JM 在范围内：ep/page 原样', () {
      expect(historyReadPosition(_history(ep: 2, page: 5), _jmItem()),
          (ep: 2, page: 5));
    });

    test('JM 目标话未下载：回退到不高于目标的最近已下载话', () {
      expect(
        historyReadPosition(
          _history(ep: 3),
          _jmItem(downloaded: const [0, 1]),
        ),
        (ep: 2, page: 5),
      );
    });

    test('JM 超出章节总数：先按章节数上界收敛，再回退', () {
      expect(
        historyReadPosition(
          _history(ep: 9),
          _jmItem(downloaded: const [0, 1]),
        ),
        (ep: 2, page: 5),
      );
    });

    test('JM 已下载话有空洞：回退到不高于目标的最近一话', () {
      expect(
        historyReadPosition(
          _history(ep: 2),
          _jmItem(downloaded: const [0, 2]),
        ),
        (ep: 1, page: 5),
      );
    });

    test('JM 只下载了第 2 话、历史 ep=1：回退到唯一已下载话', () {
      expect(
        historyReadPosition(
          _history(ep: 1),
          _jmItem(downloaded: const [1]),
        ),
        (ep: 2, page: 5),
      );
    });

    test('ep/page 为 0：收敛到 1', () {
      expect(
        historyReadPosition(_history(ep: 0, page: 0), _jmItem()),
        (ep: 1, page: 1),
      );
    });

    test('页数上界：超过 maxPage 时钳到 maxPage', () {
      expect(
        historyReadPosition(
          _history(ep: 2, page: 99, maxPage: 20),
          _jmItem(),
        ),
        (ep: 2, page: 20),
      );
    });

    test('maxPage 为 0 或 null：不做页数钳制', () {
      for (final maxPage in [0, null]) {
        expect(
          historyReadPosition(
            _history(ep: 2, page: 99, maxPage: maxPage),
            _jmItem(),
          ),
          (ep: 2, page: 99),
          reason: 'maxPage=$maxPage 时不能用 0 或 null 把页数压掉',
        );
      }
    });

    test('无已下载信息（等价远程库）：只做上界钳制', () {
      expect(
        historyReadPosition(
          _history(ep: 2, page: 5),
          _jmItem(downloaded: const []),
        ),
        (ep: 2, page: 5),
      );
    });

    test('单话条目：统一落 ep=1', () {
      expect(
        historyReadPosition(
          _history(ep: 5),
          _jmItem(downloaded: const [], epNames: const ['EP 1']),
        ),
        (ep: 1, page: 5),
      );
    });
  });

  group('historyReadPosition：本地库条目 1 基/混合', () {
    LocalLibraryComicItem multiChapter() => _localItem(
          episodeFiles: const {
            1: ['/tmp/demo/1/1.jpg'],
            2: ['/tmp/demo/2/1.jpg'],
            3: ['/tmp/demo/3/1.jpg'],
          },
          downloadedKeys: const [1, 2, 3],
          names: const ['第1话', '第2话', '第3话'],
        );

    test('多章目录 ep=1：禁止按 0 基判成未下载、跳到第 2 章', () {
      expect(historyReadPosition(_history(ep: 1), multiChapter()),
          (ep: 1, page: 5));
    });

    test('多章目录末章：原样保留', () {
      expect(historyReadPosition(_history(ep: 3), multiChapter()),
          (ep: 3, page: 5));
    });

    test('多章目录超界：按 eps.length 钳到末章', () {
      expect(historyReadPosition(_history(ep: 9), multiChapter()),
          (ep: 3, page: 5));
    });

    test('zip 子目录 2 章、历史 ep=3：钳到第 2 章', () {
      final item = _localItem(
        episodeFiles: const {
          1: ['/tmp/demo/1/1.jpg'],
          2: ['/tmp/demo/2/1.jpg'],
        },
        downloadedKeys: const [1, 2],
        names: const ['第1话', '第2话'],
      );
      expect(historyReadPosition(_history(ep: 3), item), (ep: 2, page: 5));
    });

    test('单章扁平目录（key 0）：落 ep=1', () {
      final item = _localItem(
        episodeFiles: const {
          0: ['/tmp/demo/1.jpg'],
        },
        downloadedKeys: const [0],
        names: const ['共 1 话'],
      );
      expect(historyReadPosition(_history(ep: 2), item), (ep: 1, page: 5));
    });
  });

  group('decideHistoryOpenAction：三档 × 目标类型 × 解锁提示', () {
    const online = HistoryOpenOnline('jm', SizedBox.shrink());
    final localItem = _jmItem();
    final local = HistoryOpenLocal(localItem);
    final history = _history(ep: 2, page: 5);

    test('Unavailable：三档都只提示，绝不弹菜单', () {
      const target = HistoryOpenUnavailable('原因');
      for (final mode in HistoryOpenMode.values) {
        for (final hint in HistoryLocalReadHint.values) {
          final action = decideHistoryOpenAction(history, target, mode,
              hint: hint);
          expect(action, isA<HistoryOpenTellUnavailable>(),
              reason: 'mode=$mode hint=$hint');
          expect((action as HistoryOpenTellUnavailable).reason, '原因');
        }
      }
    });

    test('Online：默认/直读都进详情页，询问档弹菜单且没有继续阅读', () {
      expect(
        decideHistoryOpenAction(history, online, HistoryOpenMode.detailFirst),
        isA<HistoryOpenShowDetail>(),
      );
      final detail = decideHistoryOpenAction(
          history, online, HistoryOpenMode.directRead) as HistoryOpenShowDetail;
      expect(detail.notice, isNull);

      final ask = decideHistoryOpenAction(history, online, HistoryOpenMode.ask)
          as HistoryOpenAsk;
      expect(ask.target, same(online));
      expect(ask.position, isNull);
      expect(ask.hint, HistoryLocalReadHint.none);
    });

    test('Local + 默认档：三种 hint 都只进详情页且不新增提示', () {
      for (final hint in HistoryLocalReadHint.values) {
        final action = decideHistoryOpenAction(
            history, local, HistoryOpenMode.detailFirst,
            hint: hint);
        expect(action, isA<HistoryOpenShowDetail>(), reason: 'hint=$hint');
        expect((action as HistoryOpenShowDetail).notice, isNull,
            reason: '默认档必须逐字节等价 044，不新增任何提示');
      }
    });

    test('Local + 直读档 + 无提示：ReadNow 使用同一 item 与原位', () {
      final action = decideHistoryOpenAction(
          history, local, HistoryOpenMode.directRead);
      expect(action, isA<HistoryOpenReadNow>());
      final read = action as HistoryOpenReadNow;
      expect(read.item, same(localItem));
      expect(read.ep, 2);
      expect(read.page, 5);
    });

    test('Local + 直读档 + 远程加密包：进详情页并提示解压密码', () {
      final action = decideHistoryOpenAction(
          history, local, HistoryOpenMode.directRead,
          hint: HistoryLocalReadHint.remoteArchiveLocked);
      expect(action, isA<HistoryOpenShowDetail>());
      expect((action as HistoryOpenShowDetail).notice, contains('解压密码'));
    });

    test('Local + 直读档 + 本地加密包：进详情页并提示去「本地漫画」解锁', () {
      final action = decideHistoryOpenAction(
          history, local, HistoryOpenMode.directRead,
          hint: HistoryLocalReadHint.localArchiveLocked);
      expect(action, isA<HistoryOpenShowDetail>());
      expect((action as HistoryOpenShowDetail).notice, contains('本地漫画'));
    });

    test('Local + 询问档 + 无提示：弹菜单并带可读位置', () {
      final ask = decideHistoryOpenAction(
          history, local, HistoryOpenMode.ask) as HistoryOpenAsk;
      expect(ask.target, same(local));
      expect(ask.position, (ep: 2, page: 5));
      expect(ask.hint, HistoryLocalReadHint.none);
    });

    test('Local + 询问档 + 加密包：弹菜单但没有继续阅读位置', () {
      for (final hint in [
        HistoryLocalReadHint.remoteArchiveLocked,
        HistoryLocalReadHint.localArchiveLocked,
      ]) {
        final ask = decideHistoryOpenAction(history, local, HistoryOpenMode.ask,
            hint: hint) as HistoryOpenAsk;
        expect(ask.position, isNull, reason: 'hint=$hint');
        expect(ask.hint, hint);
      }
    });
  });

  group('候选桥接对照表（钉住 044 现状）', () {
    test('JM：jm<id> 命中', () {
      final item = _jmItem();
      final history = _history(type: HistoryType.jmComic, target: '1472970');
      expect(item.id, 'jm1472970');
      expect(history.candidateDownloadIds(), contains(item.id));
    });

    test('NH：nhentai<id> 命中', () {
      final item = NhentaiDownloadedComic(
        comicID: '605366',
        title: 'NH 标题',
      );
      final history = _history(type: HistoryType.nhentai, target: '605366');
      expect(item.id, 'nhentai605366');
      expect(history.candidateDownloadIds(), contains(item.id));
    });

    test('Picacg：原始 ObjectId 命中', () {
      final item = DownloadedComic(
        comicId: '5f1a2b3c4d5e6f7a8b9c0d1e',
        title: '哔咔标题',
        author: '作者',
        chapters: const ['第1话', '第2话'],
        downloadedChapters: const [0],
      );
      final history = _history(
        type: HistoryType.picacg,
        target: '5f1a2b3c4d5e6f7a8b9c0d1e',
      );
      expect(history.candidateDownloadIds(), contains(item.id));
    });

    test('本地图集：local_album:: 原样命中', () {
      final item = _localItem(
        episodeFiles: const {
          1: ['/tmp/demo/1/1.jpg'],
        },
        downloadedKeys: const [1],
        names: const ['第1话'],
      );
      final history = _history(
        type: HistoryType.localAlbum,
        target: 'local_album::demo',
      );
      expect(history.candidateDownloadIds(), contains(item.id));
    });

    test('声明式：declarative_<sha> 命中', () {
      final history = _history(
        type: HistoryType.other,
        target: 'declarative:inst-1:comic-9',
      );
      final expected = declarativeLocalId('inst-1', 'comic-9');
      expect(history.candidateDownloadIds(), contains(expected));
    });

    test('EH：gid-token 不命中（候选只有 URL 与 gid），属 044 缺口', () {
      const link = 'https://e-hentai.org/g/2009163/61926e092e/';
      final item = DownloadedGallery(
        galleryTitle: 'EH 标题',
        link: link,
      );
      final history = _history(type: HistoryType.ehentai, target: link);
      final candidates = history.candidateDownloadIds();
      expect(item.id, '2009163-61926e092e');
      expect(candidates, contains(link));
      expect(candidates, contains('2009163'));
      expect(candidates, isNot(contains(item.id)),
          reason: '候选=$candidates；EH 真实下载 id 是 gid-token，044 只截 gid');
    });

    test('Pixiv：pixiv<id> 不命中，属 044 缺口', () {
      final item = CustomDownloadedItem(
        id: 'pixiv12345',
        name: 'Pixiv 标题',
        subTitle: '作者',
        tags: const <String>[],
        sourceKey: 'pixiv',
        sourceName: 'Pixiv',
        cover: '',
        comicId: '12345',
        downloadedEps: const [0],
      );
      final history = _history(type: HistoryType.pixiv, target: '12345');
      final candidates = history.candidateDownloadIds();
      expect(item.id, 'pixiv12345');
      expect(candidates, contains('12345'));
      expect(candidates, contains('copy_manga-12345'));
      expect(candidates, isNot(contains(item.id)),
          reason: '候选=$candidates；Pixiv 真实下载 id 带 pixiv 前缀，044 只拼旧源前缀');
    });

    test('Komiic：komiic<comicId> 不命中，属 044 缺口', () {
      // Komiic 新建下载落库时 `CustomDownloadedItem.id = chapterRecordId ??
      // task.id`，而 `task.id` 就是 `komiic<comicId>`（小写无连字符）
      // （online_download_manager.dart 的 `taskId` getter 与 `_chapterItem`
      // 分支；既有测试也用 `komiic12345` / `komiic41`）。真实 id 不是
      // `Komiic-<comicId>` 这种可推导前缀。
      final item = CustomDownloadedItem(
        id: 'komiic12345',
        name: 'Komiic 标题',
        subTitle: '作者',
        tags: const <String>[],
        sourceKey: 'Komiic',
        sourceName: 'Komiic',
        cover: '',
        comicId: '12345',
        downloadedEps: const [0],
      );
      final history = _history(
        type: HistoryType('Komiic'.hashCode),
        target: '12345',
      );
      final candidates = history.candidateDownloadIds();
      expect(candidates, contains('Komiic-12345'));
      expect(candidates, isNot(contains(item.id)),
          reason: '候选=$candidates；真实下载 id 为 komiic<comicId>，测试用该形态');
    });
  });
}
