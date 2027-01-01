/// 分享清单广场 · 独立设计稿入口。
///
/// 交给 lead 投放（dart_live）：
/// * projectDir = `D:\Flutter_Projucts\PicaComic\PicaKeep`
/// * target     = `test/preview/share_plaza/preview.dart`
/// * kind/size  = `app` / `390x844`
///
/// 自包含：独立 `MaterialApp`（`ColorScheme.fromSeed(seedColor: Colors.purple)`
/// + `useMaterial3: true`，与 `lib/main.dart` 的主题策略一致），不初始化
/// appdata、不跑 MainPage、不接网络、不读写真实数据。
///
/// 初始状态：广场 · 全年龄档 · 有内容 · 浅色；R18 开关默认开启，可长按
/// 顶栏标题「广场」在隐藏的预览控制里关闭（关闭后不请求、不显示 R18 档）。
///
/// 接入点（后续并行代理）：
/// * 编辑 / 新建清单 → `editor_entry.dart`（当前为占位页）；
/// * 我的清单 / 底栏其它 tab / 收藏页 → SnackBar 占位，见 `routes.dart` 与
///   `pages/plaza_page.dart` 的回调。
library;

import 'package:flutter/material.dart';

import 'pages/plaza_page.dart';
import 'preview_controller.dart';
import 'tokens.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SharePlazaPreviewApp());
}

/// 抽成公开 widget 方便预览宿主 / 冒烟测试复用同一入口。
class SharePlazaPreviewApp extends StatefulWidget {
  const SharePlazaPreviewApp({super.key});

  @override
  State<SharePlazaPreviewApp> createState() => _SharePlazaPreviewAppState();
}

class _SharePlazaPreviewAppState extends State<SharePlazaPreviewApp> {
  final PreviewController _controller = PreviewController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (BuildContext context, Widget? _) {
        return MaterialApp(
          title: '分享清单广场',
          debugShowCheckedModeBanner: false,
          theme: buildSharePlazaTheme(Brightness.light),
          darkTheme: buildSharePlazaTheme(Brightness.dark),
          themeMode: _controller.themeMode,
          // 放在 Navigator 之外：push 的详情页、modal 浮层都能读到预览控制。
          builder: (BuildContext context, Widget? child) => PreviewScope(
            controller: _controller,
            child: child ?? const SizedBox.shrink(),
          ),
          home: const PlazaPage(),
        );
      },
    );
  }
}
