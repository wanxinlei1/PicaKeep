part of 'settings_page.dart';

/// 「下载目录选择引导」的六个步骤（主线顺序，A 分支会跳过 [migrate]）。
///
/// 下标即计划里的步骤编号（0 为什么 → 1 你的漫画现在在哪 → 2 让旧 app 自己迁移
/// → 3 选哪里 → 4 怎么选 → 5 提交），`initialStep` 直接用它表达。
enum _DownloadGuideStep {
  why,
  where,
  migrate,
  chooseWhere,
  howToChoose,
  submit,
}

/// 下载目录选择引导页（71 号计划）。
///
/// ## 这一步在解决什么
///
/// 用户在 Android 上分不清「应用私有目录」和「公共目录」。选到私有目录后，
/// 卸载 app / 换 app / 连电脑都读不到漫画，而界面上当时看不出问题。本页用
/// 分步引导讲清三件事：
///
/// 1. **为什么必须选公共目录**（第 0 步）；
/// 2. **你的漫画现在在哪**——去原项目 / 旧包应用里看它自己的下载目录设置，
///    再对照表选 A（已在公共目录）或 B（还在私有目录）（第 1 步）；
/// 3. B 分支先让旧 app 把内容自己迁移到公共目录（第 2 步），然后才轮到给
///    本应用选目录（第 3、4 步）与提交（第 5 步）。
///
/// ## 两条可见路径
///
/// - A（漫画已在公共目录）：0 → 1 → 3 → 4 → 5（5 步）
/// - B（还在旧 app 私有目录）：0 → 1 → 2 → 3 → 4 → 5（6 步）
///
/// ## 关于「只教旧 app 自己迁移、不教手动搬」
///
/// 旧 app 的下载目录同时被「文件、它的 `download.db` 记录、条目里的 `directory`
/// 相对路径」三样东西引用。手动剪切文件夹只搬走了文件，旧 app 数据库里仍是
/// 旧路径 → 打开旧 app 全变「已丢失」。让旧 app 自己迁移才会把三样一起更新，
/// 在不掌握它内部结构时是唯一安全做法（详见第 2 步文案）。
///
/// ## 完成动作
///
/// 最后一步调用 [applyDownloadRootFromGuide]（与设置页同一条
/// `_activateDownloadRoot` 链路：权限门禁 → 建目录 → 写 `.nomedia` → 写
/// settings[22] → 重开下载库）。测试用 [applyPath] 注入替代真实写入。
class DownloadDirectoryGuidePage extends StatefulWidget {
  const DownloadDirectoryGuidePage({
    super.key,
    this.initialStep = 0,
    this.applyPath,
  });

  /// 初始落在第几步（取值同 [_DownloadGuideStep] 的下标）。
  ///
  /// - 设置对话框「看不懂？进入引导」→ `4`（直接看「怎么选」）；
  /// - 70 号导入指引（原项目分支）→ `1`（先问「你的漫画现在在哪」）。
  final int initialStep;

  /// 选完路径后的应用动作；为空时走生产链路 [applyDownloadRootFromGuide]。
  ///
  /// 提供给测试注入：widget 测试里不应该真的写 settings / 重开下载库。
  final void Function(String path)? applyPath;

  @override
  State<DownloadDirectoryGuidePage> createState() =>
      _DownloadDirectoryGuidePageState();
}

class _DownloadDirectoryGuidePageState extends State<DownloadDirectoryGuidePage> {
  /// 用户是否选了「漫画还在旧 app 私有目录」（B 分支）。
  ///
  /// 默认 `false`：从设置对话框进来的人大多已经在用某个目录；从第 1 步开始
  /// 的人可以随时改选，改选后可见步骤数与后续路径立即跟着变。
  bool _fromOldApp = false;

  late final TextEditingController _pathController;

  /// 初始落在第几个**可见**步骤（`initialStep` 是步骤编号，A 分支下编号与
  /// 可见下标会错位，例如「怎么选」编号 4 在 A 分支里是第 3 个可见步）。
  late final int _initialVisibleStep;

  String? _errorText;

  @override
  void initState() {
    super.initState();
    // 路径初值取当前配置，用户可以直接改；空串表示应用默认位置（本引导要求
    // 明确选公共目录，所以完成时会拦截空串）。
    _pathController = TextEditingController(text: appdata.settings[22].trim());
    _pathController.addListener(_handlePathChanged);
    _initialVisibleStep = _visibleIndexOf(widget.initialStep);
  }

  @override
  void dispose() {
    _pathController
      ..removeListener(_handlePathChanged)
      ..dispose();
    super.dispose();
  }

  void _handlePathChanged() {
    // 输入变化后：清掉上一次的校验错误；同时让「媒体库隔离」状态重新检查。
    if (!mounted) return;
    setState(() => _errorText = null);
  }

  List<_DownloadGuideStep> get _visibleSteps => _fromOldApp
      ? const <_DownloadGuideStep>[
          _DownloadGuideStep.why,
          _DownloadGuideStep.where,
          _DownloadGuideStep.migrate,
          _DownloadGuideStep.chooseWhere,
          _DownloadGuideStep.howToChoose,
          _DownloadGuideStep.submit,
        ]
      : const <_DownloadGuideStep>[
          _DownloadGuideStep.why,
          _DownloadGuideStep.where,
          _DownloadGuideStep.chooseWhere,
          _DownloadGuideStep.howToChoose,
          _DownloadGuideStep.submit,
        ];

  /// 把步骤编号映射成当前分支下的可见下标。
  ///
  /// 目标步骤不在当前分支里（例如 A 分支下的「让旧 app 迁移」）时，落到它后面
  /// 第一个可见步骤，保证 `initialStep` 永远不会把用户带到不存在的页。
  int _visibleIndexOf(int stepId) {
    final steps = _visibleSteps;
    final clamped = stepId.clamp(0, _DownloadGuideStep.values.length - 1);
    final target = _DownloadGuideStep.values[clamped];
    final index = steps.indexOf(target);
    if (index >= 0) return index;
    for (var i = 0; i < steps.length; i++) {
      if (steps[i].index > target.index) return i;
    }
    return steps.length - 1;
  }

  String _stepLabel(_DownloadGuideStep step) => switch (step) {
        _DownloadGuideStep.why => '为什么选公共目录',
        _DownloadGuideStep.where => '你的漫画现在在哪',
        _DownloadGuideStep.migrate => '让旧 app 自己迁移出来',
        _DownloadGuideStep.chooseWhere => '选哪里',
        _DownloadGuideStep.howToChoose => '怎么选',
        _DownloadGuideStep.submit => '提交',
      };

  /// 最后一步「完成」：把路径交给生产链路，成功后才关闭引导页。
  Future<void> _applyAndFinish() async {
    final path = _pathController.text.trim();
    if (path.isEmpty) {
      setState(() => _errorText = '请先填写或选择一个公共目录');
      return;
    }
    final applyPath = widget.applyPath;
    if (applyPath != null) {
      // 测试 / 上层流程注入的实现自己决定后续；引导页只负责关闭。
      applyPath(path);
      if (mounted) {
        Navigator.of(context).pop(true);
      }
      return;
    }
    final applied = await applyDownloadRootFromGuide(context, path);
    if (!mounted) return;
    if (!applied) {
      setState(() => _errorText = '这个目录不可用，请换一个位置后重试');
      return;
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final steps = _visibleSteps;
    return GuidePageScaffold(
      stepCount: steps.length,
      stepLabels: [for (final step in steps) _stepLabel(step)],
      initialStep: _initialVisibleStep.clamp(0, steps.length - 1),
      buildStep: (context, index) => _buildStepContent(context, steps[index]),
      onFinish: _applyAndFinish,
      finishLabel: '完成',
      errorText: _errorText,
    );
  }

  // ── 步骤内容 ─────────────────────────────────────────────────────────────

  Widget _buildStepContent(BuildContext context, _DownloadGuideStep step) {
    return switch (step) {
      _DownloadGuideStep.why => _buildWhyStep(context),
      _DownloadGuideStep.where => _buildWhereStep(context),
      _DownloadGuideStep.migrate => _buildMigrateStep(context),
      _DownloadGuideStep.chooseWhere => _buildChooseWhereStep(context),
      _DownloadGuideStep.howToChoose => _buildHowToChooseStep(context),
      _DownloadGuideStep.submit => _buildSubmitStep(context),
    };
  }

  Widget _buildWhyStep(BuildContext context) {
    return _stepColumn(context, [
      _stepTitle(context, '为什么必须选公共目录'),
      _paragraph(
        context,
        '下载目录是漫画文件的家：下载、阅读、备份都以它为准。'
            '选一个公共目录，换 app、连电脑拷出来、其它应用都能继续找到这些文件。',
      ),
      _panel(
        context,
        icon: Icons.warning_amber_rounded,
        title: '应用私有目录不能用',
        children: [
          _bullet(context, '路径长这样：/Android/data/<包名>/... 或 /data/data/...'),
          _bullet(context, '别的应用、电脑都进不去，连文件管理器也看不到'),
          _bullet(context, '卸载 app 就一起没了，备份也备份不到'),
        ],
      ),
      _paragraph(
        context,
        '所以本应用要让你自己指定一个公共目录，例如内部存储下的 '
            'PicaKeep 或 Documents/PicaKeep。',
      ),
    ]);
  }

  Widget _buildWhereStep(BuildContext context) {
    return _stepColumn(context, [
      _stepTitle(context, '你的漫画现在在哪'),
      _paragraph(
        context,
        '先打开你原来在用的那个 app（原项目 PicaComic / venera / 其它旧包），'
            '进入「设置 → 下载」，找到「下载目录」这一项，看它显示的是什么路径。',
      ),
      _paragraph(
        context,
        '按旧 app 里实际显示的路径选，不要凭记忆猜。',
      ),
      const SizedBox(height: 4),
      _choiceTile(
        context,
        key: const ValueKey('guide-path-a'),
        title: 'A. 已经在公共目录',
        subtitle: '旧 app 显示 /storage/emulated/0/...、内部存储/Download/... '
            '或内部存储/Documents/... 这类路径。本仓和其它应用都能读。',
        selected: !_fromOldApp,
        onTap: () => setState(() => _fromOldApp = false),
      ),
      const SizedBox(height: 8),
      _choiceTile(
        context,
        key: const ValueKey('guide-path-b'),
        title: 'B. 还在旧 app 的私有目录',
        subtitle: '旧 app 显示 /Android/data/<包名>/...、/data/data/...，'
            '或只写「应用内部存储」「默认位置」。卸载 app 就丢，别的应用读不到。',
        selected: _fromOldApp,
        onTap: () => setState(() => _fromOldApp = true),
      ),
      const SizedBox(height: 12),
      _paragraph(
        context,
        '旧 app 里根本找不到「下载目录」这一项（有的老版本没有）时，按 B 处理：'
            '默认下载位置一般就在应用私有目录。',
      ),
      _paragraph(
        context,
        _fromOldApp
            ? '下一步：让旧 app 自己把已经下好的内容搬到公共目录。'
            : '下一步：给本应用选一个公共目录。',
      ),
    ]);
  }

  Widget _buildMigrateStep(BuildContext context) {
    return _stepColumn(context, [
      _stepTitle(context, '让旧 app 自己迁移出来'),
      _paragraph(
        context,
        '只有一种做法：在旧 app 里改下载目录，让它自己把已经下好的内容迁到公共目录。',
      ),
      _panel(
        context,
        icon: Icons.drive_file_move_outline,
        title: '操作步骤',
        children: [
          _bullet(context, '打开旧 app → 设置 → 下载 → 找到「下载目录」'),
          _bullet(
            context,
            '改成一个公共目录，例如 /storage/emulated/0/PicaComic',
          ),
          _bullet(
            context,
            '多数 app 会提示「是否迁移已下载内容」，选「是」，等它搬完',
          ),
        ],
      ),
      _panel(
        context,
        icon: Icons.block,
        title: '为什么不要手动搬（重要）',
        children: [
          _paragraph(
            context,
            '旧 app 的下载目录同时被三样东西共同引用：文件本身、它的 '
                'download.db 记录、以及条目里的 directory 相对路径。',
          ),
          _paragraph(
            context,
            '用文件管理器或 Shizuku 把文件夹剪切过去，文件是过去了，但旧 app 的'
                '数据库里仍是旧路径 → 打开旧 app 会全部变成「已丢失」；反过来只改'
                '数据库不改文件，又会指向不存在的目录。',
          ),
          _paragraph(
            context,
            '让旧 app 自己迁移，它会把「文件 + 数据库记录 + 相对路径」一起更新，'
                '这是我们不掌握它内部结构时唯一安全的方式。',
          ),
        ],
      ),
      _panel(
        context,
        icon: Icons.help_outline,
        title: '旧 app 没有「更改下载目录」功能 / 迁移失败',
        children: [
          _bullet(context, '先看看旧 app 有没有更新版本，升级后再试'),
          _bullet(
            context,
            '或者放弃迁移这批漫画：旧数据留在旧 app 里不动，直接给本应用选一个新目录',
          ),
          _bullet(
            context,
            '绝不要「清数据重装」——那会直接删掉 /data/data/<包名>/ 下的全部数据',
          ),
        ],
      ),
      _panel(
        context,
        icon: Icons.checklist,
        title: '迁移前注意',
        children: [
          _bullet(context, '先在旧 app 里取消所有进行中的下载任务，避免边搬边写'),
          _bullet(
            context,
            '迁移完成后回旧 app 确认下载目录已是新位置，且漫画列表仍正常显示',
          ),
          _bullet(context, '迁移耗时与体积成正比，大目录请留足空间并保持前台'),
        ],
      ),
    ]);
  }

  Widget _buildChooseWhereStep(BuildContext context) {
    return _stepColumn(context, [
      _stepTitle(context, '选哪里：推荐公共目录'),
      _paragraph(context, '推荐下面两个位置（任选其一，或按同样的规则自己新建）：'),
      _pathExample(context, '/storage/emulated/0/PicaKeep'),
      const SizedBox(height: 6),
      _pathExample(context, '/storage/emulated/0/Documents/PicaKeep'),
      const SizedBox(height: 12),
      _paragraph(
        context,
        '可以在内部存储里自己新建一个文件夹，不用非得选手机里已有的文件夹。'
            '目标文件夹不需要提前建好，应用会自己创建。',
      ),
      _panel(
        context,
        icon: Icons.warning_amber_rounded,
        title: '不要选这些',
        children: [
          _bullet(
            context,
            '/Android/data/... 或 /data/data/...（应用私有目录，换 app / 卸载就丢）',
          ),
          _bullet(context, '系统根目录、其它应用的数据目录、只读的挂载点'),
        ],
      ),
    ]);
  }

  Widget _buildHowToChooseStep(BuildContext context) {
    return _stepColumn(context, [
      _stepTitle(context, '怎么选：三种方式'),
      _panel(
        context,
        icon: Icons.touch_app_outlined,
        title: '① 点「浏览」（推荐）',
        children: [
          _paragraph(
            context,
            '打开内置文件夹浏览，直接选目录。普通用户用这个就够。',
          ),
        ],
      ),
      _panel(
        context,
        icon: Icons.lock_open_outlined,
        title: '② 遇到「无权限」时授权',
        children: [
          _paragraph(
            context,
            '内置浏览器切到需要授权的目录时会提示，按提示授予「所有文件访问权限」'
                '（旧系统是「存储」权限）后回来重试即可。',
          ),
        ],
      ),
      _panel(
        context,
        icon: Icons.admin_panel_settings_outlined,
        title: '③ Shizuku 或 Root（有则更省事）',
        children: [
          _paragraph(
            context,
            '手机已装 Shizuku / 已 Root 时，可在设置里开启对应模式，内置浏览器'
                '能直接进入私有目录，少弹几次授权。',
          ),
        ],
      ),
      _paragraph(
        context,
        '普通用户点「浏览」即可；遇到「无权限」再考虑 Shizuku / Root。'
            '桌面端点「浏览」会打开系统目录选择器（内置浏览器只在 Android 上可用）。',
      ),
    ]);
  }

  Widget _buildSubmitStep(BuildContext context) {
    return _stepColumn(context, [
      _stepTitle(context, '提交：选择并应用'),
      _paragraph(
        context,
        '选好路径后点「完成」：应用会校验目录可写、自动创建目录（如果还不存在）、'
            '写入 .nomedia（让系统相册不扫描下载内容），然后把下载目录切过去。',
      ),
      TextField(
        controller: _pathController,
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(
          hintText: '例如 /storage/emulated/0/PicaKeep'.tl,
          labelText: '下载目录路径'.tl,
          border: const OutlineInputBorder(),
        ),
        onSubmitted: (_) => _applyAndFinish(),
      ),
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerRight,
        child: OutlinedButton.icon(
          key: const ValueKey('guide-browse'),
          onPressed: _browseForPath,
          icon: const Icon(Icons.folder_open, size: 18),
          label: Text('浏览'.tl),
        ),
      ),
      const SizedBox(height: 8),
      _MediaIsolationStatus(path: _pathController.text.trim()),
      const SizedBox(height: 12),
      _paragraph(
        context,
        '路径为空 = 使用应用默认位置（应用私有目录）；本引导建议明确选一个公共目录。',
      ),
    ]);
  }

  /// 第 5 步的「浏览」：与设置对话框同一套平台策略。
  ///
  /// 内置浏览器在非 Android 直接返回 null，所以桌面端必须回退系统选择器，
  /// 否则按钮完全没反应。
  Future<void> _browseForPath() async {
    final picked = await browseDownloadDirectory(
      context,
      title: '选择本应用下载目录'.tl,
      purpose: DirectoryBrowserPurpose.downloadDestination,
      initialPath: _pathController.text,
      fallbackPicker: _pickFolderFromSystem,
    );
    if (!mounted || picked == null) return;
    _pathController.text = picked;
  }

  Future<String?> _pickFolderFromSystem() async {
    try {
      return await FilePicker.platform.getDirectoryPath();
    } catch (_) {
      return null;
    }
  }

  // ── 布局小工具（与首次引导的排版语言一致） ───────────────────────────────

  Widget _stepColumn(BuildContext context, List<Widget> children) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }

  Widget _stepTitle(BuildContext context, String title) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        title.tl,
        style: theme.textTheme.headlineSmall?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _paragraph(
    BuildContext context,
    String text, {
    bool secondary = true,
  }) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        text.tl,
        style: theme.textTheme.bodyLarge?.copyWith(
          height: 1.6,
          color: secondary ? theme.colorScheme.onSurfaceVariant : null,
        ),
      ),
    );
  }

  Widget _bullet(BuildContext context, String text) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 6, right: 8),
            child: Icon(
              Icons.circle,
              size: 6,
              color: theme.colorScheme.primary,
            ),
          ),
          Expanded(
            child: Text(
              text.tl,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
            ),
          ),
        ],
      ),
    );
  }

  /// 带底色的说明块（图标 + 标题 + 内容）。
  Widget _panel(
    BuildContext context, {
    required IconData icon,
    required String title,
    required List<Widget> children,
  }) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title.tl,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }

  /// 路径示例：长路径不折行，横向可滚动（小屏 + 大字号时不会撑破布局）。
  Widget _pathExample(BuildContext context, String path) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Text(
          path,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontFamily: 'monospace',
            color: theme.colorScheme.onSurface,
          ),
        ),
      ),
    );
  }

  /// 第 1 步的二选一卡片：左侧单选圈 + 标题 + 说明。
  Widget _choiceTile(
    BuildContext context, {
    required Key key,
    required String title,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    return Material(
      key: key,
      color: selected
          ? theme.colorScheme.secondaryContainer
          : theme.colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: 20,
                color: selected
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title.tl,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle.tl,
                      style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 第 5 步的「媒体库隔离」状态：检查当前路径下 `.nomedia` 是否存在。
///
/// 只读检查、不写文件：真正的写入发生在点「完成」后的
/// [applyDownloadRootFromGuide] 链路里。应用前显示「未生效」是正常的，文案里
/// 说明了「应用时会自动写入」。
class _MediaIsolationStatus extends StatefulWidget {
  const _MediaIsolationStatus({required this.path});

  final String path;

  @override
  State<_MediaIsolationStatus> createState() => _MediaIsolationStatusState();
}

class _MediaIsolationStatusState extends State<_MediaIsolationStatus> {
  bool? _hidden;

  /// 路径连续变化时，只有最后一次检查的结果算数（避免旧结果覆盖新结果）。
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _check();
  }

  @override
  void didUpdateWidget(covariant _MediaIsolationStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      _check();
    }
  }

  Future<void> _check() async {
    final path = widget.path.trim();
    final generation = ++_generation;
    if (path.isEmpty) {
      _hidden = null;
      return;
    }
    final hidden = await DownloadMediaVisibility.instance.isHidden(path);
    if (!mounted || generation != _generation) return;
    setState(() => _hidden = hidden);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final path = widget.path.trim();
    final String text;
    final IconData icon;
    final Color color;
    if (path.isEmpty) {
      text = '媒体库隔离：选好路径后自动检查';
      icon = Icons.info_outline;
      color = theme.colorScheme.onSurfaceVariant;
    } else if (_hidden == null) {
      text = '媒体库隔离：检查中…';
      icon = Icons.info_outline;
      color = theme.colorScheme.onSurfaceVariant;
    } else if (_hidden!) {
      text = '媒体库隔离：已生效（.nomedia 已存在，系统相册不会扫描这个目录）';
      icon = Icons.verified_outlined;
      color = theme.colorScheme.primary;
    } else {
      text = '媒体库隔离：未生效（点「完成」应用时会自动写入 .nomedia）';
      icon = Icons.info_outline;
      color = theme.colorScheme.onSurfaceVariant;
    }
    return Row(
      key: const ValueKey('guide-media-isolation'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(icon, size: 18, color: color),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text.tl,
            style: theme.textTheme.bodySmall?.copyWith(
              height: 1.4,
              color: color,
            ),
          ),
        ),
      ],
    );
  }
}

/// 先关掉路径对话框，再打开「下载目录选择引导」页。
///
/// 交互顺序必须**先 pop 对话框、再 push 引导页**，否则对话框会压在引导页上
/// （与 70 号导入指引保持一致）。抽成函数是为了让测试能覆盖这条顺序，生产
/// 入口与测试使用同一份实现。
Future<void> openDownloadDirectoryGuidePage(
  BuildContext dialogContext,
  BuildContext pageContext, {
  int initialStep = 4,
}) async {
  Navigator.of(dialogContext).pop();
  await Navigator.of(pageContext).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => DownloadDirectoryGuidePage(initialStep: initialStep),
    ),
  );
}
