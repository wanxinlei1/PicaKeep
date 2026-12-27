part of 'settings_page.dart';

Widget _buildDownloadSettings(double width) {
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      // 077 P2/P3：下载设置分区顶部（并发下载数之上）。
      const MigrationTaskPanel(),
      buildTwoColumnLayout(width, [
        const SelectSetting(
          leading: Icon(Icons.download_outlined),
          title: '并发下载数',
          settingsIndex: 79,
          values: ['1', '2', '4', '6', '8', '16'],
          titles: ['1', '2', '4', '6（默认）', '8', '16'],
          controlWidth: 120,
          tailing: Icon(Icons.arrow_drop_down),
        ),
        const Divider(),
        // 「修正已下载文件夹名」已移到「数据管理」区（`app_settings.dart`）。
        //
        // 理由：它是一次性的**历史数据维护**动作（把早期哔咔源留下的"纯 id 目录"
        // 改成标题），与「刷新本地漫画」「重新扫描磁盘」同类，不属于"下载参数"。
        // 放在「并发下载数」正下方会让用户误以为它是常规下载设置。
        //
        // 这里原有一条 `const Divider()`：32 号给 `SettingsTitle` 统一加了主分割线
        // （见 `settings_common_widgets.dart` 的 `SettingsSectionDivider`），
        // 留着就会紧挨着出现两条线。删掉这一条，分区线由那套机制统一出。
        // 40 号计划 §5.4 #8：R18 内置源关闭时整段 JM 网络设置不渲染；
        // 开启后这些配置原样回来（不删任何数据、不改变 isEnabled 语义）。
        if (ComicSourceSettings.fromSettings(appdata.settings)
            .isSourceListed('jm')) ...[
          SettingsTitle('禁漫 (jm) 网络'.tl),
          const _JmApiDomainsTile(),
          const _JmDownloadImageEncodingTile(),
          // 调度策略（模式 / 最大并行 / 内存预算）。本组是 StatefulWidget：
          // 三项改完要立刻反映到显示上，而这里是常量子树、没有重建入口。
          const _JmScheduleSection(),
          // 056 的内存上限 tile 保持独立（**不要**搬进 `_JmScheduleSection`）：
          // 它自己从 live 读当前档位、保存后 setState 刷新；实测把它挂到调度
          // 分组下会让设置页的保存流程在重建时一直悬停。
          const _JmRecombineMemoryTile(),
        ],
        SettingsTitle('Pixiv'.tl),
        const _PixivDirNameTemplateTile(),
        const Divider(),
        const PixivDownloadDirTile(),
        const Divider(),
        const ListTile(
          leading: Icon(Icons.folder_zip_outlined),
          title: Text('作品保存方式'),
          subtitle: Text('单图直接保存为图片，多图保存为 ZIP；已有作品格式保持不变'),
        ),
        const SelectSetting(
          leading: Icon(Icons.drive_file_move_outline),
          title: '已下载作品另选文件夹时',
          settingsIndex: pixivTransferPolicyIndex,
          values: ['copy', 'move', 'ask'],
          titles: ['复制', '移动', '每次提示（默认）'],
          controlWidth: 150,
          tailing: Icon(Icons.arrow_drop_down),
        ),
        const SelectSetting(
          leading: Icon(Icons.folder_delete_outlined),
          title: '删除下载文件夹时',
          settingsIndex: pixivFolderDeletePolicyIndex,
          values: ['delete', 'keep', 'ask'],
          titles: ['连同作品删除', '先移回主目录', '每次提示（默认）'],
          controlWidth: 170,
          tailing: Icon(Icons.arrow_drop_down),
        ),
        // 26 号计划：导出清单偏好（默认勾选字段 + 清单样式）。
        //
        // 与「下载」的其他项不同，这两项**不写 appdata.settings**（不占 227 槽），
        // 而是走 SharedPreferences 的 `download_export_preferences` 单键——它们是
        // 导出动作的操作偏好，不是需要跨设备迁移的下载参数（用户已拍板）。
        SettingsTitle('导出清单'.tl),
        const _ExportManifestFieldsTile(),
        const Divider(),
        const _ExportManifestStyleTile(),
      ]),
    ],
  );
}

class _JmDownloadImageEncodingTile extends StatefulWidget {
  const _JmDownloadImageEncodingTile();
  @override
  State<_JmDownloadImageEncodingTile> createState() =>
      _JmDownloadImageEncodingTileState();
}

class _JmDownloadImageEncodingTileState
    extends State<_JmDownloadImageEncodingTile> {
  bool _saving = false;
  String _label(JmDownloadImageEncoding value) =>
      value == JmDownloadImageEncoding.losslessPng
          ? '无损 PNG'
          : '原项目方式：JPEG（质量 100）';
  String _defaultSuffix(JmDownloadImageEncoding value) =>
      value == defaultJmDownloadImageEncoding ? '（默认）' : '';
  Future<void> _choose() async {
    final current = readJmDownloadImageEncoding(appdata.settings);
    final selected = await showDialog<JmDownloadImageEncoding>(
        context: context,
        builder: (ctx) => AlertDialog(
                title: const Text('JM 下载图片保存方式'),
                content: SizedBox(
                    width: 380,
                    child: SingleChildScrollView(
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                      for (final option in JmDownloadImageEncoding.values)
                        ListTile(
                            title: Text(
                                '${_label(option)}${_defaultSuffix(option)}'),
                            subtitle: Text(
                                option == JmDownloadImageEncoding.losslessPng
                                    ? '重排后无损保存，保留透明度；通常占用更多空间。'
                                    : '重排后有损保存，不缩小尺寸；通常更省空间，透明度会丢失。'),
                            trailing: current == option
                                ? const Icon(Icons.check)
                                : null,
                            onTap: () => Navigator.pop(ctx, option)),
                      const Text(
                          '只影响新建下载任务。已保存文件不转换，进行中的任务保留原选择；无需重排的图和封面保留原文件格式。'),
                    ]))),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消'))
                ]));
    if (!mounted || selected == null || selected == current) return;
    setState(() => _saving = true);
    try {
      await ComicSourcePreferences.save(
          {jmDownloadImageEncodingSettingIndex: selected.value});
    } catch (_) {
      if (mounted) _showSettingMessage(context, '保存失败，仍使用原方式');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = readJmDownloadImageEncoding(appdata.settings);
    return ListTile(
        key: const ValueKey('jm-download-image-encoding'),
        leading: const Icon(Icons.image_outlined),
        title: const Text('JM 下载图片保存方式'),
        subtitle: Text('${_label(current)}${_defaultSuffix(current)}\n'
            '新任务生效，已有文件不转换；两种方式使用相同的安全内存上限。'),
        trailing: _saving
            ? const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.chevron_right),
        onTap: _saving ? null : _choose);
  }
}

/// JM 图片重组内存上限（`settings[jmRecombineMemorySettingIndex]`，056）。
///
/// 为什么不用 `SelectSetting`：它"先写值再回调"，本项需要在调高时先确认；
/// 所以走自定义 tile：弹窗选择 → 调高再确认 → 确认后才保存 → 失败回滚。
///
/// 内容读 live（保存成功由协调器发布，随后本 tile setState 即是最新值）。
class _JmRecombineMemoryTile extends StatefulWidget {
  const _JmRecombineMemoryTile();

  @override
  State<_JmRecombineMemoryTile> createState() => _JmRecombineMemoryTileState();
}

class _JmRecombineMemoryTileState extends State<_JmRecombineMemoryTile> {
  bool _saving = false;

  Future<void> _choose() async {
    final current = readJmRecombineMemoryLimit(appdata.settings);
    final selected = await showDialog<JmRecombineMemoryLimit>(
        context: context,
        builder: (ctx) => AlertDialog(
                title: const Text('JM 图片重组内存上限'),
                content: SizedBox(
                    width: 400,
                    child: SingleChildScrollView(
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                      for (final option in JmRecombineMemoryLimit.values)
                        ListTile(
                            title: Text('${option.label}'
                                '${option == JmRecombineMemoryLimit.mib128 ? '（默认）' : ''}'),
                            subtitle: Text(option.warning),
                            trailing: current == option
                                ? const Icon(Icons.check)
                                : null,
                            onTap: () => Navigator.pop(ctx, option)),
                      const Text('下载与在线阅读都生效：下载按任务入队时的选择，阅读按当前设置。'
                          '调高只放宽准入；64 MiB 压缩输入与 128 MiB 输出仍是独立硬上限。'),
                    ]))),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消'))
                ]));
    if (!mounted || selected == null || selected == current) {
      return;
    }
    // 只有"调高"才需要确认；调低可以立即保存。
    if (selected.bytes > current.bytes) {
      final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                  title: const Text('调高 JM 图片重组内存上限？'),
                  content: Text('将从 ${current.label} 调到 ${selected.label}。\n'
                      '${selected.warning}；调高只放宽准入，不缩放图片，也不保证任何档位一定不 OOM。\n'
                      '已缓存页不会重拼，之后的新页/新任务才使用新上限。'),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('取消')),
                    FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('确认调高')),
                  ]));
      if (confirmed != true || !mounted) return;
    }
    setState(() => _saving = true);
    try {
      await ComicSourcePreferences.save({
        jmRecombineMemorySettingIndex: encodeJmRecombineMemoryLimit(selected),
      });
    } catch (_) {
      if (mounted) _showSettingMessage(context, '保存失败，仍使用原上限');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = readJmRecombineMemoryLimit(appdata.settings);
    return ListTile(
        key: const ValueKey('jm-recombine-memory'),
        leading: const Icon(Icons.memory_outlined),
        title: Text('JM 图片重组内存上限'.tl),        subtitle: Text('${current.label}'
            '${current == JmRecombineMemoryLimit.mib128 ? '（默认）' : ''}\n'
            '默认 128 已覆盖绝大多数页；调高可拼超大图，低端机可能闪退；'
            '不影响 64 MiB 输入 / 128 MiB 输出硬上限。'),
        trailing: _saving
            ? const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.chevron_right),
        onTap: _saving ? null : _choose);
  }
}

/// jm API 域名设置：自动更新（拉 bytepluses）+ 手填兜底 + API 分流选择
class _JmApiDomainsTile extends StatefulWidget {
  const _JmApiDomainsTile();

  @override
  State<_JmApiDomainsTile> createState() => _JmApiDomainsTileState();
}

class _JmApiDomainsTileState extends State<_JmApiDomainsTile> {
  bool _busy = false;

  List<String> get _domains => appdata.settings[85]
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();

  Future<void> _updateDomains() async {
    setState(() => _busy = true);
    try {
      final ok = await JmNetwork().getApiDomains();
      if (!mounted) return;
      setState(() {});
      final domains = appdata.settings[85];
      if (ok) {
        showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('更新成功'),
            content: Text('已获取域名：\n$domains'),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('确定'),
              ),
            ],
          ),
        );
      } else {
        _showSettingMessage(context, '域名获取失败，仍使用当前域名');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _editDomains() {
    final ctrl = TextEditingController(text: appdata.settings[85]);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('手填 jm API 域名'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            hintText: 'domain1.com,domain2.com',
            border: OutlineInputBorder(),
          ),
          maxLines: 3,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              final val = ctrl.text.trim();
              if (val.isNotEmpty) {
                appdata.settings[85] = val;
                await appdata.updateSettings();
                await JmNetwork().selectDomain();
              }
              if (ctx.mounted) Navigator.of(ctx).pop();
              if (mounted) {
                setState(() {});
                _showSettingMessage(context, '域名已保存');
              }
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final domains = _domains;
    final idx = (int.tryParse(appdata.settings[17]) ?? 0)
        .clamp(0, domains.isEmpty ? 0 : domains.length - 1);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          leading: const Icon(Icons.dns_outlined),
          title: const Text('jm API 域名'),
          subtitle: Text(
            appdata.settings[85],
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          trailing: _busy
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Wrap(
                  spacing: 0,
                  children: [
                    TextButton(
                      onPressed: _updateDomains,
                      child: const Text('自动更新'),
                    ),
                    TextButton(
                      onPressed: _editDomains,
                      child: const Text('手填'),
                    ),
                  ],
                ),
        ),
        if (domains.length > 1)
          buildResponsiveSettingTile(
            leading: const Icon(Icons.alt_route),
            title: const Text('API 分流'),
            subtitle: const Text('手动选择使用第几个 API 域名'),
            trailingWidth: 150,
            trailing: Select(
              width: 150,
              initialValue: idx.toString(),
              values: [for (var i = 0; i < domains.length; i++) i.toString()],
              titles: [for (var i = 0; i < domains.length; i++) '分流${i + 1}'],
              onChanged: (value) {
                appdata.settings[17] = value;
                appdata.updateSettings();
              },
            ),
          ),
      ],
    );
  }
}

// 「修正已下载文件夹名」（`_FixDirectoryNamesTile`）已整体移到
// `app_settings.dart` 的「数据管理」区 —— 那是历史数据维护动作，不是下载参数。
// 同时它已收窄为**只处理哔咔（picacg）的记录**（见 `fixDirectoryNames` 的注释）。

/// Pixiv 下载的**目录名模板**（`settings[153]`）。
///
/// 弹窗内提供实时预览：模板是纯字符串，用户很难凭空想象"`{title}-{author}` 到底
/// 长什么样"，给他一句样例远比解释语法有效。
class _PixivDirNameTemplateTile extends StatefulWidget {
  const _PixivDirNameTemplateTile();

  @override
  State<_PixivDirNameTemplateTile> createState() =>
      _PixivDirNameTemplateTileState();
}

class _PixivDirNameTemplateTileState extends State<_PixivDirNameTemplateTile> {
  Future<void> _showDialog() async {
    final parsed = parsePixivDirNameTemplate(
      appdata.settings[pixivDirNameTemplateSettingIndex],
    );
    // 弹窗内的当前值：由编辑器经 onChanged 报上来，点「确定」才写盘。
    // 编辑器自己不碰持久化 —— 拖动排序的过程中绝不写 settings。
    var currentFields = parsed.fields;
    var currentSeparator = parsed.separator;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text('Pixiv 下载目录名模板'.tl),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(
              child: PixivDirNameTemplateEditor(
                initialFields: parsed.fields,
                initialSeparator: parsed.separator,
                onChanged: (fields, separator) {
                  currentFields = fields;
                  currentSeparator = separator;
                  // 只为让「确定」按钮的可用态跟着勾选数变化。
                  setDialogState(() {});
                },
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('取消'.tl),
            ),
            FilledButton(
              // 一个字段都没勾时不写盘：空模板会被渲染层退回默认模板，
              // 那是用户没预期的结果，不如直接拦住。
              onPressed: currentFields.isEmpty
                  ? null
                  : () async {
                      appdata.settings[pixivDirNameTemplateSettingIndex] =
                          buildPixivDirNameTemplate(
                        currentFields,
                        currentSeparator,
                      );
                      await appdata.updateSettings();
                      if (ctx.mounted) {
                        Navigator.of(ctx).pop();
                      }
                      if (mounted) {
                        setState(() {});
                      }
                    },
              child: Text('确定'.tl),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final parsed = parsePixivDirNameTemplate(
      appdata.settings[pixivDirNameTemplateSettingIndex],
    );
    return ListTile(
      leading: const Icon(Icons.drive_file_rename_outline),
      title: Text('下载目录名模板'.tl),
      subtitle: Text(
        '当前：${buildPixivDirNameTemplate(parsed.fields, parsed.separator)}\n'
                '示例：${pixivDirNameTemplatePreview(parsed.fields, parsed.separator)}'
            .tl,
      ),
      isThreeLine: true,
      trailing: const Icon(Icons.chevron_right),
      onTap: _showDialog,
    );
  }
}

/// Pixiv **专属下载目录**（`settings[152]`）。
///
/// ## 36 号起的默认位置
///
/// 留空**不再**表示"与其它来源共用「本应用下载目录」"，而是
/// **`<数据目录>/download_pixiv`**（与 `download` 同级）——
/// 真机反馈里 Pixiv 的目录/单图/zip 混在 `download` 里"裸露在外面"，
/// 用户要求单独放。解析统一走 `effectivePixivDownloadRoot()`。
///
/// ⚠️ 它始终是一个**独立下载根**：读取侧会把它当成"本应用的另一个下载源"
/// 参与列表扫描（见 `local_library_scan.dart` 的 Pixiv 源）。
///
/// ## 旧内容迁移
///
/// 改默认位置只影响**新**下载。36 号之前已经落进 `download` 的内容由本 tile
/// 下方的迁移入口负责搬（`foundation/pixiv_download_migration.dart`）。
/// ## 可测性（066 复查补）
///
/// 066 给本 Tile 加了「下载根迁移未完成 → 继续」入口。这条链的正确性有三件事
/// 只能靠 widget 测试钉住，且**都不会自己报错**：
/// 1. 入口的**显示判据**是 `hasPendingPixivRootMove`（存在性），不是
///    `pendingPixivRootMove != null`（可解析值）—— 用后者会在 journal 损坏时
///    漏提示；
/// 2. 续跑成功后必须写 `settings[152]`（迁移失败时它还没被写，见 F16）；
/// 3. 写完之后必须 `setState` 让入口**立刻消失**，否则用户以为没搬完。
///
/// 为此本类由私有提升为公开（同 part 先例：`PixivMigrationDialog`、
/// `PixivRootMoveDialog`、`PixivDirNameTemplateEditor`），并提供两个
/// **仅供测试**的可选注入，默认 null 时走真实实现：
/// - [rootMoveRunner]：避免 widget 测试里跑真实的整库搬迁；
/// - [rescanLocalComics]：避免触发 `_reloadManagedDataManagers` 的全库重扫
///   （那是与本 Tile 无关的重活，在 fake-async 下极易挂住）。
class PixivDownloadDirTile extends StatefulWidget {
  const PixivDownloadDirTile(
      {super.key,
      this.rootMoveRunner,
      this.rescanLocalComics,
      this.resumeTaskBuilder});

  /// 测试注入用：续跑时透传给 [PixivRootMoveDialog] 的 `runner`。
  final Future<void> Function({
    String? from,
    String? to,
    bool resume,
    void Function(String stage)? afterStage,
  })? rootMoveRunner;

  /// 测试注入用：续跑成功后的"重扫本地库"步骤；为 null 时走真实
  /// `_runRescanLocalComics`。
  final Future<void> Function(BuildContext context)? rescanLocalComics;

  /// 测试注入用：入口持有的续跑任务 future；为 null 时走真实
  /// `resumePixivRootMove()`。
  ///
  /// 仅用于验证"页面 unmount 后迁移完成仍写 settings[152]"—— 这条路径
  /// 必须有真实 future 才能复现。
  final Future<void> Function()? resumeTaskBuilder;

  @override
  State<PixivDownloadDirTile> createState() => _PixivDownloadDirTileState();
}

class _PixivDownloadDirTileState extends State<PixivDownloadDirTile> {
  /// 每个候选源根里还留着多少条 Pixiv 记录（43 号续）。
  ///
  /// 全部为 0 时**不显示**迁移入口 —— 一个常年存在的"迁移"按钮会让人以为
  /// 总有什么要搬。
  ///
  /// 用 Map 而不是单个计数：源根不止一个。36 号只查了默认根，而真机上
  /// Pixiv 内容会随"换下载目录"的迁移落进 `settings[22]`
  ///（见 `pixivRelocationSourceRoots` 的注释），只查默认根会永远数不到。
  Map<String, int> _pendingByRoot = <String, int>{};

  int get _pendingTotal =>
      _pendingByRoot.values.fold<int>(0, (sum, count) => sum + count);

  @override
  void initState() {
    super.initState();
    unawaited(_detectLegacyEntries());
  }

  Future<void> _detectLegacyEntries() async {
    final counts = <String, int>{};
    for (final root in pixivRelocationSourceRoots()) {
      final count = await countPixivEntriesInRoot(root);
      if (count > 0) {
        counts[root] = count;
      }
    }
    if (!mounted) {
      return;
    }
    setState(() => _pendingByRoot = counts);
  }

  Future<String?> _pickFolder() async {
    try {
      return await FilePicker.platform.getDirectoryPath();
    } catch (_) {
      return null;
    }
  }

  void _openCurrentDirectory(String path) {
    if (path.isEmpty) {
      return;
    }
    if (Platform.isWindows) {
      Process.run('explorer', [path]);
    } else if (Platform.isMacOS) {
      Process.run('open', [path]);
    } else if (Platform.isLinux) {
      Process.run('xdg-open', [path]);
    }
  }

  Widget _buildPathDisplay(BuildContext context, String display) {
    return Container(
      width: double.infinity,
      height: 40,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Theme.of(context).colorScheme.outline),
      ),
      child: Text(
        display,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14),
      ),
    );
  }

  Future<void> _applyPixivRoot(String configured, bool migrate) async {
    final normalized = normalizeDownloadDestinationPath(
      configured,
      appPrivateRoot: _androidAppPrivateRoot(),
    );
    // 迁移与初始化都会向目标目录写文件，必须先过统一的可写 gate（含写探针）。
    if (!await ensureWritableDownloadDestination(
      context,
      normalized,
      label: 'Pixiv 下载目录',
    )) {
      return;
    }
    if (!mounted) {
      return;
    }
    final previous = effectivePixivDownloadRoot();
    final target = normalized.isEmpty ? defaultPixivDownloadPath() : normalized;
    try {
      // 077 §4.2.9：同一时刻只允许一条迁移；已有任务时观察当前任务，不并发。
      final shell = MigrationTaskController.instance;
      if (shell.isRunning) {
        await showMigrationProgressDialog(
          context: context,
          title: '迁移进行中',
          kind: shell.current!.kind,
          stageLabelBuilder: (p) =>
              shell.current?.kind == kPixivRootMoveTaskKind
                  ? pixivRootMoveStageLabelValue(p.stage)
                  : '正在迁移',
        );
        return;
      }
      final library = PixivLibrary(previous);
      if (migrate &&
          OnlineDownloadManager.instance.tasks.any(
              (t) => t.sourceKey == 'pixiv' && !t.completed && !t.cancelled)) {
        throw StateError('有未完成的Pixiv下载任务，请先完成或取消后迁移下载根');
      }
      if (Directory(previous).existsSync()) {
        await library.initialize();
        rememberPixivLibrary(previous);
        if (migrate && previous != target) {
          if (previous == appdata.settings[22].trim() ||
              previous == legacyPixivDownloadPath()) {
            throw StateError('当前目录与漫画共用，请先将Pixiv内容归位到独立目录后迁移');
          }
          // 077：任务 future 由入口持有，对话框只观察；关闭对话框不取消任务。
          // `settings[152]` 的写入在 `await future` 成功之后，不能依赖 showDialog 返回值，
          // **也不能依赖页面 mounted**：迁移已成功就必须写设置，否则 journal 已删、
          // 设置仍指向旧根（F16 静默复发）。
          final future = relocatePixivLibrary(previous, target);
          if (mounted) {
            // 079 P1-4：M2 入口同样申请/读取一次通知权限（不阻塞迁移）。
            unawaited(MigrationNotificationController.instance
                .ensureNotificationNotice());
            await showDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (_) => PixivRootMoveDialog(
                from: previous,
                to: target,
                resume: false,
                task: future,
              ),
            );
          }
          try {
            await future;
          } catch (e) {
            if (mounted) {
              showOperationFeedback(context, '迁移失败：$e');
            }
            return;
          }
        }
      }
      final destination = PixivLibrary(resolvePixivLibraryRoot(target));
      await destination.initialize();
      rememberPixivLibrary(destination.root);
      appdata.settings[pixivDownloadDirSettingIndex] = normalized;
      await appdata.updateSettings();
      if (!mounted) return;
      setState(() {});
      await _detectLegacyEntries();
      if (mounted) await _runRescanLocalComics(context);
    } catch (e) {
      if (!mounted) return;
      await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
                  title: const Text('目录设置未完成'),
                  content: Text('$e'),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('知道了'))
                  ]));
    }
  }

  Future<void> _showBrowseDialog() async {
    final previous = effectivePixivDownloadRoot();
    final controller = TextEditingController(
        text: appdata.settings[pixivDownloadDirSettingIndex]);
    await showDialog<void>(
        context: context,
        builder: (ctx) => _DirectoryPathDialog(
              title: '设置 Pixiv 专属下载目录',
              hintText: '留空使用默认位置',
              helperText: '勾选转移会连同自定义文件夹和数据库迁移到空目录；不勾选则保留旧位置供浏览。'
                  '点按「浏览」打开内置目录选择（桌面端为系统选择器）。',
              controller: controller,
              initialPath: appdata.settings[pixivDownloadDirSettingIndex],
              hasExistingDownloads: Directory(previous).existsSync(),
              onBrowse: () async {
                // 点按：Android 走内置浏览器；桌面回退系统目录选择器。
                final path = await browseDownloadDirectory(
                  context,
                  title: '选择 Pixiv 下载目录'.tl,
                  purpose: DirectoryBrowserPurpose.downloadDestination,
                  initialPath: controller.text,
                  fallbackPicker: _pickFolder,
                );
                if (path != null && ctx.mounted) controller.text = path;
              },
              onLongPressBrowse: () async {
                final initial = controller.text;
                Navigator.pop(ctx);
                final path = await openInternalDirectoryBrowser(context,
                    title: '选择 Pixiv 下载目录',
                    purpose: DirectoryBrowserPurpose.downloadDestination,
                    initialPath: initial);
                if (path != null && mounted) {
                  final move = await showDialog<bool>(
                      context: context,
                      builder: (inner) => AlertDialog(
                              title: const Text('更改Pixiv下载根'),
                              content: Text('新位置：$path'),
                              actions: [
                                TextButton(
                                    onPressed: () => Navigator.pop(inner),
                                    child: const Text('取消')),
                                TextButton(
                                    onPressed: () =>
                                        Navigator.pop(inner, false),
                                    child: const Text('仅更改路径')),
                                TextButton(
                                    onPressed: () => Navigator.pop(inner, true),
                                    child: const Text('转移到新目录'))
                              ]));
                  if (move != null) await _applyPixivRoot(path, move);
                }
              },
              onRestoreDefault: () {
                controller.text = '';
                return Future<void>.value();
              },
              onOpenCurrentDirectory: () =>
                  _openCurrentDirectory(controller.text),
              onCancel: () => Navigator.pop(ctx),
              onConfirm: (move) async {
                final next = controller.text;
                Navigator.pop(ctx);
                await _applyPixivRoot(next, move);
              },
            ));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    controller.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 36 号起**恒有生效路径**（未设置时是默认的 `<数据目录>/download_pixiv`），
    // 所以不再显示"未设置"——那会让用户以为 Pixiv 内容没有自己的目录。
    // trailing 只放短占位（与「原应用下载目录」tile 的 `未设置` 一致）：
    // 写长文案会把 trailing 撑满，标题被挤成两行（真机截图已暴露）。
    final display = effectivePixivDownloadRoot();
    final useDefault = pixivDownloadRootIsDefault();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        buildResponsiveSettingTile(
          leading: const Icon(Icons.folder_special_outlined),
          title: Text('Pixiv 专属下载目录'.tl),
          subtitle: Text(
            useDefault
                ? '默认与「本应用下载目录」同级，单独存放 Pixiv 内容'.tl
                : '已自定义：Pixiv 的下载都落到这个独立目录'.tl,
          ),
          trailingWidth: 220,
          onTap: _showBrowseDialog,
          trailing: _buildPathDisplay(context, display),
        ),
        if (_pendingTotal > 0)
          ListTile(
            leading: const Icon(Icons.drive_file_move_outline),
            title: Text('把旧的 Pixiv 下载搬过来'.tl),
            subtitle: Text(
              '检测到 $_pendingTotal 项 Pixiv 内容仍在其它下载目录里'.tl,
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _migrateLegacyEntries,
          ),
        // 066：下载根整库搬迁的**续跑入口**（与「下载文件夹」页那条入口并存，
        // 原入口不删）。
        //
        // 判据用 `hasPendingPixivRootMove`（只看文件存在）而**不是**
        // `pendingPixivRootMove != null`：后者在 JSON 解析失败时返回 null，
        // 用它判会漏提示，用户看不到"有未完成迁移"。
        if (hasPendingPixivRootMove)
          ListTile(
            leading: const Icon(Icons.sync_problem_outlined),
            title: Text('下载根迁移未完成'.tl),
            subtitle: Text('上次搬迁没走完，可从这里继续'.tl),
            trailing: const Icon(Icons.chevron_right),
            onTap: _resumePixivRootMove,
          ),
        // 126：Pixiv 下载根合并（与「转移到新目录」的 M2 空目录整根搬迁、
        // 「把旧的 Pixiv 下载搬过来」的 M1 归位是三条独立链路）。
        const Divider(),
        ListTile(
          key: const ValueKey('pixiv-library-merge-entry'),
          leading: const Icon(Icons.merge_type),
          title: Text('合并到已有 Pixiv 库…'.tl),
          subtitle: Text(
            '可安全导入的作品移入已有库；重复与冲突留在源位置。\n源：$display',
          ),
          isThreeLine: true,
          trailing: const Icon(Icons.chevron_right),
          onTap: _openPixivLibraryMerge,
        ),
        if (_hasPendingPixivLibraryMerge())
          ListTile(
            key: const ValueKey('pixiv-library-merge-resume-entry'),
            leading: const Icon(Icons.sync_outlined),
            title: Text('继续未完成的 Pixiv 库合并'.tl),
            subtitle: const Text('打开查看 journal/报告进度；不会自动恢复，需显式点继续'),
            trailing: const Icon(Icons.chevron_right),
            onTap: _openPixivLibraryMerge,
          ),
        ListTile(
          key: const ValueKey('pixiv-library-merge-reports-entry'),
          leading: const Icon(Icons.assignment_outlined),
          title: Text('查看 Pixiv 库合并报告'.tl),
          subtitle: const Text('成功/部分/停止的持久报告、逐项保留原因与残留导出'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _openPixivLibraryMergeReports,
        ),
      ],
    );
  }

  bool _hasPendingPixivLibraryMerge() {
    try {
      return hasPendingPixivLibraryMerge();
    } catch (_) {
      // 只影响入口提示的显示；真实合并/恢复仍由 D/闸门判定。
      return false;
    }
  }

  /// 打开合并页：生产走真实 API（不传 options）；只收起页面、不取消任务。
  Future<void> _openPixivLibraryMerge() async {
    final shell = MigrationTaskController.instance;
    if (shell.isRunning && shell.current?.kind != kPixivLibraryMergeTaskKind) {
      await showMigrationProgressDialog(
        context: context,
        title: '迁移进行中',
        kind: shell.current!.kind,
        stageLabelBuilder: (p) => '正在迁移',
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const PixivLibraryMergePage()),
    );
    if (!mounted) return;
    // 合并成功会在 D 的 cutover 里写 settings[146]；回页后刷新当前根显示与
    // 本地库。即使页面被 pop 后重推，本 tile 也可能被缓存，必须 setState。
    setState(() {});
    await _detectLegacyEntries();
    if (!mounted) return;
    final rescan = widget.rescanLocalComics;
    if (rescan != null) {
      await rescan(context);
    } else {
      await _runRescanLocalComics(context);
    }
  }

  Future<void> _openPixivLibraryMergeReports() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const PixivLibraryMergeReportPage(),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  /// 续跑未完成的下载根迁移。
  ///
  /// ## 顺序上的两个坑（都会静默失效）
  ///
  /// 1. **`pending` 必须在 `await` 之前读出来存好**：续跑成功后 journal 已被
  ///    删除，`pendingPixivRootMove` 会返回 `null`，那时就拿不到 `to` 了
  ///    —— 第 ③ 步会被静默跳过，设置页长期显示旧根。
  /// 2. **`pending` 与 `from`/`to` 都按可空处理**：JSON 解析失败时
  ///    `pendingPixivRootMove` 返回 `null`，但这不代表"没有迁移"
  ///    （`hasPendingPixivRootMove` 仍为真）。此时照常续跑（让它自己读 journal），
  ///    只是**跳过写 settings** 并提示用户手动核对。
  Future<void> _resumePixivRootMove() async {
    // 077 §4.2.9：已有任务时只观察，不并发启动第二条。
    final shell = MigrationTaskController.instance;
    if (shell.isRunning) {
      await showMigrationProgressDialog(
        context: context,
        title: '迁移进行中',
        kind: shell.current!.kind,
        stageLabelBuilder: (p) => shell.current?.kind == kPixivRootMoveTaskKind
            ? pixivRootMoveStageLabelValue(p.stage)
            : '正在迁移',
      );
      return;
    }
    final pending = pendingPixivRootMove;
    // 测试注入 runner 时保持旧的“runner 在对话框内跑”路径；生产路径由入口
    // 持有 future，对话框只观察，关闭不取消。
    final task = widget.resumeTaskBuilder != null
        ? widget.resumeTaskBuilder!()
        : (widget.rootMoveRunner == null ? resumePixivRootMove() : null);
    var ok = false;
    if (mounted) {
      // 079 P1-4：M2 续跑入口同样申请/读取一次通知权限（不阻塞迁移）。
      unawaited(
          MigrationNotificationController.instance.ensureNotificationNotice());
      ok = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (_) => PixivRootMoveDialog(
              resume: true,
              from: pending?.from,
              to: pending?.to,
              runner: widget.rootMoveRunner,
              task: task,
            ),
          ) ==
          true;
    }
    // 077 复查：settings 写入**不依赖页面 mounted** —— 迁移成功后 journal 已被
    // `rebased` 删除，若这里因页面被 pop 就 return，设置会永远停在旧根（F16）。
    if (task != null) {
      try {
        await task;
      } catch (e) {
        if (mounted) showOperationFeedback(context, '迁移失败：$e');
        return;
      }
    } else if (!ok) {
      return;
    }
    if (pending != null) {
      // F16：迁移失败时 `settings[152]` 尚未写入（写 settings 在迁移之后），
      // 所以续跑成功后必须补写，否则设置页仍显示旧根。
      final destination = PixivLibrary(resolvePixivLibraryRoot(pending.to));
      await destination.initialize();
      rememberPixivLibrary(destination.root);
      appdata.settings[pixivDownloadDirSettingIndex] =
          normalizeDownloadDestinationPath(
        pending.to,
        appPrivateRoot: _androidAppPrivateRoot(),
      );
      await appdata.updateSettings();
      // 077 复查：设置已写，重扫只是 UI 对齐；页面已 pop 就跳过，不再依赖
      // mounted 决定是否写 settings。
      if (!mounted) {
        return;
      }
      final rescan = widget.rescanLocalComics;
      if (rescan != null) {
        await rescan(context);
      } else {
        await _runRescanLocalComics(context);
      }
    }
    if (!mounted) {
      return;
    }
    // 第 ④ 步不能省：`hasPendingPixivRootMove` 是每次 build 即时读取的，
    // 不 setState 本 Tile 不会重建，那条「下载根迁移未完成」会留在屏幕上，
    // 用户会以为没搬完。`_detectLegacyEntries()` 也顺带把 `_pendingByRoot`
    // 刷新到新根。
    setState(() {});
    await _detectLegacyEntries();
    if (pending == null && mounted) {
      showOperationFeedback(context, '设置页显示的路径可能仍旧，请手动核对下载目录');
    }
  }

  /// 把各候选源根里的 Pixiv 内容搬到当前生效的 Pixiv 根。
  ///
  /// 先确认再执行：这是**数据搬迁**，不能让用户在没被告知的情况下触发。
  /// 进度与结果都在对话框里（[_PixivMigrationDialog]），完成后重扫本地库，
  /// 让"已下载 / 资源库"立刻反映新位置。
  ///
  /// 源根可能有**多个**（默认根 + 用户自定义下载目录），逐个搬、每个弹一次
  /// 进度框 —— 复用同一个对话框，比把多源塞进去改动更小。
  Future<void> _migrateLegacyEntries({String? targetOverride}) async {
    final requestedTarget = (targetOverride ?? '').trim();
    final to = targetOverride == null
        ? effectivePixivDownloadRoot()
        : (requestedTarget.isEmpty
            ? defaultPixivDownloadPath()
            : requestedTarget);
    final sources = _pendingByRoot.entries
        .where((entry) => entry.value > 0 && entry.key != to)
        .toList();
    if (sources.isEmpty) {
      return;
    }
    final pendingTotal =
        sources.fold<int>(0, (sum, entry) => sum + entry.value);
    final breakdown = sources
        .map((entry) => '· ${entry.key}\n  （${entry.value} 项）')
        .join('\n');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('迁移 Pixiv 下载内容'.tl),
        content: Text(
          '把下列位置里的 $pendingTotal 项 Pixiv 内容移动到：\n$to\n\n'
                  '$breakdown\n\n'
                  '· 只移动 Pixiv 的内容，其它来源原样不动；\n'
                  '· 目标已存在同名条目会跳过，不会覆盖；\n'
                  '· 移动失败的内容留在原处，不会丢失。'
              .tl,
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('开始迁移'.tl),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    // 077 §4.2.9：已有任务时只观察当前任务，不并发启动第二条。
    final shell = MigrationTaskController.instance;
    if (shell.isRunning) {
      await showMigrationProgressDialog(
        context: context,
        title: '迁移进行中',
        kind: shell.current!.kind,
      );
      return;
    }
    for (final entry in sources) {
      if (!mounted) {
        return;
      }
      // 077：任务 future 由入口持有；对话框只观察，关闭对话框不取消任务。
      // 抽成顶层函数，让"后台运行 → 任务完成 → 汇总一次"这条顺序可被测试钉住。
      await runMigrationDialogFlow(
        context: context,
        from: entry.key,
        to: to,
        startTask: () => migratePixivDownloadEntries(
          fromRoot: entry.key,
          toRoot: to,
        ),
      );
    }
    if (!mounted) {
      return;
    }
    await _detectLegacyEntries();
    if (!mounted) {
      return;
    }
    // 43 号续：**归位完成后清掉"无封面"标记**。
    //
    // 那些条目在归位**之前**（路径指向旧目录、实体已失效）就已经被打了
    // `noCoverSentinel`，而它是**一次性判定** —— 一旦落下，
    // `_ensureManagedDownloadCoverCache` 会直接短路、**永不再探测**。
    // 于是归位后封面文件明明就在包里，列表却永远是占位图标（真机踩到）。
    //
    // 放在这里而不是 `_refreshInternal`：那里处在 widget 测试路径上，
    // 加真实 IO 会让 `pumpAndSettle` 永不收敛。
    await LocalLibraryManager().clearAllNoCoverSentinels();
    if (!mounted) {
      return;
    }
    await _runRescanLocalComics(context);
  }
}

/// 入口持有任务 future、对话框只观察的一段完整流程（077 §4.2.9）。
///
/// 抽成顶层函数的原因：**"后台运行 → 任务完成 → 汇总一次"这条顺序**在原来的
/// 内联写法里恒不成立 —— `future.then` 会在 `await future` 返回前把标志置 true，
/// 之后判断 `!futureCompleted` 永远是 false，汇总一次都不出现。顺序必须有回归网。
///
/// [startTask] 由调用方提供（生产是 [migratePixivDownloadEntries]）；返回值为
/// 汇总需要的结果。
Future<void> runMigrationDialogFlow({
  required BuildContext context,
  required String from,
  required String to,
  required Future<PixivMigrationResult> Function() startTask,
}) async {
  final future = startTask();
  var futureCompleted = false;
  unawaited(future.then<void>(
    (_) => futureCompleted = true,
    onError: (_) => futureCompleted = true,
  ));
  // 079 P1-4：启动任务之后、弹进度框之前申请/读取一次通知权限（不阻塞迁移）。
  // 五个对话框都读同一个缓存值，`_noticeDecided` 保证同一次迁移只决定一次。
  unawaited(
      MigrationNotificationController.instance.ensureNotificationNotice());
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PixivMigrationDialog(
      from: from,
      to: to,
      task: future,
    ),
  );
  // **必须在 `await future` 之前记录**：等 future 结束后再读标志，它必然已被
  // 置 true（即使对话框一直开到任务完成），"后台运行"后的汇总就永远不出现。
  final closedBeforeFinish = !futureCompleted;
  PixivMigrationResult result;
  try {
    result = await future;
  } catch (e) {
    if (context.mounted) showOperationFeedback(context, '迁移失败：$e');
    return;
  }
  if (closedBeforeFinish && context.mounted) {
    showOperationFeedback(
      context,
      '迁移结束：已移动 ${result.movedEntries} 项，'
      '跳过 ${result.skippedEntries} 项，失败 ${result.failures.length} 项',
    );
  }
}

/// 迁移进度 / 结果对话框。
///
/// 迁移本身在 [initState] 里启动（不是按钮回调），这样对话框一出现就开始干活，
/// 进度回调只需要 `setState`。完成后再挂一个「完成」按钮 ——
/// 结果必须让用户看到：搬了几条、跳过几条、哪些失败。
///
/// ## 为什么是**公开**类
///
/// 066 §4.5：`download_settings.dart` 在全 `test/` 里零命中，意味着 6 处接入点
/// 里只有这一处改错了没人会发现。把它提升为公开类并加一个可注入的 [runner]，
/// 才能用 widget 测试稳定构造"进行态"并断言进度条真的接进去了。
/// 同 part 已有先例：`PixivDirNameTemplateEditor`。
///
/// ## 可注入 runner
///
/// [runner] 为 null 时走真实实现 [migratePixivDownloadEntries]。
/// **`onProgress` 是签名里不可省的一项**：真实实现本来就有这个具名参数，
/// runner 只做透传。没有它，测试无法把 `_total` 从 0 推到 >0，
/// 也就测不到"进行态"（会退化成只能测文案的纯函数测试）。
class PixivMigrationDialog extends StatefulWidget {
  const PixivMigrationDialog({
    super.key,
    required this.from,
    required this.to,
    this.runner,
    this.task,
  });

  final String from;
  final String to;

  /// 测试注入用；为 null 时走真实 [migratePixivDownloadEntries]。
  final PixivMigrationRunner? runner;

  /// 077：入口持有的任务 future；对话框只观察，关闭不取消。
  final Future<PixivMigrationResult>? task;

  @override
  State<PixivMigrationDialog> createState() => PixivMigrationDialogState();
}

/// 迁移执行器：透传 `onlyEntryIds` 与 `onProgress`，返回结果。
typedef PixivMigrationRunner = Future<PixivMigrationResult> Function({
  String from,
  String to,
  Set<String>? onlyEntryIds,
  void Function(int current, int total, String label)? onProgress,
});

class PixivMigrationDialogState extends State<PixivMigrationDialog> {
  int _current = 0;
  int _total = 0;
  String _label = '';
  PixivMigrationResult? _result;

  /// 首轮结果。重试时另起一行保留，避免"整批一共搬了多少"被重试覆盖。
  PixivMigrationResult? _firstRoundResult;

  /// "没有可重试的条目"的唯一提示位。
  ///
  /// 只在完成态渲染，不改 [_result] —— 见 [_retryFailed] 的顺序要求。
  String? _retryGuard;

  @override
  void initState() {
    super.initState();
    // 077 复查：运行中的阶段/百分比/字节/速度来自任务壳，必须订阅它，
    // 否则 `task` 注入路径（入口持有 future、不传 onProgress）会停在第一帧。
    MigrationTaskController.instance.addListener(_onTaskChanged);
    unawaited(_run());
  }

  @override
  void dispose() {
    MigrationTaskController.instance.removeListener(_onTaskChanged);
    super.dispose();
  }

  void _onTaskChanged() {
    if (!mounted || _result != null) {
      return;
    }
    setState(() {});
  }

  Future<void> _run({Set<String>? onlyIds, bool useTask = true}) async {
    // 防御性：空集合在调用点已挡住（[_retryFailed] 先判空）。这里若收到空集合
    // **直接 return 且不改动任何 State** —— 否则会把 `_result` 留成 null，
    // 进度态永不结束、`PopScope(canPop: _result != null)` 又把返回键锁死，
    // 用户只能杀进程。
    if (onlyIds != null && onlyIds.isEmpty) {
      return;
    }
    PixivMigrationResult result;
    try {
      if (useTask && widget.task != null) {
        // 首轮复用入口创建的 future；重试必须 useTask:false 新建，不能第二次
        // await 已失败的旧 task。
        result = await widget.task!;
      } else {
        final runner = widget.runner;
        result = runner != null
            ? await runner(
                from: widget.from,
                to: widget.to,
                onlyEntryIds: onlyIds,
                onProgress: _onProgress,
              )
            : await migratePixivDownloadEntries(
                fromRoot: widget.from,
                toRoot: widget.to,
                onlyEntryIds: onlyIds,
                onProgress: _onProgress,
              );
      }
    } catch (e) {
      // 注入的 runner（测试）与真实实现都可能抛（真实实现在最外层 catch 里
      // 已经把异常折成 `failures`，但注入了 runner 的场景不会）。
      //
      // **不能把异常吞掉**：否则对话框会永远停在进行态，`PopScope(canPop:
      // _result != null)` 又把返回键锁死，用户只能杀进程。折成一条整体失败
      // 记录，让完成态（含「关闭」）照常出现。
      result = PixivMigrationResult(
        movedEntries: 0,
        skippedEntries: 0,
        failures: <String>['迁移失败：$e'],
      );
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _result = result;
      _firstRoundResult ??= result;
    });
  }

  void _onProgress(int current, int total, String label) {
    if (!mounted) {
      return;
    }
    setState(() {
      _current = current;
      _total = total;
      _label = label;
    });
  }

  @visibleForTesting
  void retryFailedForTesting() => _retryFailed();

  /// 「重试失败项」的点击处理。
  ///
  /// **顺序必须是"先判空、再清状态"**：先清 `_result` 再靠 `_run` 判空 return，
  /// 会让 `_result` 永远停在 null（进度态永不结束 + 返回键锁死）。
  ///
  /// ## 为什么另开一个 `retryFailedForTesting` 出口
  ///
  /// 空集合分支在 UI 上**点不到**：按钮的渲染条件是 `failedIds.isNotEmpty`，
  /// 而走到空集合的前提正是 `failedIds` 为空。既然私有名无法跨库调用，
  /// 就给一个 `@visibleForTesting` 的公开转发，让这条"会把返回键锁死"的保护
  /// 有回归网（计划 §4.5 第 3 条明确要求这一条）。
  void _retryFailed() {
    final ids = _result?.failedIds.toSet() ?? const <String>{};
    if (ids.isEmpty) {
      setState(() => _retryGuard = '没有可重试的条目');
      return;
    }
    setState(() {
      _result = null;
      _current = 0;
      _total = 0;
      _label = '';
      _retryGuard = null;
    });
    unawaited(_run(onlyIds: ids, useTask: false));
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    // 迁移没有取消语义：运行中按系统返回键**不得**关闭对话框
    // （`barrierDismissible: false` 只管点遮罩，不管返回键）。
    // `canPop: _result != null` 的前提是"完成态一定有 `_result`"，
    // 这一点由 [_retryFailed] 的空集合分支保证。
    return PopScope(
      canPop: result != null,
      child:
          result == null ? _buildRunning(context) : _buildDone(context, result),
    );
  }

  Widget _buildRunning(BuildContext context) {
    // 077：runner != null（测试注入）时强制用本地计数，不读任务壳；
    // 生产路径读壳里同 kind 的任务进度，读不到再退回本地。
    MigrationProgress? progress;
    if (widget.runner == null) {
      final controller = MigrationTaskController.instance;
      if (controller.current?.kind == kPixivLegacyMigrationTaskKind) {
        progress = controller.progress;
      }
    }
    progress ??= MigrationProgress(
      stage: 'moving',
      completed: _current,
      total: _total,
      currentEntry: _label,
      unit: MigrationUnit.items,
    );
    final stageLabel = progress.stage == 'scanning' ? '正在统计大小' : '正在归位旧内容';
    return AlertDialog(
      insetPadding: migrationDialogInsetPadding(context),
      contentPadding: kMigrationDialogContentPaddingInsets,
      title: Text('正在迁移 Pixiv 下载'.tl,
          maxLines: 1, overflow: TextOverflow.ellipsis),
      content: migrationDialogContent(
        context,
        SingleChildScrollView(
          child: MigrationProgressView(
            progress: progress,
            value: progress.displayFraction,
            stageLabel: stageLabel,
            notice: MigrationNotificationController.instance.notice,
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('后台运行'.tl),
        ),
      ],
    );
  }

  Widget _buildDone(BuildContext context, PixivMigrationResult result) {
    final failures = result.failures;
    final retrying =
        _firstRoundResult != null && !identical(_firstRoundResult, result);
    return AlertDialog(
      title: Text('迁移完成'.tl),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 重试态下 `movedEntries` 是**本次**搬移数，直接念"已移动 N 项"
            // 会被读成"整批一共搬了多少"，所以文案按重试与否分流。
            Text(
              retrying
                  ? '本次重试：搬移 ${result.movedEntries} 项，'
                      '跳过 ${result.skippedEntries} 项，'
                      '失败 ${failures.length} 项'
                  : '已移动 ${result.movedEntries} 项，'
                      '跳过 ${result.skippedEntries} 项',
            ),
            if (retrying && _firstRoundResult != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '首轮：已移动 ${_firstRoundResult!.movedEntries} 项，'
                  '跳过 ${_firstRoundResult!.skippedEntries} 项，'
                  '失败 ${_firstRoundResult!.failures.length} 项',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            if (failures.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              Text('${failures.length} 项失败：'.tl),
              for (final failure in failures.take(8))
                Text('· $failure',
                    style: Theme.of(context).textTheme.bodySmall),
              if (failures.length > 8)
                Text('· …', style: Theme.of(context).textTheme.bodySmall),
            ],
            if (_retryGuard != null) ...<Widget>[
              const SizedBox(height: 12),
              Text(
                _retryGuard!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        // 出现条件按 **`failedIds`** 判，不按 `failures`：后者可能只含
        // 「迁移失败：<整体异常>」这种没有对应条目的记录，按它判会出现
        // "点了重试却一条都不搬"的空按钮。
        if (result.failedIds.isNotEmpty)
          TextButton(
            onPressed: _retryFailed,
            child: Text('重试失败项'.tl),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('完成'.tl),
        ),
      ],
    );
  }
}

/// 进入某个阶段时的进度显示值（0..1）。纯函数，无副作用。
///
/// 077：权重单一来源下沉到 `pixiv_library_locations.dart`，本函数只委托；
/// 六个返回值逐值不变。copy 段已升级为字节级，由 `_reportRootMoveStage`
/// 按 0.10 → 0.86 插值，不再是"只能停在 0.10"。
double pixivRootMoveStageProgress(String stage) =>
    pixivRootMoveStageProgressValue(stage);

/// 进入某个阶段时的用户可见文案。纯函数，无副作用。
///
/// 077：文案下沉到 `pixiv_library_locations.dart`（panel 也要用），copy 改为
/// “正在复制”（字节级进度已存在，旧的“不细分进度”不再真实）。
///
/// 078 §P0-4：`published` 改为“正在校验新根”、`cleaned` 改为“正在切换下载根”
/// —— 根切换已后移到 `cleaned`，文案必须与后端顺序一致。
String pixivRootMoveStageLabel(String stage) =>
    pixivRootMoveStageLabelValue(stage);

/// 下载根整库搬迁的进度 / 结果对话框（新建与续跑**共用同一实现**）。
///
/// ## 返回值契约（必须照此实现，否则会出现"迁移失败但设置已切"）
///
/// - 类型是 `showDialog<bool>`，**只允许两种返回**：
///   成功后 `pop(true)`、失败后 `pop(false)`；
/// - **失败时不得直接关窗**：异常文案与「关闭 / 重试」按钮留在对话框内，
///   用户点「关闭」才 `pop(false)`；
/// - 调用方必须写成 `final ok = await showDialog<bool>(...); if (ok != true) return;`，
///   **只有 `ok == true` 才继续写 `settings[152]`**；
/// - 对话框内部**不写 settings、不写 journal、不改 root 记忆**，
///   只负责"跑 + 显示 + 返回成功与否"。
///
/// ## 为什么运行中不可关闭
///
/// `relocatePixivLibrary` / `resumePixivRootMove` **没有取消语义**：
/// 关掉对话框不会停止任务，可关闭会让用户以为中断了（064 §4.1 的同款踩坑）。
/// 所以运行时 `barrierDismissible: false` + `PopScope(canPop: false)` 双保险。
class PixivRootMoveDialog extends StatefulWidget {
  const PixivRootMoveDialog({
    super.key,
    this.from,
    this.to,
    this.resume = false,
    this.runner,
    this.task,
  });

  /// 新建迁移的源根；[resume] 为 true 时可空（由 journal 决定）。
  final String? from;

  /// 目标根；[resume] 为 true 时可空（由 journal 决定）。
  final String? to;

  /// true = 续跑 `resumePixivRootMove`；false = 新建 `relocatePixivLibrary`。
  final bool resume;

  /// 测试注入用。为 null 时走真实实现。
  /// 注入的 runner 负责调用业务函数并把 afterStage 转给本对话框。
  final Future<void> Function({
    String? from,
    String? to,
    bool resume,
    void Function(String stage)? afterStage,
  })? runner;

  /// 077：入口持有的任务 future；首轮只观察，重试另起。
  final Future<void>? task;

  @override
  State<PixivRootMoveDialog> createState() => PixivRootMoveDialogState();
}

class PixivRootMoveDialogState extends State<PixivRootMoveDialog> {
  /// 当前显示值（0..1）。初始值按**当前所在阶段**取，不是"下一个阶段"。
  double _value = 0.02;
  String _stage = 'preparing';
  bool _done = false;
  Object? _error;

  /// 标题：`resume` 且拿不到 `from`/`to` 时降级。
  ///
  /// `pendingPixivRootMove` 可能因 JSON 解析失败返回 `null`，此时调用方传进来的
  /// `from`/`to` 都是 null；**不得**用 `from!` / `to!` 硬取（会崩）。
  String get _title {
    if (widget.resume) {
      return widget.from == null || widget.to == null
          ? '继续未完成的下载根迁移'
          : '继续下载根迁移';
    }
    return '正在迁移下载根';
  }

  @override
  void initState() {
    super.initState();
    // 077 复查：`task` 注入路径（入口持有 future、不传 afterStage）不会触发
    // [_onStage]，进度只能来自任务壳 —— 必须订阅它。
    MigrationTaskController.instance.addListener(_onTaskChanged);
    if (widget.resume) {
      // 续跑直接进 `_finishRelocation`，从 journal 记录的那个阶段继续跑。
      //
      // 阶段回调语义：`stage('X')` 在**进入 X 之前**调用，所以 `afterStage`
      // 收到的是"即将开始的新阶段"，而 journal 里的 `stage` 是"当前所在阶段"。
      // 初始值必须取**当前**阶段的显示值：journal 停在 `copy` 时是 0.10，
      // 取成 `published` 的 0.86 就是虚报整段复制进度（首个回调 `published`
      // 会再把它推到 0.86）。
      final pending = pendingPixivRootMove;
      if (pending != null) {
        _stage = pending.stage;
        _value = pixivRootMoveStageProgress(pending.stage);
      }
    }
    unawaited(_run());
  }

  Future<void> _run({bool useTask = true}) async {
    final runner = widget.runner;
    try {
      if (useTask && widget.task != null) {
        // 首轮复用入口创建的 future；重试必须 useTask:false 新建。
        await widget.task!;
      } else if (runner != null) {
        await runner(
          from: widget.from,
          to: widget.to,
          resume: widget.resume,
          afterStage: _onStage,
        );
      } else if (widget.resume) {
        await resumePixivRootMove(afterStage: _onStage);
      } else {
        await relocatePixivLibrary(widget.from!, widget.to!,
            afterStage: _onStage);
      }
    } catch (e) {
      // **不吞异常**：文案留在框内，由用户点「关闭」才 pop(false)。
      if (mounted) {
        setState(() => _error = e);
      }
      return;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _done = true;
      _value = 1;
    });
  }

  @override
  void dispose() {
    MigrationTaskController.instance.removeListener(_onTaskChanged);
    super.dispose();
  }

  void _onTaskChanged() {
    if (!mounted || _done || _error != null) {
      return;
    }
    // 壳里同 kind 的任务进度变化时重绘（task 注入路径没有 afterStage 回调）。
    setState(() {});
  }

  void _onStage(String stage) {
    if (!mounted) {
      return;
    }
    setState(() {
      _stage = stage;
      // 显示值**单调不减**：阶段推进不会回头，避免权重映射写错时条往回跳。
      final next = pixivRootMoveStageProgress(stage);
      _value = next > _value ? next : _value;
    });
  }

  void _retry() {
    setState(() {
      _error = null;
      _done = false;
      _value = widget.resume
          ? pixivRootMoveStageProgress(pendingPixivRootMove?.stage ?? _stage)
          : 0.02;
    });
    unawaited(_run(useTask: false));
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    final finished = _done && error == null;
    // runner != null（测试注入）时用本地 `_value/_stage`，不读任务壳；
    // 生产路径优先读壳里同 kind 的进度。
    MigrationProgress? progress;
    if (widget.runner == null) {
      final controller = MigrationTaskController.instance;
      if (controller.current?.kind == kPixivRootMoveTaskKind) {
        progress = controller.progress;
      }
    }
    final stageIndex = kPixivRootMoveStages.indexOf(_stage);
    progress ??= MigrationProgress(
      // 079 复查 must-fix 1：完成那一刻 `controller.current` 已是 `null`，这里
      // 退回**本地**进度；若仍用 `_stage`（`rebased`/`preparing`…），视图的终态
      // 分支永远不命中，就会继续显示"完成 100% + 速度计算中 · 剩余时间计算中"。
      //
      // 080 复查 must-fix 5：失败帧同理 —— `_error != null` 时必须用 `'failed'`，
      // 否则 `_byteTotalsText` 的 failed 分支在 M2 永远不可达，用户会看到
      // "迁移失败"下面还写着"正在统计大小…"。
      stage: finished ? 'done' : (error != null ? 'failed' : _stage),
      completed: stageIndex < 0 ? 0 : stageIndex,
      total: kPixivRootMoveStages.length,
      unit: MigrationUnit.stages,
      overallFraction: finished ? 1.0 : _value,
    );
    return PopScope(
      // 迁移没有取消语义：运行中（含失败未关闭）不得按返回键关闭，
      // 只能通过按钮显式返回成功与否。
      canPop: finished,
      child: AlertDialog(
        insetPadding: migrationDialogInsetPadding(context),
        contentPadding: kMigrationDialogContentPaddingInsets,
        title: Text(_title.tl, maxLines: 1, overflow: TextOverflow.ellipsis),
        content: migrationDialogContent(
          context,
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              MigrationProgressView(
                progress: progress,
                value: finished ? 1 : (progress.displayFraction ?? _value),
                // 阶段名取**进度里的 stage**，不能用本地 `_stage`：task 注入路径
                // 不经过 `_onStage`，本地值会永远停在首帧的 preparing。
                stageLabel: finished
                    ? '完成'.tl
                    : pixivRootMoveStageLabelValue(progress.stage).tl,
                showItemCount: false,
                showFileProgressCount: true,
                notice: MigrationNotificationController.instance.notice,
              ),
              if (error != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  '$error',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                // 126 P1：只有确有 M2 journal（失败发生在搬迁过程中）才说
                // 「日志与两边资料都已保留」。若失败只是“目标非空”等预检拒绝，
                // 根本没有 journal，不能误导用户“可继续”。
                if (hasPendingPixivRootMove) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    '迁移日志与两边资料都已保留，可稍后重试或继续。'.tl,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ],
            ],
          ),
        ),
        actions: <Widget>[
          if (error != null) ...[
            TextButton(
              onPressed: _retry,
              child: Text('重试'.tl),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text('关闭'.tl),
            ),
          ] else if (finished)
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text('完成'.tl),
            )
          else
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text('后台运行'.tl),
            ),
        ],
      ),
    );
  }
}

/// 目录名模板编辑器：**勾选字段 + 拖拽排序 + 分隔符选择 + 实时预览**。
///
/// **公开且纯受控、零持久化**：初值从参数进，当前值经 [onChanged] 报出。
/// 这样拆有两个理由：
/// 1. **可测** —— 能直接 widget 测试构造它，验证 `ReorderableListView` 放进弹窗时的
///    布局约束（这是最容易到真机才暴露的一类问题）。私有类无法被测试构造。
/// 2. **与落盘解耦** —— 编排逻辑与"写 settings"分开，宿主持有副本、点保存才落盘，
///    与参考实现的结构一致（它的 `TestStepEditor` 同样是纯受控公开组件）。
class PixivDirNameTemplateEditor extends StatefulWidget {
  const PixivDirNameTemplateEditor({
    super.key,
    required this.initialFields,
    required this.initialSeparator,
    required this.onChanged,
  });

  /// 初始**已勾选**的字段，按初始顺序。
  final List<String> initialFields;

  /// 初始分隔符。
  final String initialSeparator;

  /// 勾选 / 顺序 / 分隔符任一变化时回调；`fields` 只含勾选项，按当前顺序。
  final void Function(List<String> fields, String separator) onChanged;

  @override
  State<PixivDirNameTemplateEditor> createState() =>
      _PixivDirNameTemplateEditorState();
}

class _PixivDirNameTemplateEditorState
    extends State<PixivDirNameTemplateEditor> {
  /// **全部**字段的当前排列（含未勾选的）。
  ///
  /// 未勾选的字段也留在列表里占位：这样"取消勾选"只改勾选态、**不动位置**，
  /// 重新勾选时它还在原处。这条语义照搬自参考实现 —— 比"只把勾选项拿来排序"
  /// 少一个"取消后位置丢失"的交互难题。
  late List<String> _order;

  late final Set<String> _selected;
  late String _separator;

  /// 历史值里的分隔符可能不在候选内（例如手写过 `{title} ({author})`）。
  /// 不丢弃它：作为额外选项显示出来，用户不主动改就不会被改掉。
  late final List<String> _separatorOptions;

  @override
  void initState() {
    super.initState();
    _order = List<String>.of(kPixivDirNameFieldKeys);
    _selected = <String>{...widget.initialFields};
    // 未勾选项保留默认位置；已勾选项在对应位置按保存的顺序还原。
    // 默认只勾标题/ID 时，作者仍在首行，而不是被挤到已勾选项后面。
    var selectedIndex = 0;
    for (var i = 0; i < _order.length; i++) {
      if (_selected.contains(_order[i])) {
        _order[i] = widget.initialFields[selectedIndex++];
      }
    }
    _separator = widget.initialSeparator;
    _separatorOptions = <String>[
      ...kPixivDirNameSeparators,
      if (!kPixivDirNameSeparators.contains(_separator)) _separator,
    ];
  }

  /// 当前勾选项，按列表顺序 —— 这就是最终会写进模板串的字段序列。
  List<String> get _orderedSelected => <String>[
        for (final key in _order)
          if (_selected.contains(key)) key,
      ];

  void _emit() {
    widget.onChanged(_orderedSelected, _separator);
  }

  /// 分隔符的展示名：空串与单个空格在 chip 上看不出区别，需要可读占位。
  String _separatorLabel(String option) {
    if (option.isEmpty) {
      return '无'.tl;
    }
    if (option == ' ') {
      return '空格'.tl;
    }
    return option;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = _orderedSelected;
    final preview = pixivDirNameTemplatePreview(selected, _separator);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '勾选要包含的字段，长按可拖动调整顺序。'.tl,
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        ReorderableListView.builder(
          // 与参考实现一致：让列表**自适应内容高度**（shrinkWrap + 禁自身滚动），
          // 而不是在外面套固定高度。固定高度一旦与"圆角卡片 + 两行文字"的实际行高
          // 对不上，列表就会变成内部可滚，拖动与滚动手势互相干扰。
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          buildDefaultDragHandles: false,
          itemCount: _order.length,
          // 拖动中的浮起卡片保持与静态一致的圆角：默认实现会套一层带阴影的直角
          // Material 方块，把圆角盖掉。
          proxyDecorator: (child, index, animation) => AnimatedBuilder(
            animation: animation,
            builder: (context, _) => Transform.scale(
              scale: 1 + animation.value * 0.02,
              child: Material(
                color: Colors.transparent,
                elevation: 0,
                child: child,
              ),
            ),
          ),
          onReorder: (oldIndex, newIndex) {
            setState(() {
              // **整列表替换**，不能写成 `clear()` + `addAll()` 原地改：
              // `ReorderableListView` 依赖 children 列表被换成新实例来重建 ——
              // 原地修改会让它只生效一次，之后再也拖不动。
              _order = reorderPixivDirNameFieldOrder(
                _order,
                oldIndex,
                newIndex,
              );
            });
            _emit();
          },
          itemBuilder: (context, index) {
            final key = _order[index];
            final selected = _selected.contains(key);
            return ReorderableDelayedDragStartListener(
              key: ValueKey<String>('pixiv-dir-field-$key'),
              index: index,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: _PixivDirNameFieldRow(
                  label: (kPixivDirNameFieldLabels[key] ?? key).tl,
                  variable: '{$key}',
                  selected: selected,
                  onToggle: () {
                    setState(() {
                      if (selected) {
                        _selected.remove(key);
                      } else {
                        _selected.add(key);
                      }
                    });
                    _emit();
                  },
                ),
              ),
            );
          },
        ),
        const Divider(),
        Text('分隔符'.tl, style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          children: [
            for (final option in _separatorOptions)
              ChoiceChip(
                label: Text(_separatorLabel(option)),
                selected: _separator == option,
                onSelected: (_) {
                  setState(() => _separator = option);
                  _emit();
                },
              ),
          ],
        ),
        const SizedBox(height: 12),
        Text('预览'.tl, style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        SelectableText(
          selected.isEmpty ? '（未勾选任何字段）'.tl : preview,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          '只影响之后的新下载；已下载目录不会被重命名'
                  '（目录名已写进下载记录，改名会让旧记录找不到内容）。'
              .tl,
          style: theme.textTheme.bodySmall,
        ),
        if (selected.isEmpty) ...[
          const SizedBox(height: 8),
          Text(
            '至少要勾选一个字段。'.tl,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
      ],
    );
  }
}

/// 单个字段行：**圆角卡片 + 勾选框 + 字段名/变量名 + 拖拽手柄**。
///
/// 观感照搬参考实现（12 圆角、勾选换底色与边框）；区别是**保留明确的勾选框** ——
/// 参考项目用"整行底色"表达的是"算不算计入 PASS"这个附加维度，
/// 而这里"包不包含这个字段"是主语义，必须一眼看出勾没勾。
///
/// 手柄只是视觉提示：**整行都能长按拖动**（见外层 `ReorderableDelayedDragStartListener`）。
class _PixivDirNameFieldRow extends StatelessWidget {
  const _PixivDirNameFieldRow({
    required this.label,
    required this.variable,
    required this.selected,
    required this.onToggle,
  });

  final String label;
  final String variable;
  final bool selected;
  final VoidCallback onToggle;

  static const double _radius = 12;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: selected
            ? scheme.primary.withValues(alpha: 0.08)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(_radius),
        border: Border.all(
          color: selected
              ? scheme.primary.withValues(alpha: 0.35)
              : scheme.outlineVariant,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(_radius),
        onTap: onToggle,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Row(
            children: [
              // 勾选框自己消费点击、不冒泡到外层 InkWell，因此不会双触发。
              Checkbox(value: selected, onChanged: (_) => onToggle()),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      variable,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 2, right: 8),
                child: Icon(
                  Icons.drag_handle,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 导出清单「默认勾选字段」设置项（26 号计划）。
///
/// 点击打开字段勾选对话框；**确定才写 prefs、取消不写**。该偏好走
/// SharedPreferences（`download_export_preferences`），**不写 appdata.settings**
/// ——因此不占 227 槽，也不随 `.picadata` 导出包迁移（用户 2026-11-28 拍板）。
class _ExportManifestFieldsTile extends StatefulWidget {
  const _ExportManifestFieldsTile();

  @override
  State<_ExportManifestFieldsTile> createState() =>
      _ExportManifestFieldsTileState();
}

class _ExportManifestFieldsTileState extends State<_ExportManifestFieldsTile> {
  DownloadExportPreferences _prefs = DownloadExportPreferences.defaults();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final prefs = await readDownloadExportPreferences();
    if (!mounted) return;
    setState(() => _prefs = prefs);
  }

  Future<void> _edit() async {
    final result = await showDialog<DownloadExportFieldConfiguration>(
      context: context,
      builder: (_) => _ExportFieldPickerDialog(initial: _prefs.defaultFields),
    );
    if (result == null || !mounted) return;
    try {
      await writeDownloadExportPreferences(
        _prefs.copyWith(defaultFields: result),
      );
      if (!mounted) return;
      setState(() => _prefs = _prefs.copyWith(defaultFields: result));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('保存失败：$error')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final fields = _prefs.defaultFields.fields;
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.checklist_outlined),
      title: const Text('默认勾选字段'),
      subtitle: Text(
        fields.isEmpty ? '未选择' : fields.map((field) => field.label).join('、'),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: _edit,
    );
  }
}

/// 两个设置项共同决定调度器真正拿到的内存预算（仅用于设置页**展示**）。
///
/// `settings[131]`（056 单页准入上限）与 `settings[132]`（本次调度预算）语义
/// 正交、写进同一个调度器 `memoryBudgetBytes`，所以页面要把合成规则复现一次，
/// 否则显示的数字与实际不符：
/// * 智能：`min(策略档位, 准入上限)` —— 准入上限都没开到的页，给再多预算也用不上；
/// * 固定：`max(准入上限, 并发 × 128 MiB)` —— 固定的**是并发**，预算必须容得下
///   用户选的并发数，否则调度器会静默少开。
///
/// 注意：运行期调度器**不**读 056 上限（那个是逐页准入阈值，不是调度预算），
/// 所以这里的展示口径是「页面能解释给用户的数字」，不是调度器字段的回读。
int _effectiveMemoryBudgetMib(
  JmRecombineSchedulePolicy policy, {
  required JmRecombineMemoryLimit memoryLimit,
}) {
  final ceiling = memoryLimit.mib;
  if (!policy.isFixed) {
    return policy.memoryBudgetMib < ceiling ? policy.memoryBudgetMib : ceiling;
  }
  final concurrencyMib = policy.concurrencyBudgetBytes >> 20;
  final floor = ceiling > concurrencyMib ? ceiling : concurrencyMib;
  return policy.memoryBudgetMib > floor ? policy.memoryBudgetMib : floor;
}

/// 「禁漫 (jm) 网络」分组里的重组调度设置：紧跟 JM 下载图片保存方式，
/// 与 056「JM 图片重组内存上限」相邻（同属阅读器与图像段、语义相邻）。
///
/// 本组是**一个有状态的分组**（不是散落的 const tile）：模式/并行/预算三项改完
/// 必须立刻反映到显示上，而 `_buildDownloadSettings` 建成的是常量子树，
/// 散装 tile 没有重建入口。
class _JmScheduleSection extends StatefulWidget {
  const _JmScheduleSection();

  @override
  State<_JmScheduleSection> createState() => _JmScheduleSectionState();
}

class _JmScheduleSectionState extends State<_JmScheduleSection> {
  /// 本页会话策略：初值读 live，保存成功后更新。
  late JmRecombineSchedulePolicy _policy =
      readJmRecombineSchedulePolicy(appdata.settings);

  /// 拖动滑块前的并发值：只在拖动期间非 null，写盘失败时用它精确回滚。
  int? _concurrencyBeforeDrag;

  @override
  Widget build(BuildContext context) {
    final policy = _policy;
    final effectiveMib = _effectiveMemoryBudgetMib(policy,
        memoryLimit: readJmRecombineMemoryLimit(appdata.settings));
    return Column(
      key: const ValueKey('jm-schedule-section'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 模式：智能 / 固定。不用 SelectSetting —— 它「先写值再回调」，本项需要
        // 在写盘失败时保持原选择，并且要同步把策略应用到正在运行的调度器。
        ListTile(
          key: const ValueKey('jm-recombine-schedule-mode'),
          leading: const Icon(Icons.speed_outlined),
          title: const Text('JM 图片重组调度'),
          subtitle: Text('当前：${policy.mode.label}\n'
              '${policy.mode.description}'),
          trailing: Select(
            width: 130,
            initialValue: policy.mode.value,
            values: [
              for (final mode in JmRecombineScheduleMode.values) mode.value
            ],
            titles: [
              for (final mode in JmRecombineScheduleMode.values) mode.label
            ],
            onChanged: (value) {
              final mode = JmRecombineScheduleMode.parse(value);
              if (mode == policy.mode) return;
              unawaited(_save(
                JmRecombineSchedulePolicy(
                  mode: mode,
                  maxConcurrent: policy.maxConcurrent,
                  memoryBudgetMib: policy.memoryBudgetMib,
                ),
                errorHint: '保存失败，仍使用原调度模式',
                previousMode: policy.mode,
                
              ));
            },
          ),
        ),
        // 最大并行：3~6 滑块。拖动过程只改本页状态，松手才写盘 —— 每格都写一次
        // 会把调度器重建 4 次，白跑。
        ListTile(
          key: const ValueKey('jm-recombine-schedule-concurrency'),
          leading: const Icon(Icons.splitscreen_outlined),
          title: const Text('最大并行数'),
          subtitle: Slider(
            value: policy.maxConcurrent
                .clamp(minimumJmRecombineConcurrency,
                    maximumJmRecombineConcurrency)
                .toDouble(),
            min: minimumJmRecombineConcurrency.toDouble(),
            max: maximumJmRecombineConcurrency.toDouble(),
            divisions: maximumJmRecombineConcurrency -
                minimumJmRecombineConcurrency,
            label: '${policy.maxConcurrent} 张',
            onChanged: (value) {
              final next = value.round();
              if (next == policy.maxConcurrent) return;
              // 拖动中只改本页预览值，并把「落盘前的旧值」记下来：松手写盘失败
              // 时要能精确回到旧值，而不是回到拖动途中的某个中间值。
              _concurrencyBeforeDrag ??= policy.maxConcurrent;
              setState(() {
                _policy = JmRecombineSchedulePolicy(
                  mode: policy.mode,
                  maxConcurrent: next,
                  memoryBudgetMib: policy.memoryBudgetMib,
                );
              });
            },
            onChangeEnd: (value) {
              final previous = _concurrencyBeforeDrag;
              _concurrencyBeforeDrag = null;
              unawaited(_save(_policy,
                  errorHint: '保存失败，仍使用原并行数',
                  restoreConcurrency: previous));
            },
          ),
          trailing: SizedBox(
            width: 56,
            child: Text('${policy.maxConcurrent}',
                style: const TextStyle(fontSize: 14),
                textAlign: TextAlign.end),
          ),
        ),
        // 内存预算：256 MiB ~ 1.2 GiB，步长 256。
        ListTile(
          key: const ValueKey('jm-recombine-schedule-budget'),
          leading: const Icon(Icons.memory_outlined),
          title: const Text('内存预算'),
          subtitle: Text('给重组调度的总预算；实际生效 $effectiveMib MiB'
              '（单张按 128 MiB 预留，$effectiveMib MiB 可装 '
              '${effectiveMib ~/ 128} 张）'),
          trailing: Select(
            width: 130,
            initialValue: '${policy.memoryBudgetMib}',
            values: [for (final mib in jmRecombineBudgetMibOptions()) '$mib'],
            titles: [
              for (final mib in jmRecombineBudgetMibOptions()) '$mib MiB'
            ],
            onChanged: (value) {
              final mib = snapJmRecombineBudgetMib(value);
              if (mib == policy.memoryBudgetMib) return;
              unawaited(_save(
                JmRecombineSchedulePolicy(
                  mode: policy.mode,
                  maxConcurrent: policy.maxConcurrent,
                  memoryBudgetMib: mib,
                ),
                errorHint: '保存失败，仍使用原内存预算',
              ));
            },
          ),
        ),
      ],
    );
  }

  /// 保存策略：先落盘，成功才更新本页会话值并同步到运行中的调度器。
  ///
  /// 顺序要求：调度器同步放在 `save` 成功之后。反过来（先应用后保存）会在写盘
  /// 失败时留下「本次会话提速、重启后回到旧值」的分裂状态，而本项直接影响内存
  /// 占用，分裂比慢一点危险得多。
  ///
  /// 失败回滚：[previousMode] / [restoreConcurrency] 由调用方给出**落盘前的旧值**，
  /// 因为滑块与下拉在提交前已经先把本页预览值改了；只把策略"设成当前值"并不会
  /// 撤销那次预览，必须显式写回旧值。
  Future<void> _save(
    JmRecombineSchedulePolicy next, {
    required String errorHint,
    JmRecombineScheduleMode? previousMode,
    int? restoreConcurrency,
  }) async {
    try {
      await ComicSourcePreferences.save({
        jmRecombineScheduleSettingIndex: encodeJmRecombineSchedulePolicy(next),
      });
    } catch (_) {
      if (mounted) {
        _showSettingMessage(context, errorHint);
        setState(() {
          _policy = JmRecombineSchedulePolicy(
            mode: previousMode ?? _policy.mode,
            maxConcurrent:
                restoreConcurrency ?? _policy.maxConcurrent,
            memoryBudgetMib: _policy.memoryBudgetMib,
          );
        });
      }
      return;
    }
    // 这里不能读 `mounted` 决定是否同步：策略已经落盘成功，运行期调度器必须
    // 跟上，否则用户以为改完了但内存占用仍是旧值。
    JmRecombine.applySchedulePolicy(next);
    if (mounted) setState(() => _policy = next);
  }
}

/// 字段勾选对话框：确定返回新配置，取消返回 null。
///
/// 与导出页内的字段选择不同，这里编辑的是「默认勾选」而非本次导出；空选择时
/// 「确定」禁用，避免用户把默认字段清空后无法从设置页恢复。
class _ExportFieldPickerDialog extends StatefulWidget {
  const _ExportFieldPickerDialog({required this.initial});

  final DownloadExportFieldConfiguration initial;

  @override
  State<_ExportFieldPickerDialog> createState() =>
      _ExportFieldPickerDialogState();
}

class _ExportFieldPickerDialogState extends State<_ExportFieldPickerDialog> {
  late final Set<DownloadExportField> _selected = {...widget.initial.fields};

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('默认勾选字段'),
      content: SizedBox(
        width: 360,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final field in DownloadExportField.values)
              CheckboxListTile(
                value: _selected.contains(field),
                title: Text(field.label),
                contentPadding: EdgeInsets.zero,
                dense: true,
                onChanged: (checked) {
                  setState(() {
                    if (checked ?? false) {
                      _selected.add(field);
                    } else {
                      _selected.remove(field);
                    }
                  });
                },
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.of(context).pop(
                    DownloadExportFieldConfiguration(
                      DownloadExportField.values.where(_selected.contains),
                    ),
                  ),
          child: const Text('确定'),
        ),
      ],
    );
  }
}

/// 导出清单样式设置项（样式一 / 样式二）。
///
/// 写 prefs 失败时**必须** `setState(() {})` 强制重建：`Select` 组件在
/// `onChanged` 触发前已把自己的显示值改成新值，不重建就会出现「界面新值、
/// prefs 旧值」的分裂（27 号 S2）。
class _ExportManifestStyleTile extends StatefulWidget {
  const _ExportManifestStyleTile();

  @override
  State<_ExportManifestStyleTile> createState() =>
      _ExportManifestStyleTileState();
}

class _ExportManifestStyleTileState extends State<_ExportManifestStyleTile> {
  DownloadExportPreferences _prefs = DownloadExportPreferences.defaults();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final prefs = await readDownloadExportPreferences();
    if (!mounted) return;
    setState(() => _prefs = prefs);
  }

  Future<void> _save(DownloadExportStyle next) async {
    try {
      await writeDownloadExportPreferences(_prefs.copyWith(style: next));
      if (!mounted) return;
      setState(() => _prefs = _prefs.copyWith(style: next));
    } catch (error) {
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('保存失败：$error')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.format_list_bulleted),
      title: const Text('清单样式'),
      subtitle: const Text(
        '样式一：每条带「=== 标题 ===」横幅；样式二：无标题等号线（默认）',
      ),
      trailing: Select(
        width: 150,
        initialValue: _prefs.style.value,
        values: const ['1', '2'],
        titles: const ['样式一', '样式二（默认）'],
        onChanged: (value) => unawaited(
          _save(DownloadExportStyle.parse(value)),
        ),
      ),
    );
  }
}
