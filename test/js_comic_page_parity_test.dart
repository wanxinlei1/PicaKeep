// JS 源通用详情页补齐「与内置源对齐」后的防回归测试。
//
// ## 覆盖什么
//
// 1. **单本漫画（无章节）的取图口径**：`chapters` 为空**不是**「不可读」，
//    而是单本（venera 的 `ComicDetails.chapters` 本就 nullable）。取法被抽成
//    纯函数 [jsChapterIdAt]：空章节返回**空串**（= 整本，`loadEp(comicId, '')`
//    由源自己退化），有章节但 `ep` 越界才返回 null（真越界降级成空图列表，
//    不抛 `RangeError (index): no indices are valid: 0`）。
//    入口判定 [jsCanEnterReader] 对单本与多章都必须放行。
// 2. **收藏能力降级**：源声明 → 面板参数的四条规则（没声明 / 有声明无
//    addOrDelFavorite / 单夹 / 多夹 / 预取失败）。这是「点了弹面板就报错」类
//    缺陷的防线。
// 3. **收藏夹快照解析**：venera 的 `favorited` 有三种真实形态，解析错会把
//    「未收藏」显示成「已收藏」。
// 4. **作者 / 上传者行**：`subTitle` 当作者、`uploader` 当上传者 chip，
//    且 `uploader` 单独存在时仍按历史口径当作者显示（本地收藏 `author` 字段
//    同一条约定）。
//
// ## 为什么不起引擎
//
// `flutter_qjs` 原生库在 `flutter test` 里加载不了（`Failed to load dynamic
// library`）。所以被测对象全部是**不碰运行时**的纯函数与纯展示组件——
// `JsComicDetail` / `JsFavoritesDeclaration` / `JsFavoriteFolderSnapshot` 都是
// 纯数据类，`JsUploaderRow` 的输入全是普通值。
//
// 最后一组例外地构造了一个**真实 `JsComicPage` 实例**：`buildInfoDetails` /
// `onShare` 这两个钩子本身不碰引擎（只看 `JsComicDetail` 与 `runtime.record`），
// 所以用一个不 eval 的空 `JsEngineHost` 就能驱动它们。这条用例是「作者到底由
// 谁渲染」的正面证据：`extractSubTitle` 在基类里没有任何调用点，作者实际是
// 经 `buildInfoDetails` 的 `JsUploaderRow` 画出来的。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/js_comic_detail_sections.dart';
import 'package:picakeep/pages/online_comic/js_comic_page.dart';

Widget _host(Widget child) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Padding(padding: const EdgeInsets.all(16), child: child),
        ),
      ),
    );

/// 不 eval 的宿主：只构造 `JsReadingData` / 页面钩子，不调 JS。
JsSourceRuntime _runtime() => JsSourceRuntime(
      record: JsSourceRecord(
        key: 'parity_source',
        name: '绅士漫畫',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      ),
      host: JsEngineHost(sourceKey: 'parity_source'),
      store: JsSourceStore(Directory.systemTemp),
    );

/// 构造一部只有章节表不同的作品（其余字段用最小合法值）。
JsComicDetail _detail({
  Map<String, String> chapters = const {},
  String subTitle = '',
  String? uploader,
  String? updateTime,
  String? uploadTime,
}) =>
    JsComicDetail(
      id: 'comic-1',
      title: '测试作品',
      subTitle: subTitle,
      chapters: chapters,
      uploader: uploader,
      updateTime: updateTime,
      uploadTime: uploadTime,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ==========================================================
  // 1. 单本漫画（空章节）的章节 id 取法
  // ==========================================================
  group('jsChapterIdAt（单本 = 整本，越界才 null）', () {
    test('空章节 + ep 1 → 空串（单本整本，而不是 null / RangeError）', () {
      // 用户那本 27P 的绅士作品就是这条输入：wnacg 单本不建 chapters，
      // 阅读器传 ep=1。空串会一路传到 `comic.loadEp(comicId, '')`，
      // 由源自己退化成整本（wnacg：`epId || comicId`）。
      expect(jsChapterIdAt(const {}, 1), '');
    });

    test('空章节 + 任意 ep（含 0 与负数）→ 空串：单本不参与 ep 语义', () {
      // 阅读器可能传 0（`ComicReadingPageLogic` 会把 <=0 归一成 1）、也可能
      // 来自历史的 1..N；只要没有章节表，它们都是「整本」这一份内容。
      for (final ep in <int>[-5, -1, 0, 1, 2, 9]) {
        expect(jsChapterIdAt(const {}, ep), '', reason: 'ep=$ep');
      }
    });

    test('非空章节 + 正常 1..N → 对应 id（顺序与 chapters 插入序一致）', () {
      const chapters = {'1001': '第 1 话', '1002': '第 2 话', '1003': '第 3 话'};
      expect(jsChapterIdAt(chapters, 1), '1001');
      expect(jsChapterIdAt(chapters, 2), '1002');
      expect(jsChapterIdAt(chapters, 3), '1003');
    });

    test('非空章节 + 越界（0 / N+1）→ null（真越界必须防住）', () {
      const chapters = {'a': 'A', 'b': 'B'};
      expect(jsChapterIdAt(chapters, 0), isNull, reason: 'ep=0 会算出 index=-1');
      expect(jsChapterIdAt(chapters, 3), isNull, reason: 'ep=N+1 越界');
    });

    test('ep 为负数 → null（elementAt(-1) 的旧写法会抛）', () {
      expect(jsChapterIdAt(const {'a': 'A'}, -3), isNull);
    });

    test('单本与多章的返回类型不同：空串 vs null（调用方据此区分）', () {
      // 空串 = 「用整本」，null = 「真越界，降级成空图列表」。
      expect(jsChapterIdAt(const {}, 1), isNot(isNull));
      expect(jsChapterIdAt(const {'a': 'A'}, 5), isNull);
    });
  });

  // ==========================================================
  // 2. 阅读入口判定（路线 1：不预判源能力，恒放行）
  // ==========================================================
  group('jsCanEnterReader', () {
    test('单本漫画（章节为空）→ true（不能被「没有可阅读的章节」挡在门外）', () {
      expect(jsCanEnterReader(_detail()), isTrue);
    });

    test('有章节 → true', () {
      expect(
        jsCanEnterReader(_detail(chapters: const {'1': '第 1 话'})),
        isTrue,
      );
    });
  });

  // ==========================================================
  // 2b. 单本漫画的阅读数据语义（hasEp / eps）
  // ==========================================================
  group('JsReadingData 单本漫画语义', () {
    JsReadingData singleVolume() => JsReadingData(
          _runtime(),
          const JsComicDetail(id: 'work-27', title: '绅士单本'),
        );

    test('无章节 → hasEp=false（没有章节概念，不代表不可读）', () {
      final data = singleVolume();
      expect(data.hasEp, isFalse);
      expect(data.eps, isEmpty,
          reason: '不要伪造 EP 1：那会让「有 1 章」与「整本」在 UI 上分不开');
    });

    test('有章节 → hasEp=true 且 eps 保留源章节 id、value 剥隐藏链接', () {
      final data = JsReadingData(
        _runtime(),
        const JsComicDetail(
          id: 'work-3',
          title: '连载作品',
          chapters: {
            'c1': '[第1话](https://example.invalid/1?onClick)',
            'c2': '第2话',
          },
        ),
      );
      expect(data.hasEp, isTrue);
      expect(data.eps.keys, ['c1', 'c2'], reason: 'key 必须是源给的章节 id');
      expect(data.eps['c1'], '第1话', reason: '展示名剥掉隐藏链接');
      expect(data.eps['c2'], '第2话');
    });

    test('单本：所有 ep 都指向同一份内容（空章节目录）', () {
      final data = singleVolume();
      for (final ep in <int>[0, 1, 2]) {
        expect(jsChapterIdAt(data.comic.chapters, ep), '',
            reason: 'ep=$ep 都是整本');
      }
    });
  });

  // ==========================================================
  // 3. 收藏夹快照解析（favorited 的三种真实形态）
  // ==========================================================
  group('jsFavoriteFolderSnapshotFromRaw', () {
    test('标准形态：folders 表 + favorited 数组', () {
      final snapshot = jsFavoriteFolderSnapshotFromRaw(<String, Object?>{
        'folders': <String, Object?>{'-1': '全部', '3': '想看'},
        'favorited': <Object?>['3'],
      });
      expect(snapshot.folders, {'-1': '全部', '3': '想看'});
      expect(snapshot.favoritedIds, ['3']);
      expect(snapshot.isFavorite, isTrue);
    });

    test('未收藏：favorited 空数组 → isFavorite false', () {
      final snapshot = jsFavoriteFolderSnapshotFromRaw(<String, Object?>{
        'folders': <String, Object?>{'3': '想看'},
        'favorited': <Object?>[],
      });
      expect(snapshot.isFavorite, isFalse);
    });

    test('favorited 是单个标量（单夹源写法）→ 单元素列表', () {
      final snapshot = jsFavoriteFolderSnapshotFromRaw(<String, Object?>{
        'folders': <String, Object?>{'9': '默认'},
        'favorited': '9',
      });
      expect(snapshot.favoritedIds, ['9']);
      expect(snapshot.isFavorite, isTrue);
    });

    test('favorited 是 Map → 取 keys', () {
      final snapshot = jsFavoriteFolderSnapshotFromRaw(<String, Object?>{
        'folders': <String, Object?>{'9': '默认'},
        'favorited': <String, Object?>{'9': '默认'},
      });
      expect(snapshot.favoritedIds, ['9']);
    });

    test('完全没有 favorited 键 → 未收藏（不猜一个夹 id）', () {
      final snapshot = jsFavoriteFolderSnapshotFromRaw(<String, Object?>{
        'folders': <String, Object?>{'3': '想看'},
      });
      expect(snapshot.favoritedIds, isEmpty);
      expect(snapshot.isFavorite, isFalse);
    });

    test('脏数据（非 Map / folders 不是 Map）→ 空快照，不抛', () {
      expect(jsFavoriteFolderSnapshotFromRaw(null).folders, isEmpty);
      expect(jsFavoriteFolderSnapshotFromRaw('nope').folders, isEmpty);
      expect(
        jsFavoriteFolderSnapshotFromRaw(<String, Object?>{'folders': 42}).folders,
        isEmpty,
      );
    });

    test('夹名缺失时用 id 兜底（不显示空行）', () {
      final snapshot = jsFavoriteFolderSnapshotFromRaw(<String, Object?>{
        'folders': <String, Object?>{'7': ''},
      });
      expect(snapshot.folders['7'], '7');
    });

    test('favorited 里空串被丢弃（不产生一个假夹）', () {
      final snapshot = jsFavoriteFolderSnapshotFromRaw(<String, Object?>{
        'folders': <String, Object?>{'1': 'A'},
        'favorited': <Object?>['', '  ', '1'],
      });
      expect(snapshot.favoritedIds, ['1']);
    });
  });

  // ==========================================================
  // 4. 收藏面板能力降级（四条规则）
  // ==========================================================
  group('jsFavoritePanelPlan 能力降级', () {
    const multiDeclaration = JsFavoritesDeclaration(
      multiFolder: true,
      hasLoadFolders: true,
      hasAddOrDelFavorite: true,
    );
    const singleDeclaration = JsFavoritesDeclaration(
      hasAddOrDelFavorite: true,
    );

    test('源完全没声明 favorites（declaration == null）→ 只显示本地', () {
      final plan = jsFavoritePanelPlan(declaration: null);
      expect(plan.canFavorite, isFalse);
      expect(plan.multiFolder, isFalse);
      expect(plan.folders, isNull, reason: '不能给空表：会显示「暂无平台收藏夹」');
      expect(plan.isFavorite, isFalse);
    });

    test('声明了但**没有** addOrDelFavorite → 仍不显示平台页签', () {
      // 只有 loadComics/loadNext 的源能列网络收藏，但不能从详情页加收藏；
      // 给它平台页签只会得到一个点了就失败的按钮。
      const listOnly = JsFavoritesDeclaration(hasLoadComics: true);
      final plan = jsFavoritePanelPlan(declaration: listOnly);
      expect(plan.canFavorite, isFalse);
      expect(plan.folders, isNull);
    });

    test('单夹源 + 预取成功 → 只给一个「默认收藏夹」（空 id）', () {
      final plan = jsFavoritePanelPlan(
        declaration: singleDeclaration,
        snapshot: const JsFavoriteFolderSnapshot(
          folders: {'unused': '不该出现'},
          favoritedIds: [],
        ),
      );
      expect(plan.canFavorite, isTrue);
      expect(plan.multiFolder, isFalse);
      expect(plan.folders, hasLength(1));
      expect(plan.folders!.single.id, '');
      expect(plan.folders!.single.name, '默认收藏夹');
    });

    test('多夹源 + 预取成功 → 用源给的夹表（保持源序）', () {
      final plan = jsFavoritePanelPlan(
        declaration: multiDeclaration,
        snapshot: const JsFavoriteFolderSnapshot(
          folders: {'-1': '全部', '3': '想看', '4': '已读'},
          favoritedIds: ['3'],
        ),
      );
      expect(plan.multiFolder, isTrue);
      expect([for (final f in plan.folders!) f.id], ['-1', '3', '4']);
      expect([for (final f in plan.folders!) f.name], ['全部', '想看', '已读']);
      expect(plan.isFavorite, isTrue);
    });

    test('预取失败（snapshot == null）→ canFavorite 保持 true 但夹表交给 loader', () {
      // 这条是「未登录」的降级口径：能力仍在（源声明了），只是这次读不到夹，
      // 面板要用 foldersLoader 重试并把源侧原因显示出来。
      final plan = jsFavoritePanelPlan(declaration: multiDeclaration);
      expect(plan.canFavorite, isTrue);
      expect(plan.folders, isNull);
      expect(plan.isFavorite, isFalse);
    });

    test('无能力时即使有快照也不预置夹表（避免「暂无平台收藏夹」误导）', () {
      final plan = jsFavoritePanelPlan(
        declaration: null,
        snapshot: const JsFavoriteFolderSnapshot(
          folders: {'3': '想看'},
          favoritedIds: ['3'],
        ),
      );
      expect(plan.canFavorite, isFalse);
      expect(plan.folders, isNull);
      expect(plan.isFavorite, isFalse, reason: '没能力时不该声称已收藏');
    });
  });

  group('jsFavoritePanelFolders', () {
    test('snapshot 为 null → null（调用方据此改用 loader）', () {
      expect(
        jsFavoritePanelFolders(
          declaration: const JsFavoritesDeclaration(hasAddOrDelFavorite: true),
        ),
        isNull,
      );
    });

    test('多夹源空夹表 → 空列表（面板显示「暂无平台收藏夹」）', () {
      final folders = jsFavoritePanelFolders(
        declaration: const JsFavoritesDeclaration(
            multiFolder: true, hasAddOrDelFavorite: true),
        snapshot: const JsFavoriteFolderSnapshot(
            folders: {}, favoritedIds: []),
      );
      expect(folders, isEmpty);
    });
  });

  // ==========================================================
  // 5. 作者 / 上传者行
  // ==========================================================
  group('JsUploaderRow 作者与上传者', () {
    testWidgets('作者（subTitle）显示在第一行，带 person 图标', (tester) async {
      await tester.pumpWidget(_host(const JsUploaderRow(author: '飞鸟')));
      expect(find.text('飞鸟'), findsOneWidget);
      expect(find.byIcon(Icons.person_outline), findsOneWidget);
    });

    testWidgets('作者与上传者都有 → 作者在首行、上传者成末行 chip', (tester) async {
      await tester.pumpWidget(
          _host(const JsUploaderRow(author: '飞鸟', uploader: '搬运工')));
      expect(find.text('飞鸟'), findsOneWidget);
      // 上传者带「上传者」前缀进 chip，避免与作者名混淆。
      expect(find.text('上传者 搬运工'), findsOneWidget);
      expect(find.byKey(const ValueKey('js-uploader-chip')), findsOneWidget);
    });

    testWidgets('只有上传者（源没给 subTitle）→ 走 chip，不占第一行', (tester) async {
      // 2026-12-12 用户定（对齐 venera `comic_page.dart:340`）：标题下方只渲染
      // `subTitle`（作者）；uploader 只在信息区 chip。旧实现让 uploader 顶替第一
      // 行，真机上表现为「上传者跑到了标题下面，信息区反而没有上传者」。
      await tester.pumpWidget(_host(const JsUploaderRow(uploader: '画师 A')));
      expect(find.text('上传者 画师 A'), findsOneWidget);
      expect(find.text('画师 A'), findsNothing, reason: '不再占第一行');
      expect(find.byIcon(Icons.person_outline), findsNothing);
      expect(find.byKey(const ValueKey('js-uploader-chip')), findsOneWidget);
    });

    testWidgets('作者与上传者同名 → 两处都显示（venera 就是如此）', (tester) async {
      // 用户提供的 venera 截图里 `✍ 飞鸟` 与 `上传者 飞鸟` 并存。
      // 「有作者时」不做同名去重：同名是源数据巧合，不是渲染重复。
      await tester.pumpWidget(
          _host(const JsUploaderRow(author: '飞鸟', uploader: '飞鸟')));
      expect(find.text('飞鸟'), findsOneWidget, reason: '作者行');
      expect(find.text('上传者 飞鸟'), findsOneWidget, reason: '上传者 chip');
      expect(find.byKey(const ValueKey('js-uploader-chip')), findsOneWidget);
    });

    testWidgets('全空 → 整块不渲染（不留空壳、不显示「未知」）', (tester) async {
      await tester.pumpWidget(_host(const JsUploaderRow(
        author: '  ',
        uploader: '',
        updateTime: null,
        uploadTime: null,
      )));
      expect(find.byType(Text), findsNothing);
      expect(find.textContaining('未知'), findsNothing);
    });

    testWidgets('作者 + 更新时间 + 上传时间 + 上传者 → 四类信息都在', (tester) async {
      await tester.pumpWidget(_host(const JsUploaderRow(
        author: '作者名',
        uploader: '上传者名',
        updateTime: '2024-02-03',
        uploadTime: '2024-01-02',
      )));
      expect(find.text('作者名'), findsOneWidget);
      expect(find.text('2024-02-03'), findsOneWidget);
      expect(find.text('2024-01-02'), findsOneWidget);
      expect(find.text('上传者 上传者名'), findsOneWidget);
      // 四个图标各一份：person / update / schedule / cloud_upload。
      expect(find.byIcon(Icons.person_outline), findsOneWidget);
      expect(find.byIcon(Icons.update), findsOneWidget);
      expect(find.byIcon(Icons.schedule), findsOneWidget);
      expect(find.byIcon(Icons.cloud_upload_outlined), findsOneWidget);
    });

    testWidgets('作者名很长时省略而不溢出', (tester) async {
      final long = '非常长的作者名' * 20;
      await tester.pumpWidget(_host(JsUploaderRow(author: long)));
      // 渲染成功即无溢出异常（RenderFlex overflow 会让 pumpWidget 抛错）。
      expect(find.byType(JsUploaderRow), findsOneWidget);
    });
  });

  // ==========================================================
  // 6. 正常作品回归 + 单本作品的章节区渲染口径
  // ==========================================================
  group('正常作品回归', () {
    test('章节表非空时每一话都能取到 id（顺序即阅读器 ep 基准）', () {
      final detail = _detail(chapters: const {
        '101': '第 1 话',
        '102': '第 2 话',
        '103': '第 3 话',
      });
      expect(jsCanEnterReader(detail), isTrue);
      for (var ep = 1; ep <= detail.chapters.length; ep++) {
        expect(jsChapterIdAt(detail.chapters, ep),
            detail.chapters.keys.elementAt(ep - 1));
      }
      expect(jsChapterIdAt(detail.chapters, detail.chapters.length + 1), isNull);
    });

    test('分组章节被展平后顺序仍是阅读器的 ep 基准', () {
      // `jsDetailFromMap` 把分组形态展平成 chapters；这里模拟展平后的结果。
      final detail = _detail(chapters: const {
        's1': '单话 1',
        's2': '单话 2',
        'v1': '单行本 1',
      });
      expect(jsChapterIdAt(detail.chapters, 1), 's1');
      expect(jsChapterIdAt(detail.chapters, 2), 's2');
      expect(jsChapterIdAt(detail.chapters, 3), 'v1');
    });

    test('extractEpisodes：单本返回 null（章节区整块不出现），多章返回名字', () {
      // 基类只在 `episodes != null && episodes.isNotEmpty` 时渲染章节区
      // （`base_online_comic_page.dart` 的 `_buildContent`）——单本返回 null
      // 才能让「空章节区」不出现在详情页上。
      final page = JsComicPage(_runtime(), 'c1');
      expect(page.extractEpisodes(_detail()), isNull);
      expect(
        page.extractEpisodes(_detail(chapters: const {'a': '第 1 话'})),
        ['第 1 话'],
      );
    });

    test('supportsChapterDownloads：单本不给「选择章节」面板（唯一那一章直接下）',
        () {
      final page = JsComicPage(_runtime(), 'c1');
      expect(page.supportsChapterDownloads(_detail()), isFalse,
          reason: '单本只有一章，弹只有一个选项的面板是多余的一步');
      expect(
        page.supportsChapterDownloads(_detail(chapters: const {'a': 'A'})),
        isFalse,
        reason: '单章作品同样直接下',
      );
      expect(
        page.supportsChapterDownloads(
            _detail(chapters: const {'a': 'A', 'b': 'B'})),
        isTrue,
        reason: '多章才给选择面板，这是既有交互',
      );
    });
  });

  // ==========================================================
  // 7. 真实 JsComicPage 实例：作者渲染路径与分享入口
  // ==========================================================
  //
  // 这一组回答两个只有页面实例才能回答的问题：
  // 1. 作者（`subTitle`）到底由谁渲染 —— `extractSubTitle` 还是 `buildInfoDetails`；
  // 2. 「分享」按钮会不会出现（基类 `if (onShare != null)`）。
  group('真实 JsComicPage 实例', () {
    /// 不 eval 的宿主：这几个钩子本身不调 JS，给个空壳即可（见文件顶部说明）。
    JsSourceRuntime runtime() => _runtime();

    testWidgets('buildInfoDetails 只渲染作者（上传者已移到信息区）',
        (tester) async {
      final page = JsComicPage(runtime(), 'c1');
      final data = _detail(
        chapters: const {'1': '第 1 话'},
        subTitle: '飞鸟',
        uploader: '飞鸟',
      );

      Widget? section;
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (context) {
          section = page.buildInfoDetails(context, data);
          return section ?? const SizedBox.shrink();
        }),
      ));

      expect(section, isNotNull, reason: '有作者时应返回插槽内容');
      expect(find.text('飞鸟'), findsOneWidget, reason: '作者行');
      // 2026-12-12：上传者 chip 移到「信息」区（`JsTagsSection.uploader`），
      // 本插槽的落点是标题正下方，不放上传者。用户原话「应该显示在信息区才对」。
      expect(find.text('上传者 飞鸟'), findsNothing,
          reason: '上传者不再出现在标题下方');
      expect(find.byKey(const ValueKey('js-uploader-chip')), findsNothing);
      // 关键断言：`extractSubTitle` 与这里同源，但基类**不渲染**前者，
      // 所以页面上只会有这一份作者（不是两份）。
      expect(page.extractSubTitle(data), '飞鸟');
      expect(find.byIcon(Icons.person_outline), findsOneWidget);
    });

    testWidgets('只有作者、没有 uploader → 不画上传者 chip', (tester) async {
      final page = JsComicPage(runtime(), 'c1');
      final data = _detail(subTitle: '飞鸟', chapters: const {'1': '第 1 话'});

      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (context) {
          return page.buildInfoDetails(context, data) ??
              const SizedBox.shrink();
        }),
      ));

      expect(find.text('飞鸟'), findsOneWidget);
      expect(find.byKey(const ValueKey('js-uploader-chip')), findsNothing);
    });

    testWidgets('字段全空 → buildInfoDetails 返回 null（基类不占空白）',
        (tester) async {
      final page = JsComicPage(runtime(), 'c1');
      final data = _detail(chapters: const {'1': '第 1 话'});

      Widget? section;
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (context) {
          section = page.buildInfoDetails(context, data);
          return section ?? const SizedBox.shrink();
        }),
      ));

      expect(section, isNull);
    });

    test('onShare 非 null → 基类会渲染「分享」图标按钮', () {
      final page = JsComicPage(runtime(), 'c1');
      expect(page.onShare, isNotNull);
    });

    test('源没声明 favorites 时不会预置平台收藏能力（面板只显示本地）', () {
      // `jsFavoritePanelPlan(null)` 是 `onFavorite` 走的同一条判定（见页面实现）：
      // 索引里没有该源 / 没有 favorites 声明 → declaration 为 null。
      final plan = jsFavoritePanelPlan(declaration: null);
      expect(plan.canFavorite, isFalse);
      expect(plan.folders, isNull);
    });
  });
}
