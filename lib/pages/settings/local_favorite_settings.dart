// ignore_for_file: no_leading_underscores_for_local_identifiers, unused_element

part of 'settings_page.dart';

class LocalFavoritesSettings extends StatefulWidget {
  const LocalFavoritesSettings({this.width = 0, super.key});
  final double width;

  @override
  State<LocalFavoritesSettings> createState() => _LocalFavoritesSettingsState();
}

class _LocalFavoritesSettingsState extends State<LocalFavoritesSettings> {
  final LocalFavoritesManager _favManager = LocalFavoritesManager();
  List<String> _folderNames = [];

  @override
  void initState() {
    super.initState();
    _refreshFolders();
  }

  /// 读取全库夹名（跨全部组）。
  ///
  /// 「默认收藏夹」这一项指的是**扁平夹**，与分组无关；不能因为当前组不同而
  /// 只列出某个组的夹，否则用户看到的候选会随浏览位置变化。
  void _refreshFolders() {
    setState(() {
      _folderNames = List<String>.from(_favManager.folderNames);
    });
  }

  @override
  Widget build(BuildContext context) {
    return buildTwoColumnLayout(widget.width, [
      NewPageSetting(
        title: "收藏夹管理".tl,
        page: const FolderManageSetting(),
      ),
      SelectSetting(
        title: "默认收藏夹".tl,
        settingsIndex: 51,
        values: _buildFolderValues(),
        titles: _buildFolderTitles(),
      ),
      SelectSetting(
        title: "收藏页点击行为".tl,
        settingsIndex: 52,
        values: const ["0", "1"],
        titles: ["打开详情页".tl, "直接阅读".tl],
      ),
      // 源优先度：只影响「同一站点同时有内置源与 JS 源时先试哪个」，两个方向
      // 都会尝试；本地下载命中时根本不进这一步（见 OpenFavoriteComicHelper）。
      //
      // `initialValue` 走解析而不是直接读 138：138 在 2026-12-11 之前是空哨兵
      // （`''`），直接读会让老用户看到一个空白选择框；解析口径与候选链一致
      // （空串 / 脏值 = 默认档）。用户选一次就会把合法值写回 138。
      SelectSetting(
        title: "打开收藏时优先使用的源".tl,
        subTitle: "同一站点同时有内置源与 JS 源时先试哪一个；不可用时自动改用另一个。".tl,
        settingsIndex: sourceOpenPrioritySettingIndex,
        initialValue:
            sourceOpenPriorityFromSettings(appdata.settings).storageValue,
        values: const ["0", "1"],
        titles: ["优先内置源".tl, "优先 JS 源".tl],
      ),
      SelectSetting(
        title: "本地收藏添加位置".tl,
        settingsIndex: 53,
        values: const ["0", "1"],
        titles: ["尾部添加".tl, "首部添加".tl],
      ),
      SelectSetting(
        title: "阅读后移动本地收藏".tl,
        settingsIndex: 54,
        values: const ["0", "1", "2"],
        titles: [
          "不移动".tl,
          "尾部添加".tl,
          "首部添加".tl,
        ],
      ),
    ]);
  }

  List<String> _buildFolderValues() {
    var values = <String>[""];
    values.addAll(_folderNames);
    return values;
  }

  List<String> _buildFolderTitles() {
    var titles = <String>["默认".tl];
    titles.addAll(_folderNames);
    return titles;
  }
}

class FolderManageSetting extends StatefulWidget {
  const FolderManageSetting({super.key});

  @override
  State<FolderManageSetting> createState() => _FolderManageSettingState();
}

/// 收藏夹管理（设置页）。
///
/// 这里管的是**扁平夹本身**：新建、删除、看它属于哪个组。分组的增删改排与
/// 跨组移动/复制在收藏页的分组菜单里，两处入口不要重复做同一件事。
///
/// 所有写操作都 `await` 到持久完成才刷新与提示；失败保留列表原状并显示原因，
/// 不再"点了没反应"。
class _FolderManageSettingState extends State<FolderManageSetting> {
  final LocalFavoritesManager _favManager = LocalFavoritesManager();
  late TextEditingController _controller;
  List<String> _folderNames = [];

  /// 夹名 → 所属组显示名（数据层未就绪时为空，界面不显示组标记）。
  Map<String, String> _folderGroupNames = const {};
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
    _refreshFolders();
  }

  Future<void> _refreshFolders() async {
    final names = List<String>.from(_favManager.folderNames);
    var groupNames = const <String, String>{};
    try {
      await FavoriteGroupUiBridge.ensureReady();
      final snapshot = FavoriteGroupUiBridge.snapshot;
      if (snapshot != null) {
        groupNames = {
          for (final folder in snapshot.folders)
            folder.folderName:
                snapshot.groupById(folder.groupId)?.displayName ?? '默认',
        };
      }
    } catch (_) {
      // 组信息只是辅助标记：读不到就不显示，不影响夹管理本身。
    }
    if (!mounted) return;
    setState(() {
      _folderNames = names;
      _folderGroupNames = groupNames;
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopUpWidgetScaffold(
      title: "收藏夹管理".tl,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _controller,
                    enabled: !_busy,
                    decoration: InputDecoration(
                      hintText: "新建收藏夹".tl,
                      errorText: _error,
                    ),
                    onSubmitted: (value) {
                      unawaited(_addFolder(value));
                    },
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                  onPressed: _busy
                      ? null
                      : () => unawaited(_addFolder(_controller.text)),
                  child: Text("添加".tl),
                ),
              ],
            ),
          ),
          if (_folderNames.isEmpty)
            const Expanded(child: Center(child: Text('还没有收藏夹')))
          else
            Expanded(
              child: ListView.builder(
                itemCount: _folderNames.length,
                itemBuilder: (context, index) {
                  final name = _folderNames[index];
                  final groupName = _folderGroupNames[name];
                  return ListTile(
                    title: Text(name),
                    subtitle: groupName == null ? null : Text('分组：$groupName'),
                    trailing: IconButton(
                      tooltip: '删除收藏夹',
                      icon: const Icon(Icons.delete),
                      onPressed: _busy
                          ? null
                          : () => unawaited(_confirmRemoveFolder(name)),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _addFolder(String raw) async {
    final name = raw.trim();
    if (name.isEmpty || _busy) return;
    if (_folderNames.contains(name)) {
      setState(() => _error = '已经有同名的收藏夹');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // manager 的 createFolder 已由数据层转发到组服务：binding 由服务建立，
      // 这里不再重复包一层。不传 groupId 即进默认组（设置页没有"当前组"）。
      await _favManager.createFolder(name);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '新建失败：$e';
      });
      return;
    }
    if (!mounted) return;
    _controller.clear();
    setState(() => _busy = false);
    await _refreshFolders();
  }

  Future<void> _confirmRemoveFolder(String name) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('删除收藏夹「$name」'),
        content: const Text('收藏夹里的漫画不会被删除，只是不再出现在收藏里。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text('取消'.tl),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text('删除'.tl),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // manager 的 deleteFolder 同样已转发到组服务：语义删除会一并清 binding，
      // 不留指向已删除夹的孤儿归属。
      await _favManager.deleteFolder(name);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '删除失败：$e';
      });
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    await _refreshFolders();
  }
}
